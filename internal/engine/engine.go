package engine

import (
	"context"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/baseline"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/logging"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// Prober measures one RNIC→endpoint loopback and RNIC↔RNIC mutual connectivity.
type Prober interface {
	Loopback(ctx context.Context, rnic model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error)
	Mutual(ctx context.Context, src, dst model.RNIC) (model.MutualMeasurement, error)
}

// MutualWindow is the scheduled mutual probe (internal/mutual): each pair's
// probes over a sliding window. ready is false until one window has filled.
type MutualWindow interface {
	Snapshot() (ms []model.MutualMeasurement, ready bool)
}

type Engine struct {
	Cfg    config.Config
	Graph  topology.Graph
	Prober Prober
	// Mutual, when set, supplies the mutual measurements from the daemon's
	// probe schedule (ToN'24 §IV-A-2) instead of a burst of probes per run.
	// Until its window has filled, the run falls back to the burst.
	Mutual MutualWindow
	Gray   map[string]int
	// SlowMR counts, per GPU endpoint, the consecutive idle runs whose
	// registration time crossed the gpu_mr_registration_slow threshold.
	SlowMR map[string]int
	// Latency counts, per path keyed "rnic->endpoint", the consecutive idle
	// runs that read the path latency-abnormal against its siblings.
	Latency map[string]int
	// OneShot marks an engine that runs once and keeps nothing (hostping
	// --once, hostpingctl diagnose): with no earlier run to persist across,
	// a sibling latency verdict is reported when its paired recheck
	// confirmed it (analyzer.Input.OneShot).
	OneShot bool
	// Logf receives the aggregated engine reports (skipped endpoints, an empty
	// mutual pair set). A nil Logf logs through zerolog, which is
	// where the agent writes everything else.
	Logf func(format string, args ...any)
	// SkipLatencyRecheck turns off the paired latency re-measurement
	// (recheckLatency). Calibrate sets it: it reads only the sweep's
	// readings, never the latency verdict, so the recheck would only
	// lengthen each calibration run.
	SkipLatencyRecheck bool
	// SkipBWRecheck turns off the paired re-read of idle bandwidth verdicts
	// (recheckIdleBandwidth). Calibrate sets it too: it reads only the
	// sweep's bandwidths, never a verdict.
	SkipBWRecheck bool

	// lastLogged is, per topic, the key of the state last logged by the
	// reports that speak only when that state changes (reportSkips,
	// reportMutualPairs, reportInfiniBandExcluded, reportAddressing); see
	// changed.
	lastLogged map[string]string

	// latencyRechecks counts the runs that planned a latency recheck. It is
	// the rotating offset of analyzer.PlanLatencyRecheck, so the per-run cap
	// moves over the candidates from run to run; a one-shot engine passes 0.
	latencyRechecks int
}

// The topics of lastLogged. Addressing is logged per RNIC, so its topic
// carries the RNIC ID.
const (
	logSkips       = "skips"
	logMutualPairs = "mutual_pairs"
	logMutualSkips = "mutual_skips"
	logIBExcluded  = "ib_excluded"
	logAddressing  = "addressing:"
)

// changed reports whether key differs from what topic last logged, and
// records it. The daemon runs the engine on every trigger, so a report that
// calls it states a standing condition once, when it appears or changes,
// instead of on every run. A topic never logged has the empty key: an empty
// state on the first run is not a change.
func (e *Engine) changed(topic, key string) bool {
	if e.lastLogged[topic] == key {
		return false
	}
	if e.lastLogged == nil {
		e.lastLogged = map[string]string{}
	}
	e.lastLogged[topic] = key
	return true
}

func New(cfg config.Config, g topology.Graph, p Prober) *Engine {
	return &Engine{Cfg: cfg, Graph: g, Prober: p, Gray: map[string]int{}, SlowMR: map[string]int{}, Latency: map[string]int{}}
}

// Streaks is a copy of the evidence the engine carries from run to run, taken
// by SnapshotStreaks: the per-link consecutive-gray counters, the per-GPU
// count of consecutive idle runs with slow memory registration, and the
// per-path count of consecutive idle runs latency-abnormal against siblings.
type Streaks struct {
	Gray    map[string]int
	SlowMR  map[string]int
	Latency map[string]int
}

// SnapshotStreaks returns a deep copy of the engine's streaks, so a run whose
// report is later thrown away can be undone with RestoreStreaks.
func (e *Engine) SnapshotStreaks() Streaks {
	return Streaks{Gray: cloneCounts(e.Gray), SlowMR: cloneCounts(e.SlowMR), Latency: cloneCounts(e.Latency)}
}

// RestoreStreaks puts back streaks taken by SnapshotStreaks, so a discarded
// run leaves no streak behind: a series of runs polluted by returning load
// must not add up to a flapping, slow-registration or path-latency diagnosis.
// The state is copied, so s stays usable. A latency streak of a path the
// graph no longer has is dropped.
func (e *Engine) RestoreStreaks(s Streaks) {
	e.Gray = cloneCounts(s.Gray)
	e.SlowMR = cloneCounts(s.SlowMR)
	e.Latency = cloneCounts(s.Latency)
	for k := range e.Latency {
		rnic, ep, ok := strings.Cut(k, "->")
		if _, found := e.Graph.Path(rnic, ep); !ok || !found {
			delete(e.Latency, k)
		}
	}
}

// cloneCounts copies a counter map; nil becomes an empty map.
func cloneCounts(m map[string]int) map[string]int {
	out := make(map[string]int, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

type RunRequest struct {
	Trigger   model.Trigger
	Mode      model.RunMode
	BusyRNICs map[string]bool
	Util      map[string]float64
	PCIe      map[string]model.PCIeConfig
	Hints     map[string]string
	HostIdle  bool
	// DropDelta is each RNIC's drop-counter deltas on the poll that started
	// the run (monitor.Decision.DropDelta).
	DropDelta map[string]model.RNICDrops
	// GPUComputeMode is each GPU's compute mode by endpoint ID. A GPU whose
	// mode blocks probing (model.ComputeModeBlocksProbe) is skipped with
	// ErrComputeMode; a GPU absent here is unknown and probed as before.
	GPUComputeMode map[string]string
	// CPULoad is each NUMA node's CPU load on the poll that started the run
	// (monitor.Decision.CPULoad). An abnormal path through a package with a
	// High node is judged cpu_busy. It is copied into the report.
	CPULoad []model.CPULoad
	// OnlyRNICs, when not nil, restricts the sweep and the mutual burst to
	// these RNICs (a pcie_link run, monitor.Decision.ProbeRNICs). Every
	// other RNIC is left unprobed and its links untested. Nil sweeps every
	// RNIC.
	OnlyRNICs map[string]bool
	// PCIeLinks is the passive findings on PCIe links that stand as the run
	// starts (model.PCIePassive.Findings). The proven ones become
	// pcie_link_errors causes; all of them are copied into the report.
	PCIeLinks []model.PCIeLinkFinding
}

// sweeps reports whether the run probes RNIC id.
func (r RunRequest) sweeps(id string) bool {
	return r.OnlyRNICs == nil || r.OnlyRNICs[id]
}

// GPUReleaser is an optional Prober extension: ReleaseGPU hands back whatever
// GPU context the run's probes created, so an idle daemon holds none between
// runs. Run calls it once at the end of every run, however the run ends.
type GPUReleaser interface {
	ReleaseGPU()
}

func (e *Engine) Run(ctx context.Context, req RunRequest) (model.Report, error) {
	if req.Mode == "" {
		req.Mode = model.ModeIdle
	}
	started := time.Now()
	host, _ := os.Hostname()
	ov, err := e.Cfg.Overrides()
	if err != nil {
		return model.Report{}, fmt.Errorf("baseline: %w", err)
	}
	if r, ok := e.Prober.(GPUReleaser); ok {
		defer r.ReleaseGPU()
	}
	var ms []model.PathMeasurement
	var skips []probeSkip
	for _, n := range e.Graph.RNICs {
		if !req.sweeps(n.ID) {
			continue
		}
		got, skipped, err := e.sweepRNIC(ctx, req, n)
		if err != nil {
			return model.Report{}, err
		}
		ms = append(ms, got...)
		skips = append(skips, skipped...)
	}
	if len(ms) == 0 {
		return model.Report{}, noLoopbackError(skips)
	}
	// Some endpoints answered and some did not: the run continues on a partial
	// mesh, so say which endpoints are missing and why before analysing it.
	groups := groupSkips(skips)
	if req.OnlyRNICs == nil {
		// A run of a few RNICs says nothing about the reasons endpoints are
		// skipped on the rest of the host: logging its set would announce a
		// change, and the next full run would announce it back.
		e.reportSkips(groups)
	}

	recheck, capped, err := e.recheckLatency(ctx, req, ms, ov)
	if err != nil {
		return model.Report{}, err
	}
	busyRecheck, err := e.recheckBusy(ctx, req, ms, ov)
	if err != nil {
		return model.Report{}, err
	}
	bwRecheck, err := e.recheckIdleBandwidth(ctx, req, ms, ov)
	if err != nil {
		return model.Report{}, err
	}

	e.reportInfiniBandExcluded()
	pairs := e.Graph.MutualPairsFor(e.Cfg.MutualScope, e.Cfg.MutualInfiniBand)
	e.reportMutualPairs(pairs)
	mutual, err := e.mutual(ctx, req, pairs)
	if err != nil {
		return model.Report{}, err
	}
	for i := range mutual {
		mutual[i].CounterDrops = req.DropDelta[mutual[i].Src].FaultTotal() + req.DropDelta[mutual[i].Dst].FaultTotal()
	}
	markCrossRail(e.Graph, mutual)

	in := analyzer.Input{
		Graph:        e.Graph,
		Cfg:          e.Cfg,
		Mode:         req.Mode,
		BusyRNICs:    req.BusyRNICs,
		Measurements: ms,
		Mutual:       mutual,
		Util:         req.Util,
		PCIe:         req.PCIe,
		RNICHints:    req.Hints,
		GrayHits:     e.Gray,
		SlowMRHits:   e.SlowMR,
		LatencyHits:  e.Latency,
		OneShot:      e.OneShot,
		DropDelta:    req.DropDelta,
		Bases:        ov,
		// The recheck changes only latency verdicts: ms keeps the sweep's
		// readings, so bandwidth status and its diagnoses are as before.
		LatencyRecheck: recheck,
		// The candidates past the recheck's cap: unconfirmed, so they
		// neither extend a latency streak nor become a cause this run.
		LatencyRecheckSkipped: capped,
		// Likewise the busy recheck changes only bandwidth verdicts, never
		// the readings in ms.
		BusyRecheck: busyRecheck,
		// And the idle bandwidth recheck, likewise.
		BWRecheck:      bwRecheck,
		CPUBusySockets: model.CPUBusySockets(req.CPULoad),
		PCIeLinks:      req.PCIeLinks,
	}
	res := analyzer.Analyze(in)
	e.Gray = res.GrayHits
	e.SlowMR = res.SlowMRHits
	e.Latency = res.LatencyHits

	abn := abnormalRNICs(res.Paths)
	elapsed := time.Since(started)

	return model.Report{
		Trigger:          req.Trigger,
		Mode:             req.Mode,
		Host:             host,
		Started:          started,
		Elapsed:          elapsed,
		ElapsedNs:        elapsed.Nanoseconds(),
		Paths:            res.Paths,
		SkippedEndpoints: skippedEndpoints(groups),
		Links:            res.Links,
		Causes:           res.Causes,
		Mutual:           mutual,
		HostIdle:         req.HostIdle,
		AbnormalRNIC:     abn,
		Baselines:        baseline.Tables(e.Graph.RNICs, ov),
		CPULoad:          req.CPULoad,
		PCIeLinks:        req.PCIeLinks,
	}, nil
}

// abnormalRNICs is the RNIC of every abnormal path, each once, in path order.
func abnormalRNICs(paths []model.PathMeasurement) []string {
	var out []string
	seen := map[string]struct{}{}
	for _, p := range paths {
		if p.Status != model.PathAbnormal {
			continue
		}
		if _, ok := seen[p.RNIC]; !ok {
			out = append(out, p.RNIC)
			seen[p.RNIC] = struct{}{}
		}
	}
	return out
}

// reportInfiniBandExcluded says once per process which InfiniBand RNICs the
// mutual probe leaves out (all of them, unless --mutual-infiniband). The graph
// is fixed for the life of the process, so once is enough.
func (e *Engine) reportInfiniBandExcluded() {
	if e.Cfg.MutualInfiniBand || !e.changed(logIBExcluded, "logged") {
		return
	}
	ids := e.Graph.InfiniBandRNICs()
	if len(ids) == 0 {
		return
	}
	e.logf("hostping: mutual probe leaves out %d InfiniBand RNIC(s) %v; --mutual-infiniband pairs them by subnet prefix, which cannot tell apart separate fabrics that share the default prefix",
		len(ids), ids)
}

// reportAddressing logs how the live loopback probes of an RNIC addressed its
// port (RoCEv2 GID, InfiniBand LID, or LID plus GRH), once per RNIC and again
// whenever it changes. The simulator reports no addressing and logs nothing.
func (e *Engine) reportAddressing(n model.RNIC, a model.PortAddressing) {
	if a.Mode == "" {
		return
	}
	if !e.changed(logAddressing+n.ID, fmt.Sprintf("%q %d %d", a.Mode, a.Port, a.LID)) {
		return
	}
	e.logf("hostping: loopback addressing rnic=%s device=%s link_layer=%s mode=%s port=%d lid=%d",
		n.ID, n.Device, n.LinkLayer, a.Mode, a.Port, a.LID)
}

func (e *Engine) logf(format string, args ...any) {
	if e.Logf != nil {
		e.Logf(format, args...)
		return
	}
	logging.Infof(format, args...)
}
