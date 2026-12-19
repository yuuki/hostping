package telemetry

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"
	"github.com/prometheus/exporter-toolkit/web"
	"github.com/rs/zerolog/log"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetricgrpc"
	"go.opentelemetry.io/otel/exporters/prometheus"
	"go.opentelemetry.io/otel/metric"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/resource"
	semconv "go.opentelemetry.io/otel/semconv/v1.26.0"

	"github.com/yuuki/hostping/internal/buildinfo"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/logging"
	"github.com/yuuki/hostping/internal/model"
)

type Telemetry struct {
	provider *sdkmetric.MeterProvider
	http     *http.Server
	ln       net.Listener
	meter    metric.Meter

	loopLat  metric.Float64Gauge
	loopBW   metric.Float64Gauge
	pathAbn  metric.Int64Gauge
	pathStat metric.Int64Gauge
	pathWhy  metric.Int64Gauge
	pathLat  metric.Int64Gauge
	latWhy   metric.Int64Gauge
	latRuns  metric.Int64Gauge
	driftSt  metric.Int64Gauge
	driftWhy metric.Int64Gauge
	driftChg metric.Float64Gauge
	driftTh  metric.Float64Gauge
	linkAbn  metric.Int64Gauge
	linkStat metric.Int64Gauge
	pause    metric.Float64Gauge
	drops    metric.Int64Gauge
	thp      metric.Float64Gauge
	cpuBusy  metric.Float64Gauge
	bus      metric.Float64Gauge
	mutualR  metric.Float64Gauge
	mutualL  metric.Float64Gauge
	mutualT  metric.Float64Gauge
	skipped  metric.Int64Gauge
	verbDur  metric.Float64Gauge
	// verbsOff drops hostping.verb.duration (--metrics-verb-durations=false).
	verbsOff bool
	diag     metric.Int64Counter
	runs     metric.Int64Counter
	idle     metric.Int64Gauge

	collectiveAt metric.Float64Gauge
	replays      metric.Int64Counter
	replayValid  metric.Int64Gauge

	lastRun     metric.Float64Gauge
	lastSuccess metric.Float64Gauge
	runFailed   metric.Int64Counter
	runDiscard  metric.Int64Counter
	gateSkip    metric.Int64Counter
	pollErrors  metric.Int64Counter
	lastPoll    metric.Float64Gauge
	monIdle     metric.Int64Gauge

	pcieErrors  metric.Int64Counter
	pcieBudget  metric.Float64Gauge
	pcieValid   metric.Int64Gauge
	budgetValid metric.Int64Gauge
	pcieMu      sync.Mutex
	lastAER     map[string]bool
}

// serviceName is the OpenTelemetry service.name of both binaries. The
// OTEL_SERVICE_NAME environment variable, read by resource.WithFromEnv,
// still overrides it.
const serviceName = "hostping"

// Values of hostping.engine.run.failed's stage attribute.
const (
	// FailedEngine: the engine run returned an error.
	FailedEngine = "engine"
	// FailedReport: a confirmed report could not be written to every output.
	FailedReport = "report"
)

// Values of hostping.engine.run.discarded's reason attribute: what the clean
// poll after a held idle-mode run found.
const (
	// DiscardHostBusy: an RNIC or GPU was busy, or PFC pauses or drops moved.
	DiscardHostBusy = "host_busy"
	// DiscardIdleUnknown: idle state could not be read.
	DiscardIdleUnknown = "idle_unknown"
)

// Values of hostping.engine.idle_gate.skipped's reason attribute: why
// --idle-gate-command kept an idle run from starting.
const (
	// GateDenied: the command exited 1, the site's "not now".
	GateDenied = "denied"
	// GateTimeout: the command did not exit within --idle-gate-timeout.
	GateTimeout = "timeout"
	// GateError: the command exited with another non-zero status (it could
	// not decide, e.g. the scheduler could not be queried), could not be
	// started, or was killed by a signal.
	GateError = "error"
)

// gateReasons is the fixed attribute set of hostping.engine.idle_gate.skipped.
var gateReasons = []string{GateDenied, GateTimeout, GateError}

// failStages and discardReasons are the fixed attribute sets of the run
// outcome counters. Each series is written as 0 at start-up, so a rate() over
// it is defined from the first scrape rather than only after the first
// failure.
var (
	failStages     = []string{FailedEngine, FailedReport}
	discardReasons = []string{DiscardHostBusy, DiscardIdleUnknown}
)

// Option configures Start.
type Option func(*options)

type options struct {
	live      *Liveness
	rnics     []model.RNIC
	endpoints []model.Endpoint
	nodes     []model.TopologyNode
	edges     []model.TopologyEdge
}

// WithLiveness makes /healthz report l: 503 while the daemon's poll loop is
// stalled. Without it /healthz is 200 while the process serves.
func WithLiveness(l *Liveness) Option {
	return func(o *options) { o.live = l }
}

// endpointKinds is every model.EndpointKind. hostping.endpoint.skipped writes
// one sample per kind on every report, so a kind that stops being skipped falls
// back to 0 instead of leaving its last non-zero value behind. The failure
// reason is not an attribute: it is free-form probe text, so it would both blow
// up cardinality and strand a series on every reason that gets fixed. The
// reason is logged and carried in the report instead.
var endpointKinds = []model.EndpointKind{model.EndpointGPU, model.EndpointMemory}

// WithTopology exports hostping.rnic.info and hostping.endpoint.info for the
// discovered RNICs and endpoints. The slices are copied: the info series are
// fixed at start-up and every collection writes the same values.
func WithTopology(rnics []model.RNIC, endpoints []model.Endpoint) Option {
	return func(o *options) {
		o.rnics = append([]model.RNIC(nil), rnics...)
		o.endpoints = append([]model.Endpoint(nil), endpoints...)
	}
}

// WithTopologyDiagram exports hostping.topology.node.info and
// hostping.topology.edge.info for the host topology diagram (see
// topology.Graph.Diagram). Like WithTopology the slices are copied and the
// series fixed at start-up.
func WithTopologyDiagram(nodes []model.TopologyNode, edges []model.TopologyEdge) Option {
	return func(o *options) {
		o.nodes = append([]model.TopologyNode(nil), nodes...)
		o.edges = append([]model.TopologyEdge(nil), edges...)
	}
}

// Start builds the meter provider and its exporters. build is exported as
// hostping.build.info.
func Start(ctx context.Context, cfg config.Config, build buildinfo.Info, opts ...Option) (*Telemetry, error) {
	var o options
	for _, opt := range opts {
		opt(&o)
	}
	provider, err := newProvider(ctx, cfg)
	if err != nil {
		return nil, err
	}

	fail := func(err error) (*Telemetry, error) {
		sctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = provider.Shutdown(sctx)
		return nil, err
	}
	t, err := New(provider)
	if err != nil {
		return fail(err)
	}
	t.verbsOff = !cfg.MetricsVerbDurations
	if cfg.IdleGateCommand != "" && !cfg.Once {
		t.initIdleGateSeries()
	}
	if err := t.registerBuildInfo(build); err != nil {
		return fail(err)
	}
	if err := t.registerTopologyInfo(o.rnics, o.endpoints); err != nil {
		return fail(err)
	}
	if err := t.registerDiagramInfo(o.nodes, o.edges); err != nil {
		return fail(err)
	}
	if cfg.PrometheusAddr != "" {
		if err := t.serveMetrics(ctx, cfg, o.live); err != nil {
			return fail(err)
		}
	}
	// Installed last, so a failed start leaves the global provider alone.
	otel.SetMeterProvider(provider)
	return t, nil
}

// newProvider builds the meter provider with its readers: the Prometheus
// exporter /metrics serves, and the OTLP exporter when --otlp-endpoint is set.
func newProvider(ctx context.Context, cfg config.Config) (*sdkmetric.MeterProvider, error) {
	res, err := resource.New(ctx,
		resource.WithFromEnv(),
		resource.WithAttributes(semconv.ServiceName(serviceName)),
	)
	if err != nil {
		return nil, err
	}

	promExp, err := prometheus.New()
	if err != nil {
		return nil, err
	}
	popts := []sdkmetric.Option{
		sdkmetric.WithResource(res),
		sdkmetric.WithReader(promExp),
	}
	if cfg.OTLPEndpoint != "" {
		var flag *bool
		if cfg.OTLPInsecureSet {
			flag = &cfg.OTLPInsecure
		}
		tr, err := resolveOTLPTransport(cfg.OTLPEndpoint, flag, os.Getenv)
		if err != nil {
			return nil, err
		}
		otlp, err := otlpmetricgrpc.New(ctx, tr.options(os.Getenv)...)
		if err != nil {
			return nil, fmt.Errorf("otlp exporter: %w", err)
		}
		log.Info().Str("endpoint", tr.endpoint).Bool("tls", !tr.insecure).
			Str("reason", tr.reason).Msg("hostping otlp exporter")
		popts = append(popts, sdkmetric.WithReader(sdkmetric.NewPeriodicReader(otlp, sdkmetric.WithInterval(10*time.Second))))
	}
	return sdkmetric.NewMeterProvider(popts...), nil
}

// serveMetrics binds --metrics and serves /metrics and /healthz on it in the
// background. The web config (TLS, basic auth) and the address are both
// checked here rather than in the serving goroutine: a bad file or an address
// that cannot be bound fails the start (and systemd restarts the unit)
// instead of leaving a daemon running without its main output.
func (t *Telemetry) serveMetrics(ctx context.Context, cfg config.Config, live *Liveness) error {
	if err := web.Validate(cfg.MetricsWebConfig); err != nil {
		return fmt.Errorf("--metrics-web-config %s: %w", cfg.MetricsWebConfig, err)
	}
	ln, err := (&net.ListenConfig{}).Listen(ctx, "tcp", cfg.PrometheusAddr)
	if err != nil {
		return fmt.Errorf("metrics listener: %w", err)
	}
	t.ln = ln
	t.http = newMetricsServer(live)
	webConfig := cfg.MetricsWebConfig
	go func() {
		err := web.Serve(ln, t.http, &web.FlagConfig{WebConfigFile: &webConfig}, logging.Slog())
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error().Err(err).Str("address", cfg.PrometheusAddr).Msg("hostping metrics server")
		}
	}()
	return nil
}

// Metrics server timeouts. A slow or stalled client cannot hold a connection
// open indefinitely (gosec G112), while a large /metrics scrape still has a
// minute to be written.
const (
	metricsReadHeaderTimeout = 10 * time.Second
	metricsReadTimeout       = 30 * time.Second
	metricsWriteTimeout      = time.Minute
	metricsIdleTimeout       = 2 * time.Minute
)

// New records to provider's readers without starting any exporter or
// listener: Start's instruments, for a caller (or a test) that owns the
// provider. Shutting the provider down is the caller's.
func New(provider *sdkmetric.MeterProvider) (*Telemetry, error) {
	t := &Telemetry{provider: provider, meter: provider.Meter("github.com/yuuki/hostping")}
	if err := t.initInstruments(); err != nil {
		return nil, err
	}
	return t, nil
}

// newMetricsServer serves /metrics and /healthz. live may be nil (a one-shot
// run, which has no poll loop): /healthz is then 200 while the process serves.
func newMetricsServer(live *Liveness) *http.Server {
	mux := http.NewServeMux()
	mux.Handle("/metrics", promhttp.Handler())
	mux.Handle("/healthz", live)
	return &http.Server{
		Handler:           mux,
		ErrorLog:          slog.NewLogLogger(logging.Slog().Handler(), slog.LevelError),
		ReadHeaderTimeout: metricsReadHeaderTimeout,
		ReadTimeout:       metricsReadTimeout,
		WriteTimeout:      metricsWriteTimeout,
		IdleTimeout:       metricsIdleTimeout,
	}
}

// Addr is the metrics listener's bound address, or "" without one. With
// --metrics :0 it carries the port the kernel picked. Only the tests call it.
func (t *Telemetry) Addr() string {
	if t == nil || t.ln == nil {
		return ""
	}
	return t.ln.Addr().String()
}

// instrument is one row of the instrument tables: the Telemetry field the
// instrument is stored in, its name, and the unit and description it is
// created with. An empty unit or description adds no option, so the
// instrument is created exactly as if neither had been given.
type instrument[T any] struct {
	field *T
	name  string
	unit  string
	desc  string
}

// newInstruments creates every row of rows with create, the meter method of
// the rows' kind (metric.Meter.Float64Gauge for metric.Float64Gauge rows, and
// so on), and stores each in its field. WithUnit and WithDescription both
// yield a metric.InstrumentOption, which implements every kind's option
// interface, so the assertion to O cannot fail.
func newInstruments[T any, O any](rows []instrument[T], create func(string, ...O) (T, error)) error {
	for _, r := range rows {
		var opts []O
		if r.unit != "" {
			opts = append(opts, any(metric.WithUnit(r.unit)).(O))
		}
		if r.desc != "" {
			opts = append(opts, any(metric.WithDescription(r.desc)).(O))
		}
		v, err := create(r.name, opts...)
		if err != nil {
			return err
		}
		*r.field = v
	}
	return nil
}

// initInstruments creates the report-driven instruments, then the status code
// table and the liveness instruments.
func (t *Telemetry) initInstruments() error {
	floatGauges := []instrument[metric.Float64Gauge]{
		// The probe produces exactly one summary value per path per run, so a
		// histogram would only ever bucket p50s (its count is a run count, not
		// a sample count). A gauge reports the last measured p50 honestly.
		{&t.loopLat, "hostping.loopback.latency", "us", "Intra-host loopback latency, small-message p50"},
		{&t.loopBW, "hostping.loopback.bandwidth", "bit/s", "Intra-host loopback bandwidth from Eq.1"},
		{&t.pause, "hostping.rnic.pause_duration_ratio", "", "Tx pause duration ratio (seconds paused per second)"},
		{&t.thp, "hostping.rnic.throughput", "bit/s", ""},
		{&t.cpuBusy, "hostping.cpu.busy", "", "CPU busy fraction of a NUMA node over the monitor poll interval, from /proc/stat"},
		{&t.bus, "hostping.bus.utilization", "", "Intra-host bus utilization"},
		// One summary value per RNIC pair per run, same as loopback latency.
		{&t.mutualR, "hostping.mutual.rtt", "us", "Mutual probe RNIC-to-RNIC RTT p50 (same-rail pairs, or every pair with --mutual-scope=host)"},
		{&t.mutualL, "hostping.mutual.loss_ratio", "", "Mutual probe RNIC-to-RNIC loss ratio (same-rail pairs, or every pair with --mutual-scope=host)"},
		{&t.mutualT, "hostping.mutual.timeout_ratio", "", "Mutual probe RNIC-to-RNIC timeout ratio, 1 - recv/sent (same-rail pairs, or every pair with --mutual-scope=host)"},
		// Like loopback latency, one value per path per run: the probe calls
		// each setup verb once, so a histogram would bucket runs rather than
		// calls.
		{&t.verbDur, "hostping.verb.duration", "us", "Execution time of a loopback probe's setup verbs (ToN'24 §VI-C)"},
		{&t.pcieBudget, "hostping.pcie.link.error_budget", "", "Correctable link errors per minute one end of a PCIe link may count at --pcie-ber, for the speed and width the link trained to"},
		// Positive is worse for every signal, so one threshold and one
		// colour scale serve bandwidth and latency alike.
		{&t.driftChg, "hostping.path.drift.change_ratio", "", "How far the path's recent idle days read on the worse side of its own reference, as a fraction of the reference, per signal (bandwidth, latency_p50, latency_p99); negative when better; with --drift-tracking"},
		// Next to the change, so that a change above --drift-th that is not
		// reported as drifted explains itself.
		{&t.driftTh, "hostping.path.drift.threshold_ratio", "", "The change_ratio at which the signal of the path is judged drifted: --drift-th, or more on a path whose idle days scatter; computed from the path's last 30 idle days with every run; with --drift-tracking"},
	}
	intGauges := []instrument[metric.Int64Gauge]{
		{&t.pathAbn, "hostping.path.abnormal", "", "1 if RNIC→endpoint path is abnormal"},
		// hostping.path.abnormal is binary, so normal and uncertain are both 0
		// and a path hostping never judged is indistinguishable from a healthy
		// one. It keeps its meaning (alerts are built on the name); the full
		// status, and why an uncertain path is uncertain, live in the code
		// gauges below. Each is one series per path holding a code from
		// statuscode.go, rewritten on every report, so a state change replaces
		// the value instead of leaving a stale series behind.
		{&t.pathStat, "hostping.path.status_code", "", "Code of the path's current status (1 normal, 2 uncertain, 3 abnormal); hostping.status_code.info names every code"},
		{&t.pathWhy, "hostping.path.uncertain_reason_code", "", "Code of why the path is uncertain, 0 (none) when it is not; hostping.status_code.info names every code"},
		// The latency verdict is advisory and separate from path.status_code,
		// which stays the bandwidth verdict Algorithm 1 reads.
		{&t.pathLat, "hostping.path.latency_status_code", "", "Code of the path's current small-message latency verdict (1 normal, 2 unknown, 3 abnormal); hostping.status_code.info names every code"},
		{&t.latWhy, "hostping.path.latency_reason_code", "", "Code of what the latency verdict was judged against, or why it was not judged; hostping.status_code.info names every code"},
		// latency_status_code is per run, so one healthy path reading high in
		// a single run flips it. The streak lets a dashboard or alert wait for
		// the persistence the analyzer itself requires before it names a
		// cause.
		{&t.latRuns, "hostping.path.latency_streak", "", "Consecutive idle runs, this one included, that read the path's latency abnormal against its siblings, 0 when this run did not"},
		// The drift verdict is a state over weeks, not a per-run finding, so
		// it is a gauge per path and not a hostping.diagnosis.count code.
		{&t.driftSt, "hostping.path.drift.status_code", "", "Code of the path's state against its own idle history (1 stable, 2 unknown, 3 drifted); hostping.status_code.info names every code; with --drift-tracking"},
		{&t.driftWhy, "hostping.path.drift.reason_code", "", "Code of why the path's drift state is unknown, 0 (none) when it is not; hostping.status_code.info names every code; with --drift-tracking"},
		{&t.linkAbn, "hostping.link.abnormal_count", "", "Algorithm 1 abnormal_cnt per hop"},
		{&t.linkStat, "hostping.link.status_code", "", "Code of the link's current Algorithm 1 status (1 normal, 2 uncertain, 3 abnormal, 4 gray); hostping.status_code.info names every code"},
		{&t.drops, "hostping.rnic.drop.delta", "", "Packet drop counter delta"},
		{&t.skipped, "hostping.endpoint.skipped", "", "Endpoints whose loopback probes were skipped because registration failed or the GPU compute mode is not Default"},
		{&t.idle, "hostping.host.idle", "", ""},
	}
	counters := []instrument[metric.Int64Counter]{
		{&t.diag, "hostping.diagnosis.count", "", "Root-cause diagnoses emitted"},
		{&t.runs, "hostping.engine.run.count", "", ""},
		// A counter, not a delta gauge: the passive reading samples every
		// --pcie-interval, a scrape may fall between two samples, and rate()
		// over a counter loses none of them. It only ever adds differences
		// between two samples, so the totals the kernel had counted before
		// the daemon started are not in it.
		{&t.replays, "hostping.pcie.link.replays", "", "GPU PCIe replay increments observed via NVML since daemon start"},
		{&t.pcieErrors, "hostping.pcie.link.errors", "", "AER link errors the functions at the two ends of a PCIe link counted since the daemon started, read without a probe (--pcie-interval)"},
	}
	if err := newInstruments(floatGauges, t.meter.Float64Gauge); err != nil {
		return err
	}
	if err := newInstruments(intGauges, t.meter.Int64Gauge); err != nil {
		return err
	}
	if err := newInstruments(counters, t.meter.Int64Counter); err != nil {
		return err
	}
	if err := t.registerStatusCodeInfo(); err != nil {
		return err
	}
	return t.initLivenessInstruments()
}

// initLivenessInstruments creates the instruments that tell a working agent
// from a stuck one, and writes the outcome counters' fixed series as 0. The
// timestamps stay absent until their first event.
func (t *Telemetry) initLivenessInstruments() error {
	timestamps := []instrument[metric.Float64Gauge]{
		{&t.collectiveAt, "hostping.collective.contention_timestamp", "s", "Unix end time of a collective run reporting asymmetric contention"},
		{&t.lastRun, "hostping.engine.last_run_timestamp", "s", "Unix time the last engine run ended, whatever its outcome"},
		{&t.lastSuccess, "hostping.engine.last_success_timestamp", "s", "Unix time the last engine run whose report was confirmed and written ended"},
		{&t.lastPoll, "hostping.monitor.last_poll_timestamp", "s", "Unix time of the last monitor poll that completed without error"},
	}
	counters := []instrument[metric.Int64Counter]{
		{&t.runFailed, "hostping.engine.run.failed", "", "Engine runs that returned an error (stage=engine) or whose confirmed report could not be written (stage=report)"},
		{&t.runDiscard, "hostping.engine.run.discarded", "", "Idle-mode runs discarded because the clean poll after them found the host busy or unclassified"},
		{&t.gateSkip, "hostping.engine.idle_gate.skipped", "", "Idle runs the --idle-gate-command kept from starting: it exited 1 (reason=denied), timed out (reason=timeout), or exited with another non-zero status or could not run (reason=error)"},
		{&t.pollErrors, "hostping.monitor.poll.errors", "", "Monitor polls that returned an error"},
	}
	// hostping.host.idle is the last report's classification, so it keeps
	// saying idle on a host that turned busy and has not been diagnosed since.
	// A staleness alert needs the monitor's current view.
	gauges := []instrument[metric.Int64Gauge]{
		{&t.pcieValid, "hostping.pcie.link.aer_valid", "", "1 if at least one end supplied an AER delta on the latest passive sample, 0 otherwise"},
		{&t.budgetValid, "hostping.pcie.link.error_budget_valid", "", "1 if the latest passive sample supplied an AER delta and a budget, 0 otherwise"},
		{&t.monIdle, "hostping.monitor.host_idle", "", "1 when the last clean monitor poll found the host idle, 0 when busy or unclassified"},
		{&t.replayValid, "hostping.pcie.link.replay_valid", "", "1 if the latest passive sample supplied a GPU replay delta, 0 otherwise"},
	}
	if err := newInstruments(timestamps, t.meter.Float64Gauge); err != nil {
		return err
	}
	if err := newInstruments(counters, t.meter.Int64Counter); err != nil {
		return err
	}
	if err := newInstruments(gauges, t.meter.Int64Gauge); err != nil {
		return err
	}
	ctx := context.Background()
	for _, s := range failStages {
		t.runFailed.Add(ctx, 0, metric.WithAttributes(attribute.String("stage", s)))
	}
	for _, r := range discardReasons {
		t.runDiscard.Add(ctx, 0, metric.WithAttributes(attribute.String("reason", r)))
	}
	t.pollErrors.Add(ctx, 0)
	return nil
}

func unixSeconds(at time.Time) float64 {
	return float64(at.UnixNano()) / 1e9
}

// RecordPoll writes the outcome of one monitor poll that returned at at:
// hostping.monitor.last_poll_timestamp on success, hostping.monitor.poll.errors
// on an error.
func (t *Telemetry) RecordPoll(ctx context.Context, at time.Time, err error) {
	if t == nil {
		return
	}
	if err != nil {
		t.pollErrors.Add(ctx, 1)
		return
	}
	t.lastPoll.Record(ctx, unixSeconds(at))
}

// RecordMonitorIdle writes hostping.monitor.host_idle from a clean (Ready)
// poll: idle is true only when the poll classified the host as idle.
func (t *Telemetry) RecordMonitorIdle(ctx context.Context, idle bool) {
	if t == nil {
		return
	}
	v := int64(0)
	if idle {
		v = 1
	}
	t.monIdle.Record(ctx, v)
}

// RecordRunEnd writes hostping.engine.last_run_timestamp: an engine run ended
// at at, whatever its outcome.
func (t *Telemetry) RecordRunEnd(ctx context.Context, at time.Time) {
	if t == nil {
		return
	}
	t.lastRun.Record(ctx, unixSeconds(at))
}

// RecordRunFailed counts a failed run; stage is FailedEngine or FailedReport.
func (t *Telemetry) RecordRunFailed(ctx context.Context, stage string) {
	if t == nil {
		return
	}
	t.runFailed.Add(ctx, 1, metric.WithAttributes(attribute.String("stage", stage)))
}

// RecordSuccess writes hostping.engine.last_success_timestamp: the run that
// ended at at produced a report that was confirmed and written.
func (t *Telemetry) RecordSuccess(ctx context.Context, at time.Time) {
	if t == nil {
		return
	}
	t.lastSuccess.Record(ctx, unixSeconds(at))
}

// RecordDiscarded counts a discarded idle-mode run; reason is
// DiscardHostBusy or DiscardIdleUnknown.
func (t *Telemetry) RecordDiscarded(ctx context.Context, reason string) {
	if t == nil {
		return
	}
	t.runDiscard.Add(ctx, 1, metric.WithAttributes(attribute.String("reason", reason)))
}

// RecordIdleGateSkipped counts an idle run that --idle-gate-command kept
// from starting; reason is GateDenied, GateTimeout or GateError.
func (t *Telemetry) RecordIdleGateSkipped(ctx context.Context, reason string) {
	if t == nil {
		return
	}
	t.gateSkip.Add(ctx, 1, metric.WithAttributes(attribute.String("reason", reason)))
}

// initIdleGateSeries writes hostping.engine.idle_gate.skipped's fixed series
// as 0, so a rate() over them is defined from the first scrape. Only a daemon
// that runs a gate has them: elsewhere the counter could never move.
func (t *Telemetry) initIdleGateSeries() {
	ctx := context.Background()
	for _, r := range gateReasons {
		t.gateSkip.Add(ctx, 0, metric.WithAttributes(attribute.String("reason", r)))
	}
}

// registerBuildInfo exports hostping.build.info: a constant 1 whose
// attributes name the running build, so dashboards can group results by build.
// It is observed on every collection, so it is on /metrics from the first
// scrape, before any engine run has reported.
func (t *Telemetry) registerBuildInfo(build buildinfo.Info) error {
	return t.constGauge("hostping.build.info", "Always 1; the attributes identify the running build", []attribute.Set{attribute.NewSet(
		attribute.String("version", build.Version),
		attribute.String("commit", build.Commit),
		attribute.String("zig", build.Zig),
		attribute.String("go", build.Go),
	)})
}

// constGauge registers name as an observable gauge that observes 1 under
// each of sets on every collection: the shape of every *.info instrument. The
// callback reads its own copy of sets' options, so the caller's slice is free
// afterwards.
func (t *Telemetry) constGauge(name, desc string, sets []attribute.Set) error {
	opts := make([]metric.ObserveOption, len(sets))
	for i, s := range sets {
		opts[i] = metric.WithAttributeSet(s)
	}
	_, err := t.meter.Int64ObservableGauge(name,
		metric.WithDescription(desc),
		metric.WithInt64Callback(func(_ context.Context, o metric.Int64Observer) error {
			for _, a := range opts {
				o.Observe(1, a)
			}
			return nil
		}))
	return err
}

// infoGauge registers name as a constGauge with one series per item, whose
// attributes attrs gives.
func infoGauge[T any](t *Telemetry, name, desc string, items []T, attrs func(T) attribute.Set) error {
	sets := make([]attribute.Set, len(items))
	for i, item := range items {
		sets[i] = attrs(item)
	}
	return t.constGauge(name, desc, sets)
}

// unknownAttr is the value of an identity attribute discovery could not
// fill, as topology discovery spells an unknown fabric.
const unknownAttr = "unknown"

// orUnknown is v as the value of an identity attribute: unknownAttr when
// discovery could not fill it, and otherwise v with every byte sequence that
// is not UTF-8 replaced by U+FFFD. Device and netdev names come from sysfs,
// and the kernel accepts any bytes but '/' in them (a netdev name also not
// ':' or whitespace). A label value that is not UTF-8 makes client_golang
// fail the whole /metrics scrape, and an OTLP export with one fails as a
// whole, since protobuf strings must be UTF-8. A UTF-8 v is returned as is.
func orUnknown(v string) string {
	if v == "" {
		return unknownAttr
	}
	return strings.ToValidUTF8(v, "\uFFFD")
}

// rnicInfoAttrs is the attribute set of one hostping.rnic.info series. rnic is
// the RNIC ID every other RNIC series carries, so a query joins on it to read
// the device name and PCI address.
func rnicInfoAttrs(n model.RNIC) attribute.Set {
	return attribute.NewSet(
		attribute.String("rnic", n.ID),
		attribute.String("device", orUnknown(n.Device)),
		attribute.String("pcie_bdf", orUnknown(n.PCIeBDF)),
		attribute.String("netdev", orUnknown(n.Netdev)),
		attribute.String("link_layer", orUnknown(n.LinkLayer)),
		attribute.String("fabric", orUnknown(n.Fabric)),
		attribute.String("socket", strconv.Itoa(n.Socket)),
		attribute.String("numa", strconv.Itoa(n.NUMA)),
	)
}

// endpointInfoAttrs is the attribute set of one hostping.endpoint.info series.
// A memory endpoint has no PCI function, so it carries no pcie_bdf; root_port
// is left out where the endpoint has none (memory). A GPU whose address was not
// read says "unknown".
func endpointInfoAttrs(e model.Endpoint) attribute.Set {
	kv := []attribute.KeyValue{
		attribute.String("endpoint", e.ID),
		attribute.String("kind", string(e.Kind)),
		attribute.String("index", strconv.Itoa(e.Index)),
		attribute.String("socket", strconv.Itoa(e.Socket)),
		attribute.String("numa", strconv.Itoa(e.NUMA)),
	}
	if e.Kind != model.EndpointMemory {
		kv = append(kv, attribute.String("pcie_bdf", orUnknown(e.PCIeBDF)))
	}
	if e.RootPort != "" {
		kv = append(kv, attribute.String("root_port", e.RootPort))
	}
	return attribute.NewSet(kv...)
}

// registerTopologyInfo exports hostping.rnic.info and hostping.endpoint.info:
// a constant 1 per RNIC and per endpoint whose attributes carry the physical
// identifiers (IB device, PCI BDF, NUMA placement) the measurement series
// leave out. Like hostping.build.info they are observed on every collection,
// so they are on /metrics from the first scrape. RNICs dropped by
// --exclude-rnic are not in rnics and get no series.
func (t *Telemetry) registerTopologyInfo(rnics []model.RNIC, endpoints []model.Endpoint) error {
	if err := infoGauge(t, "hostping.rnic.info", "Always 1; the attributes identify the RNIC (IB device, PCI BDF, netdev, link layer, fabric, NUMA placement)", rnics, rnicInfoAttrs); err != nil {
		return err
	}
	return infoGauge(t, "hostping.endpoint.info", "Always 1; the attributes identify the loopback endpoint (kind, index, PCI BDF, root port, NUMA placement)", endpoints, endpointInfoAttrs)
}

// diagramNodeAttrs is the attribute set of one hostping.topology.node.info
// series. node is the ID the edges' source and target name. numa is left out
// where the node has no single NUMA node (a package under sub-NUMA
// clustering), and pcie_bdf where it is no PCI function (package, NUMA node,
// memory); a PCI node whose address is not known says "unknown".
func diagramNodeAttrs(n model.TopologyNode) attribute.Set {
	kv := []attribute.KeyValue{
		attribute.String("node", n.ID),
		attribute.String("kind", n.Kind),
		attribute.String("title", orUnknown(n.Title)),
		attribute.String("socket", strconv.Itoa(n.Socket)),
	}
	if n.NUMA >= 0 {
		kv = append(kv, attribute.String("numa", strconv.Itoa(n.NUMA)))
	}
	switch n.Kind {
	case model.TopoNodeSocket, model.TopoNodeNUMA, model.TopoNodeMemory:
	default:
		kv = append(kv, attribute.String("pcie_bdf", orUnknown(n.PCIeBDF)))
	}
	return attribute.NewSet(kv...)
}

// diagramEdgeAttrs is the attribute set of one hostping.topology.edge.info
// series. link is the link attribute of hostping.link.status_code and
// hostping.bus.utilization, so a query joins the edge to its state, or "none"
// for a structural edge.
func diagramEdgeAttrs(e model.TopologyEdge) attribute.Set {
	return attribute.NewSet(
		attribute.String("edge", e.ID),
		attribute.String("link", e.Link),
		attribute.String("source", e.Source),
		attribute.String("target", e.Target),
		attribute.String("kind", e.Kind),
		attribute.String("capacity_bps", strconv.FormatUint(e.CapacityBPS, 10)),
		attribute.String("negotiated_bps", strconv.FormatUint(e.NegotiatedBPS, 10)),
		attribute.String("capacity_assumed", strconv.FormatBool(e.CapacityAssumed)),
	)
}

// registerDiagramInfo exports hostping.topology.node.info and
// hostping.topology.edge.info: a constant 1 per node and per edge of the host
// topology diagram, for a dashboard's node graph. They are observed on every
// collection, like the other info series.
func (t *Telemetry) registerDiagramInfo(nodes []model.TopologyNode, edges []model.TopologyEdge) error {
	if err := infoGauge(t, "hostping.topology.node.info", "Always 1; one series per node of the host topology diagram (CPU package, NUMA node, memory, root port, PCIe switch, RNIC, GPU)", nodes, diagramNodeAttrs); err != nil {
		return err
	}
	return infoGauge(t, "hostping.topology.edge.info", "Always 1; one series per edge of the host topology diagram, source upstream of target; link names the link of hostping.link.status_code", edges, diagramEdgeAttrs)
}

// RecordReport writes one report to the instruments. It holds no lock: every
// OTel instrument is safe for concurrent use and RecordReport keeps no state
// of its own.
func (t *Telemetry) RecordReport(ctx context.Context, rep model.Report) {
	if t == nil {
		return
	}
	t.runs.Add(ctx, 1, metric.WithAttributes(attribute.String("trigger", string(rep.Trigger)), attribute.String("mode", string(rep.Mode))))
	idle := int64(0)
	if rep.HostIdle {
		idle = 1
	}
	t.idle.Record(ctx, idle)
	for _, p := range rep.Paths {
		attrs := metric.WithAttributes(attribute.String("rnic", p.RNIC), attribute.String("endpoint", p.Endpoint))
		t.loopLat.Record(ctx, float64(p.SmallLatNsP50)/1000.0, attrs)
		t.loopBW.Record(ctx, float64(p.BandwidthBPS), attrs)
		abn := int64(0)
		if p.Status == model.PathAbnormal {
			abn = 1
		}
		t.pathAbn.Record(ctx, abn, attrs)
		t.recordVerbs(ctx, p)
		// Only PathUncertain carries a reason; one left on a decided path is
		// not exported, so a normal or abnormal path always reads none.
		reason := p.UncertainReason
		if p.Status != model.PathUncertain {
			reason = model.UncertainNone
		}
		t.pathStat.Record(ctx, pathStatusCode(p.Status), attrs)
		t.pathWhy.Record(ctx, uncertainReasonCode(reason), attrs)
		t.pathLat.Record(ctx, latencyStatusCode(p.LatencyStatus), attrs)
		t.latWhy.Record(ctx, latencyReasonCode(p.LatencyReason), attrs)
		t.latRuns.Record(ctx, int64(p.LatencyStreak), attrs)
	}
	for _, l := range rep.Links {
		// A pcie_link run sweeps a few RNICs only. The links it did not test
		// keep what the last run that did left, instead of all turning
		// uncertain until the next full run.
		if rep.Trigger == model.TriggerPCIeLink && !l.Tested {
			continue
		}
		attrs := metric.WithAttributes(attribute.String("link", l.ID))
		t.linkAbn.Record(ctx, int64(l.AbnormalCount), attrs)
		// An unread bus writes no sample rather than a 0 that would read as
		// an idle link.
		if u, ok := l.Util(); ok {
			t.bus.Record(ctx, u, attrs)
		}
		t.linkStat.Record(ctx, linkStatusCode(l.Status), attrs)
	}
	// Likewise the skipped endpoints: the count of a run of a few RNICs is
	// not the host's, and writing it would reset an alert that waits for the
	// host's count to hold.
	if rep.Trigger != model.TriggerPCIeLink {
		for _, k := range endpointKinds {
			t.skipped.Record(ctx, int64(rep.SkippedEndpointCount(k)), metric.WithAttributes(attribute.String("kind", string(k))))
		}
	}
	t.recordMutual(ctx, rep.Mutual)
	t.recordCauses(ctx, rep.Causes)
	if rep.Collective != nil && !rep.Started.IsZero() {
		// Two one-shot processes can report exactly the same number of
		// paths. Export the run's end time once to distinguish them.
		for _, c := range rep.Causes {
			if c.Code == model.CauseCollectiveContention {
				t.collectiveAt.Record(ctx, unixSeconds(rep.Started.Add(rep.Elapsed)), metric.WithAttributes(
					attribute.String("code", c.Code), attribute.String("confidence", string(c.Confidence))))
				break
			}
		}
	}
}

// RecordDrift writes every tracked path's state against its own idle history
// (--drift-tracking) after a confirmed idle run. The change of a path whose
// state is unknown is not written, nor its threshold: there is none, and a 0
// would read as a path that has not moved.
func (t *Telemetry) RecordDrift(ctx context.Context, paths []model.PathDrift) {
	if t == nil {
		return
	}
	for _, p := range paths {
		attrs := metric.WithAttributes(attribute.String("rnic", p.RNIC), attribute.String("endpoint", p.Endpoint))
		reason := p.Reason
		if p.Status != model.DriftUnknown {
			reason = model.DriftReasonNone
		}
		t.driftSt.Record(ctx, driftStatusCode(p.Status), attrs)
		t.driftWhy.Record(ctx, driftReasonCode(reason), attrs)
		if p.Status == model.DriftUnknown {
			continue
		}
		for _, c := range p.Changes {
			signal := metric.WithAttributes(
				attribute.String("rnic", p.RNIC),
				attribute.String("endpoint", p.Endpoint),
				attribute.String("signal", string(c.Signal)),
			)
			t.driftChg.Record(ctx, c.Change, signal)
			t.driftTh.Record(ctx, c.Threshold, signal)
		}
	}
}

// RecordMutual writes the scheduled mutual probe's window between engine runs,
// so hostping.mutual.* follows the probe (every --metric-interval) rather than
// the engine's run schedule.
func (t *Telemetry) RecordMutual(ctx context.Context, ms []model.MutualMeasurement) {
	if t == nil {
		return
	}
	t.recordMutual(ctx, ms)
}

func (t *Telemetry) recordMutual(ctx context.Context, ms []model.MutualMeasurement) {
	for _, m := range ms {
		attrs := metric.WithAttributes(attribute.String("src", m.Src), attribute.String("dst", m.Dst))
		t.mutualR.Record(ctx, float64(m.RTTnsP50)/1000.0, attrs)
		t.mutualL.Record(ctx, m.LossRatio, attrs)
		if r, ok := m.TimeoutRatio(); ok {
			t.mutualT.Record(ctx, r, attrs)
		}
	}
}

// recordVerbs writes hostping.verb.duration for one path. A probe that
// reported no timings (VerbNs zero) writes nothing rather than a false 0 µs.
// gpu_alloc exists only for GPU endpoints, so a memory path never gets that
// series; the rest are written on every report, so none goes stale. With
// --metrics-verb-durations=false nothing is written at all.
func (t *Telemetry) recordVerbs(ctx context.Context, p model.PathMeasurement) {
	if t.verbsOff || p.Verbs == (model.VerbNs{}) {
		return
	}
	rec := func(verb string, ns uint64) {
		t.verbDur.Record(ctx, float64(ns)/1000.0, metric.WithAttributes(
			attribute.String("rnic", p.RNIC),
			attribute.String("endpoint", p.Endpoint),
			attribute.String("endpoint_kind", string(p.EndpointKind)),
			attribute.String("verb", verb),
		))
	}
	if p.EndpointKind == model.EndpointGPU {
		rec("gpu_alloc", p.Verbs.GPUAlloc)
	}
	rec("mr_reg", p.Verbs.MRReg)
	rec("qp_setup", p.Verbs.QPSetup)
	// Only with --mem-warmup, and then on every memory path of the report.
	if p.Verbs.MemWarmup > 0 {
		rec("mem_warmup", p.Verbs.MemWarmup)
	}
}

// RecordRates writes one monitor poll to the RNIC counter instruments. A pause
// ratio or drop delta that was not measured on this poll (no source, unread,
// or re-baselining) is not recorded: an absent series, never a healthy 0. Nor
// is the throughput of a poll whose byte counters were reset.
func (t *Telemetry) RecordRates(ctx context.Context, rates []model.RNICRates) {
	if t == nil {
		return
	}
	for _, r := range rates {
		attrs := metric.WithAttributes(attribute.String("rnic", r.Device))
		if !r.BytesReset {
			t.thp.Record(ctx, float64(r.ThroughputBPS), attrs)
		}
		if r.PauseKnown {
			t.pause.Record(ctx, r.PauseDurationRatio, attrs)
		}
		if r.DropKnown {
			t.drops.Record(ctx, int64(r.DropDelta), attrs) //nolint:gosec // G115: one poll's drop delta never reaches 2^63
		}
	}
}

// Values of hostping.pcie.link.errors' severity attribute.
const (
	// PCIeCorrectable: the correctable link errors (Receiver Error, Bad TLP,
	// Bad DLLP, REPLAY_NUM Rollover, Replay Timer Timeout).
	PCIeCorrectable = "correctable"
	// PCIeUncorrectable: the uncorrectable link errors (Data Link Protocol
	// Error, Surprise Down).
	PCIeUncorrectable = "uncorrectable"
)

// RecordPCIe writes one passive sample of the PCIe links to
// hostping.pcie.link.errors and hostping.pcie.link.error_budget. Only a link
// whose counters were differenced on the sample is written, zero included, so
// a link that cannot be read, or is being re-baselined, has no series (or
// keeps its last value) instead of a healthy 0. The budget is written only
// when the negotiated link gave one.
func (t *Telemetry) RecordPCIe(ctx context.Context, p *model.PCIePassive) {
	if t == nil || p == nil || !p.Sampled {
		return
	}
	// Synchronous gauges retain the last value. Invalidate missing links
	// once, without resetting their counters or inventing a zero budget.
	t.pcieMu.Lock()
	defer t.pcieMu.Unlock()
	current := make(map[string]bool, len(p.Errors))
	for _, e := range p.Errors {
		name := orUnknown(e.Link)
		link := attribute.String("link", name)
		t.pcieErrors.Add(ctx, countValue(e.Correctable), metric.WithAttributes(link, attribute.String("severity", PCIeCorrectable)))
		t.pcieErrors.Add(ctx, countValue(e.Uncorrectable), metric.WithAttributes(link, attribute.String("severity", PCIeUncorrectable)))
		if e.PendingOnly {
			// A first delivery can already be stale, even without a lastAER entry.
			opts := metric.WithAttributes(link)
			t.pcieValid.Record(ctx, 0, opts)
			t.budgetValid.Record(ctx, 0, opts)
			continue
		}
		current[name] = true
		var valid int64
		if e.BudgetPerMinute > 0 {
			valid = 1
			t.pcieBudget.Record(ctx, e.BudgetPerMinute, metric.WithAttributes(link))
		}
		t.pcieValid.Record(ctx, 1, metric.WithAttributes(link))
		t.budgetValid.Record(ctx, valid, metric.WithAttributes(link))
	}
	for name := range t.lastAER {
		if !current[name] {
			opts := metric.WithAttributes(attribute.String("link", name))
			t.pcieValid.Record(ctx, 0, opts)
			t.budgetValid.Record(ctx, 0, opts)
		}
	}
	t.lastAER = current
}

// countValue is a counter delta as the int64 an OpenTelemetry counter takes,
// saturated instead of wrapped to a negative value.
func countValue(v uint64) int64 {
	if v > math.MaxInt64 {
		return math.MaxInt64
	}
	return int64(v)
}

// RecordPassive counts the causes of a passive report (model.TriggerPassive)
// in hostping.diagnosis.count. No engine run is behind such a report, so
// nothing else is written: the run counters, the path and link gauges and
// hostping.host.idle keep what the last run left.
func (t *Telemetry) RecordPassive(ctx context.Context, rep model.Report) {
	if t == nil {
		return
	}
	t.recordCauses(ctx, rep.Causes)
}

func (t *Telemetry) recordCauses(ctx context.Context, causes []model.RootCause) {
	for _, c := range causes {
		t.diag.Add(ctx, 1, metric.WithAttributes(attribute.String("code", c.Code), attribute.String("confidence", string(c.Confidence))))
	}
}

// RecordCPULoad records each NUMA node's CPU busy fraction from a monitor
// poll. A node whose load was not read records nothing.
func (t *Telemetry) RecordCPULoad(ctx context.Context, loads []model.CPULoad) {
	if t == nil {
		return
	}
	for _, l := range loads {
		t.cpuBusy.Record(ctx, l.Busy, metric.WithAttributes(
			attribute.String("numa", strconv.Itoa(l.NUMA)),
			attribute.String("socket", strconv.Itoa(l.Socket)),
		))
	}
}

// Shutdown is a no-op on a nil Telemetry, which is what a one-shot run without
// exporters gets.
func (t *Telemetry) Shutdown(ctx context.Context) error {
	if t == nil {
		return nil
	}
	if t.http != nil {
		_ = t.http.Shutdown(ctx)
	}
	if t.provider != nil {
		return t.provider.Shutdown(ctx)
	}
	return nil
}

// RecordReplay keeps the cumulative total through unknown intervals.
func (t *Telemetry) RecordReplay(ctx context.Context, link string, delta *int) {
	if t == nil {
		return
	}
	opts := metric.WithAttributes(attribute.String("link", orUnknown(link)))
	var valid int64
	if delta != nil {
		t.replays.Add(ctx, int64(*delta), opts)
		valid = 1
	}
	t.replayValid.Record(ctx, valid, opts)
}
