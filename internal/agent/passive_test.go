package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/telemetry"
	"github.com/yuuki/hostping/internal/topology"
)

// passiveDaemon is the daemon loop over the simulated Fig.2 host with the
// passive PCIe reading on, on a clock the test steps: the monitor, the
// simulated AER counters and the passive report pace all read it.
type passiveDaemon struct {
	*daemon
	t        *testing.T
	clk      time.Time
	counters map[string]model.RNICCounters
	// busy is the RNICs that carry 90 % of line rate on every step.
	busy   []string
	tx     uint64
	out    bytes.Buffer
	logs   []string
	reader *sdkmetric.ManualReader
	world  *sim.World
}

func newPassiveDaemon(t *testing.T, cfg config.Config, fault string, busy ...string) *passiveDaemon {
	t.Helper()
	g := topology.Fig2()
	w := sim.New(g)
	if err := w.ApplyFault(fault); err != nil {
		t.Fatal(err)
	}
	pd := &passiveDaemon{t: t, clk: time.Unix(1_700_000_000, 0), counters: map[string]model.RNICCounters{}, busy: busy, world: w}
	now := func() time.Time { return pd.clk }
	logf := func(f string, a ...any) { pd.logs = append(pd.logs, fmt.Sprintf(f, a...)) }

	gpus := idleGPUs(g, nil)
	if len(busy) > 0 {
		// A loaded host: its GPUs compute.
		for i := range gpus {
			gpus[i].Idle, gpus[i].Util = false, 90
		}
	}
	s := monitor.StaticSampler{Counters: pd.counters, GPU: gpus, PCIe: simPCIeLinks(w, g, now)}
	mon := monitor.New(cfg, g, s)
	mon.Logf = logf
	mon.Now = now
	eng := engine.New(cfg, g, sim.Prober{World: w})
	eng.Logf = logf

	pd.reader = sdkmetric.NewManualReader()
	provider := sdkmetric.NewMeterProvider(sdkmetric.WithReader(pd.reader))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tel, err := telemetry.New(provider)
	if err != nil {
		t.Fatal(err)
	}
	pd.daemon = &daemon{
		rig:     &rig{g: g, eng: eng, host: simHost{world: w}, mon: mon, logf: logf},
		tel:     tel,
		live:    telemetry.NewLiveness(cfg.MetricInterval, now),
		rp:      &reporter{format: config.ReportFormatJSON, stdout: &pd.out, now: now, logf: logf},
		passive: newPassiveWatch(cfg, g, logf),
		now:     now,
	}
	mon.ObservePCIe = pd.passive.observe
	mon.PCIeNeed = pd.passive.need
	return pd
}

// step advances the clock by one second of load on the busy RNICs and runs
// one tick of the loop.
func (pd *passiveDaemon) step() {
	pd.t.Helper()
	pd.stepFor(time.Second)
}

// stepFor advances the clock by d of load on the busy RNICs and runs one tick
// of the loop: a daemon whose --metric-interval is d.
func (pd *passiveDaemon) stepFor(d time.Duration) {
	pd.t.Helper()
	pd.clk = pd.clk.Add(d)
	pd.tx += uint64(0.9 * 200e9 / 8 * d.Seconds())
	for _, id := range pd.busy {
		pd.counters[id] = model.RNICCounters{TxBytes: pd.tx}
	}
	if !pd.tick(context.Background()) {
		pd.t.Fatal("tick stopped the loop without a shutdown")
	}
}

// reports decodes the reports written since the last call.
func (pd *passiveDaemon) reports() []model.Report {
	pd.t.Helper()
	var out []model.Report
	for _, line := range strings.Split(strings.TrimSpace(pd.out.String()), "\n") {
		if line == "" {
			continue
		}
		// The statuses marshal as words and have no decoder, so only what
		// the tests read is taken from the line.
		var raw struct {
			Trigger model.Trigger `json:"trigger"`
			Mode    model.RunMode `json:"mode"`
			Paths   []struct {
				RNIC     string `json:"rnic"`
				Endpoint string `json:"endpoint"`
			} `json:"paths"`
			Causes []model.RootCause `json:"causes"`
			Links  []struct {
				ID string `json:"id"`
			} `json:"links"`
			HostIdle  bool                    `json:"host_idle"`
			PCIeLinks []model.PCIeLinkFinding `json:"pcie_links"`
		}
		if err := json.Unmarshal([]byte(line), &raw); err != nil {
			pd.t.Fatalf("report of %d bytes does not decode: %v", len(line), err)
		}
		rep := model.Report{Trigger: raw.Trigger, Mode: raw.Mode, Causes: raw.Causes, HostIdle: raw.HostIdle, PCIeLinks: raw.PCIeLinks}
		for _, m := range raw.Paths {
			rep.Paths = append(rep.Paths, model.PathMeasurement{RNIC: m.RNIC, Endpoint: m.Endpoint})
		}
		for _, l := range raw.Links {
			rep.Links = append(rep.Links, model.LinkState{ID: l.ID})
		}
		// The raw line shows the shape the consumers of a passive report
		// rely on.
		if raw.Trigger == model.TriggerPassive && (!strings.Contains(line, `"paths":[]`) || !strings.Contains(line, `"links":[]`)) {
			pd.t.Fatalf("passive report does not spell its paths and links as empty lists: %.200s", line)
		}
		out = append(out, rep)
	}
	pd.out.Reset()
	return out
}

func (pd *passiveDaemon) metrics() metrics {
	pd.t.Helper()
	var rm metricdata.ResourceMetrics
	if err := pd.reader.Collect(context.Background(), &rm); err != nil {
		pd.t.Fatal(err)
	}
	out := metrics{}
	for _, sm := range rm.ScopeMetrics {
		for _, m := range sm.Metrics {
			out[m.Name] = m
		}
	}
	return out
}

// sum is a counter's value over the series whose attributes include want
// (key=value pairs); ok is false when no series does.
func (ms metrics) sum(name string, want ...string) (total int64, ok bool) {
	m, found := ms[name]
	if !found {
		return 0, false
	}
	for _, dp := range m.Data.(metricdata.Sum[int64]).DataPoints {
		match := true
		for i := 0; i+1 < len(want); i += 2 {
			if v, has := dp.Attributes.Value(attribute.Key(want[i])); !has || v.AsString() != want[i+1] {
				match = false
			}
		}
		if match {
			total += dp.Value
			ok = true
		}
	}
	return total, ok
}

func passiveConfig() config.Config {
	cfg := config.Defaults()
	cfg.IdleInterval = 5 * time.Minute
	cfg.PCIeInterval = 10 * time.Second
	return cfg
}

// The case the passive reading exists for: a host that stays loaded without
// PFC pauses or drops starts no run, and a GPU link there begins to count
// link errors far over its budget. No probe is sent; the verdict is reported
// when the counters prove it, and again every --idle-interval while it
// stands.
func TestDaemonPassiveReportOnALoadedHost(t *testing.T) {
	pd := newPassiveDaemon(t, passiveConfig(), "aer:pcie.gpu3", "rnic0", "rnic1", "rnic2", "rnic3")

	// Two windows over the budget: a suspect, logged, not reported.
	for i := 0; i < 150; i++ {
		pd.step()
	}
	if got := pd.reports(); len(got) != 0 {
		t.Fatalf("reports %+v before the third window, want none: a suspect is a hint", got)
	}
	if !slices.ContainsFunc(pd.logs, func(l string) bool { return strings.Contains(l, "pcie.gpu3: suspect") }) {
		t.Fatalf("the suspect was not logged: %q", pd.logs)
	}

	// The third window closes at the sample 180 s after the first.
	for i := 0; i < 40; i++ {
		pd.step()
	}
	got := pd.reports()
	if len(got) != 1 {
		t.Fatalf("%d reports after the third window, want the one passive report", len(got))
	}
	rep := got[0]
	if rep.Trigger != model.TriggerPassive || rep.Mode != model.ModePassive || len(rep.Paths) != 0 || len(rep.Links) != 0 || rep.HostIdle {
		t.Fatalf("report %+v, want a passive one with no path and no link state on a host that is not idle", rep)
	}
	if len(rep.Causes) != 1 {
		t.Fatalf("causes %+v, want pcie_link_errors only", rep.Causes)
	}
	c := rep.Causes[0]
	if c.Code != model.CausePCIeLinkErrors || c.Confidence != model.ConfidenceMedium || !slices.Equal(c.Links, []string{"pcie.gpu3"}) || !slices.Equal(c.Endpoints, []string{"gpu3"}) {
		t.Fatalf("cause %+v, want pcie_link_errors [medium] on pcie.gpu3", c)
	}
	if !strings.Contains(c.Evidence, "1000 link errors/min against a budget of 16/min in the last window; 1000/min across the last 3 windows against the 16/min the budget allows them, over it in 3 of them (1 time, at most 3 in a row)") || !strings.HasSuffix(c.Evidence, "read without a probe (counters only)") {
		t.Fatalf("evidence %q", c.Evidence)
	}
	if len(rep.PCIeLinks) != 1 || rep.PCIeLinks[0].State != model.PCIeLinkSustained {
		t.Fatalf("report findings %+v", rep.PCIeLinks)
	}
	if !slices.ContainsFunc(pd.logs, func(l string) bool {
		return strings.HasPrefix(l, "hostping diagnosis [medium] pcie_link_errors")
	}) {
		t.Fatalf("no diagnosis log line: %q", pd.logs)
	}

	// It is a verdict without an engine run: the diagnosis is counted, and
	// nothing that describes a run is written.
	ms := pd.metrics()
	if n, _ := ms.sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors, "confidence", "medium"); n != 1 {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors,medium} = %d, want 1", n)
	}
	if n, ok := ms.sum("hostping.engine.run.count"); ok {
		t.Fatalf("hostping.engine.run.count = %d for a report no run is behind", n)
	}
	for _, name := range []string{"hostping.path.status_code", "hostping.link.status_code", "hostping.host.idle", "hostping.engine.last_success_timestamp", "hostping.engine.last_run_timestamp"} {
		if _, ok := ms[name]; ok {
			t.Fatalf("%s written by a passive report", name)
		}
	}
	// The counters behind it: 1000 a minute on pcie.gpu3 since the first
	// sample, none on a quiet link, which still has its series at 0.
	if n, _ := ms.sum("hostping.pcie.link.errors", "link", "pcie.gpu3", "severity", telemetry.PCIeCorrectable); n < 3000 || n > 3400 {
		t.Fatalf("hostping.pcie.link.errors{pcie.gpu3} = %d, want about 3000 after three minutes", n)
	}
	if n, ok := ms.sum("hostping.pcie.link.errors", "link", "pcie.gpu0", "severity", telemetry.PCIeCorrectable); !ok || n != 0 {
		t.Fatalf("hostping.pcie.link.errors{pcie.gpu0} = %d (exported %v), want a series at 0", n, ok)
	}
	if n, ok := ms.sum("hostping.pcie.link.errors", "link", "pcie.gpu3", "severity", telemetry.PCIeUncorrectable); !ok || n != 0 {
		t.Fatalf("uncorrectable errors on pcie.gpu3 = %d (exported %v), want a series at 0", n, ok)
	}

	// While it stands it is reported once per --idle-interval, the pace at
	// which an idle host would repeat it, so a rule that wants a code in two
	// reports can see it on a host that never goes idle.
	for i := 0; i < 290; i++ {
		pd.step()
	}
	if got := pd.reports(); len(got) != 0 {
		t.Fatalf("%d more reports within one idle interval of the first, want none", len(got))
	}
	for i := 0; i < 20; i++ {
		pd.step()
	}
	if got := pd.reports(); len(got) != 1 || got[0].Trigger != model.TriggerPassive {
		t.Fatalf("reports %+v one idle interval after the first, want the passive report again", got)
	}
	if n, _ := pd.metrics().sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors); n != 2 {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors} = %d, want 2", n)
	}
}

// A link error rate within the budget is no finding however long it lasts:
// nothing is reported and nothing is logged about the link.
func TestDaemonPassiveWithinBudgetReportsNothing(t *testing.T) {
	pd := newPassiveDaemon(t, passiveConfig(), "aer:pcie.gpu3=12", "rnic0")
	for i := 0; i < 900; i++ {
		pd.step()
	}
	if got := pd.reports(); len(got) != 0 {
		t.Fatalf("reports %+v for 12 link errors a minute on a link allowed 16", got)
	}
	if slices.ContainsFunc(pd.logs, func(l string) bool { return strings.Contains(l, "pcie.gpu3") }) {
		t.Fatalf("pcie.gpu3 logged: %q", pd.logs)
	}
	if n, _ := pd.metrics().sum("hostping.pcie.link.errors", "link", "pcie.gpu3", "severity", telemetry.PCIeCorrectable); n < 170 || n > 180 {
		t.Fatalf("hostping.pcie.link.errors{pcie.gpu3} = %d, want the errors counted all the same (about 178)", n)
	}
}

// A link that trained below its capability is reported once it read the same
// on two passive samples, by the down-train rule an engine run applies and
// at the confidence that rule gives config space alone.
func TestDaemonPassiveDownTrainOnALoadedHost(t *testing.T) {
	pd := newPassiveDaemon(t, passiveConfig(), "rnic_pcie:rnic2", "rnic0")
	for i := 0; i < 9; i++ {
		pd.step()
	}
	if got := pd.reports(); len(got) != 0 {
		t.Fatalf("reports %+v after one passive sample, want none: one read can catch a link retraining", got)
	}
	for i := 0; i < 5; i++ {
		pd.step()
	}
	got := pd.reports()
	if len(got) != 1 || got[0].Trigger != model.TriggerPassive || len(got[0].Causes) != 1 {
		t.Fatalf("reports %+v after two samples, want one passive report with one cause", got)
	}
	c := got[0].Causes[0]
	if c.Code != model.CauseRNICPCIeFailure || c.Confidence != model.ConfidenceMedium || !slices.Equal(c.RNICs, []string{"rnic2"}) {
		t.Fatalf("cause %+v, want rnic_pcie_failure [medium] on rnic2", c)
	}
	if want := "PCIe 16.0 GT/s PCIe x4 (max 16.0 GT/s PCIe x16, port max 16.0 GT/s PCIe x16) trained below its width capability; 63 Gb/s cannot carry the 200 Gb/s line rate; read without a probe on two consecutive samples (config space only)"; c.Evidence != want {
		t.Fatalf("evidence %q, want %q", c.Evidence, want)
	}
	if len(got[0].PCIeLinks) != 0 {
		t.Fatalf("report findings %+v for a link with no link errors", got[0].PCIeLinks)
	}
}

// On an idle host the idle run reads the same config space and is handed the
// same findings, so its report names the passive causes and no passive
// report repeats them inside the interval.
func TestDaemonPassiveCausesRideTheIdleRun(t *testing.T) {
	cfg := passiveConfig()
	pd := newPassiveDaemon(t, cfg, "aer:pcie.gpu3")
	var all []model.Report
	for i := 0; i < 600; i++ {
		pd.step()
		all = append(all, pd.reports()...)
	}
	var passive, runs, runsNaming int
	for _, rep := range all {
		named := slices.ContainsFunc(rep.Causes, func(c model.RootCause) bool { return c.Code == model.CausePCIeLinkErrors })
		switch rep.Trigger {
		case model.TriggerPassive:
			passive++
		case model.TriggerIdle:
			runs++
			if named {
				runsNaming++
				if len(rep.PCIeLinks) != 1 || len(rep.Paths) == 0 {
					t.Fatalf("idle report %+v, want its paths and the finding", rep)
				}
			}
		default:
			t.Fatalf("report with trigger %q on an idle host", rep.Trigger)
		}
	}
	// Idle runs start at t=1 s, 5 min and 10 min; the finding is proven from
	// t=3 min on, so the second run is the first to name it. The passive
	// report at t=3 min is the only one: the run two minutes later counts as
	// the next report of the cause.
	if runs < 2 || runsNaming < 1 {
		t.Fatalf("%d idle reports, %d naming pcie_link_errors; want at least 2 and 1", runs, runsNaming)
	}
	if passive != 1 {
		t.Fatalf("%d passive reports, want 1: the idle runs carry the cause from then on", passive)
	}
}

// With --pcie-probe-interval the suspect alone starts a run on a loaded
// host, of the one RNIC whose busy probes cross the link.
func TestDaemonPCIeLinkRunOnALoadedHost(t *testing.T) {
	cfg := passiveConfig()
	cfg.PCIeProbeInterval = 10 * time.Minute
	pd := newPassiveDaemon(t, cfg, "aer:pcie.gpu3;gpu_pcie:gpu3", "rnic0", "rnic1")
	// The passive reading names gpu3's narrow link after two samples; the
	// pcie_link run starts on that same ready poll, and then once per
	// --pcie-probe-interval while the finding stands: the run's end, which
	// the interval counts from, is read on the clock the polls are.
	var runs []model.Report
	var at []time.Duration
	start := pd.clk
	for i := 0; i < 25*60; i++ {
		pd.step()
		for _, rep := range pd.reports() {
			if rep.Trigger == model.TriggerPCIeLink {
				runs = append(runs, rep)
				at = append(at, pd.clk.Sub(start))
			}
		}
	}
	if len(runs) != 3 {
		t.Fatalf("%d pcie_link runs in 25 minutes at %v, want one at the start and one per %v after it", len(runs), at, cfg.PCIeProbeInterval)
	}
	if at[0] > 30*time.Second {
		t.Fatalf("first pcie_link run after %v, want it right after the second passive sample", at[0])
	}
	for i := 1; i < len(at); i++ {
		if gap := at[i] - at[i-1]; gap < cfg.PCIeProbeInterval || gap > cfg.PCIeProbeInterval+15*time.Second {
			t.Fatalf("pcie_link runs at %v: gap %v, want one per %v", at, gap, cfg.PCIeProbeInterval)
		}
	}
	run := &runs[0]
	if run.Mode != model.ModeBusy {
		t.Fatalf("pcie_link run in mode %q, want busy", run.Mode)
	}
	for _, m := range run.Paths {
		if m.RNIC != "rnic1" {
			t.Fatalf("the run probed %s->%s; only rnic1's busy probes cross pcie.gpu3", m.RNIC, m.Endpoint)
		}
	}
	if len(run.Paths) != 4 {
		t.Fatalf("%d paths, want rnic1's busy probe set of 4", len(run.Paths))
	}
	// The run measured the bottleneck the config space named: high.
	c, ok := causeOf(*run, model.CauseGPUPCIeFailure)
	if !ok || c.Confidence != model.ConfidenceHigh || !slices.Equal(c.Endpoints, []string{"gpu3"}) {
		t.Fatalf("causes %+v, want gpu_pcie_failure [high] on gpu3", run.Causes)
	}

	ms := pd.metrics()
	if n, _ := ms.sum("hostping.engine.run.count", "trigger", string(model.TriggerPCIeLink), "mode", string(model.ModeBusy)); n != 3 {
		t.Fatalf("hostping.engine.run.count{pcie_link,busy} = %d, want 3", n)
	}
	// Only the links the run tested have a status series: the rest keep
	// whatever the last run that tested them left, here nothing.
	links := map[string]bool{}
	for _, dp := range ms["hostping.link.status_code"].Data.(metricdata.Gauge[int64]).DataPoints {
		v, _ := dp.Attributes.Value("link")
		links[v.AsString()] = true
	}
	if !links["pcie.gpu3"] || !links["pcie.rnic1"] {
		t.Fatalf("link status series %v lack the hops of the abnormal path rnic1->gpu3", links)
	}
	for _, id := range []string{"pcie.rnic0", "pcie.gpu0", "pcie.gpu7", "rp.3", "mem.0", "upi.0"} {
		if links[id] {
			t.Fatalf("link status written for %s, which the run did not test", id)
		}
	}
}

func causeOf(rep model.Report, code string) (model.RootCause, bool) {
	for _, c := range rep.Causes {
		if c.Code == code {
			return c, true
		}
	}
	return model.RootCause{}, false
}

// passiveWatch on its own: when a report is due, and which reports count.
func TestPassiveWatchPace(t *testing.T) {
	g := topology.Fig2()
	cfg := passiveConfig()
	var logs []string
	p := newPassiveWatch(cfg, g, func(f string, a ...any) { logs = append(logs, fmt.Sprintf(f, a...)) })
	t0 := time.Unix(1_700_000_000, 0)
	finding := func(link string, state model.PCIeLinkState) model.PCIeLinkFinding {
		return model.PCIeLinkFinding{Link: link, State: state, ErrorsPerMinute: new(100.0), BudgetPerMinute: 15.36, WindowSeconds: 60,
			RecentWindows: 3, OverBudgetWindows: 3, OverBudgetRuns: 1, OverBudgetLongestRun: 3, RecentErrorsPerMinute: 100, RecentBudgetPerMinute: 16}
	}
	sample := func(fs ...model.PCIeLinkFinding) {
		p.observe(&model.PCIePassive{Sampled: true, Findings: fs})
	}

	if _, ok := p.due(t0, false); ok {
		t.Fatal("a report is due before any reading")
	}
	sample(finding("pcie.gpu1", model.PCIeLinkSuspect))
	if _, ok := p.due(t0, false); ok {
		t.Fatal("a report is due for a suspect")
	}
	if got := p.need(); !slices.Equal(got, []string{"pcie.gpu1"}) {
		t.Fatalf("need %v, want the suspect's link: a hint may start a probe", got)
	}

	sample(finding("pcie.gpu1", model.PCIeLinkSustained))
	rep, ok := p.due(t0, true)
	if !ok || len(rep.Causes) != 1 || rep.Trigger != model.TriggerPassive || !rep.HostIdle || rep.Paths == nil || rep.Links == nil {
		t.Fatalf("report %+v (due %v), want the passive report at once", rep, ok)
	}
	p.emitted(t0, rep)
	// A poll between samples repeats the state and changes nothing.
	p.observe(&model.PCIePassive{Findings: []model.PCIeLinkFinding{finding("pcie.gpu1", model.PCIeLinkSustained)}})
	if _, ok := p.due(t0.Add(cfg.IdleInterval-time.Second), false); ok {
		t.Fatal("a second report inside the idle interval")
	}
	if _, ok := p.due(t0.Add(cfg.IdleInterval), false); !ok {
		t.Fatal("no report one idle interval after the last")
	}

	// An engine run that names the cause counts as its report; one that
	// names the link under another code, or another link, does not.
	t1 := t0.Add(4 * time.Minute)
	p.emitted(t1, model.Report{Trigger: model.TriggerIdle, Causes: []model.RootCause{
		{Code: model.CauseGPUPCIeFailure, Links: []string{"pcie.gpu1"}},
		{Code: model.CausePCIeLinkErrors, Links: []string{"pcie.gpu2"}},
	}})
	if _, ok := p.due(t0.Add(cfg.IdleInterval), false); !ok {
		t.Fatal("a run that named another cause put the passive report off")
	}
	p.emitted(t1, model.Report{Trigger: model.TriggerIdle, Causes: []model.RootCause{{Code: model.CausePCIeLinkErrors, Links: []string{"pcie.gpu1"}, Confidence: model.ConfidenceHigh}}})
	if _, ok := p.due(t1.Add(cfg.IdleInterval-time.Second), false); ok {
		t.Fatal("a passive report inside the idle interval of the run that named the cause")
	}

	// A second cause appears: reported at once, with the first.
	sample(finding("pcie.gpu1", model.PCIeLinkSustained), finding("pcie.rnic2", model.PCIeLinkSustained))
	rep, ok = p.due(t1.Add(time.Second), false)
	if !ok || len(rep.Causes) != 2 {
		t.Fatalf("report %+v (due %v), want both causes at once", rep, ok)
	}
	p.emitted(t1.Add(time.Second), rep)
	if got := p.need(); !slices.Equal(got, []string{"pcie.gpu1", "pcie.rnic2"}) {
		t.Fatalf("need %v", got)
	}

	// One goes away: nothing to report. Both go away: nothing either, and
	// nothing to log here, since the monitor logs the end of a link-error
	// finding. A cause that comes back is reported again, but not within one
	// idle interval of the last report that named it, so a link that hovers
	// at the threshold cannot report every few minutes.
	sample(finding("pcie.gpu1", model.PCIeLinkSustained))
	if _, ok := p.due(t1.Add(2*time.Second), false); ok {
		t.Fatal("a report because a cause went away")
	}
	sample()
	if _, ok := p.due(t1.Add(time.Hour), false); ok {
		t.Fatal("a report with no cause standing")
	}
	if len(logs) != 0 {
		t.Fatalf("logs %q for link-error findings that ended, which the monitor logs", logs)
	}
	sample(finding("pcie.gpu1", model.PCIeLinkSustained))
	if _, ok := p.due(t1.Add(cfg.IdleInterval-time.Second), false); ok {
		t.Fatal("a cause that came back is reported within one idle interval of its last report")
	}
	if _, ok := p.due(t1.Add(cfg.IdleInterval+time.Second), false); !ok {
		t.Fatal("a cause that came back is not reported")
	}

	// A cause an engine run named before the passive reading proved it (the
	// run read the same config space as it started) is not repeated by a
	// passive report right after.
	q := newPassiveWatch(cfg, g, nolog)
	q.emitted(t0, model.Report{Trigger: model.TriggerIdle, Causes: []model.RootCause{
		{Code: model.CauseGPUPCIeFailure, Links: []string{"pcie.gpu3"}, Confidence: model.ConfidenceHigh},
		{Code: model.CauseUnknown},
	}})
	narrow := model.PCIeConfig{Speed: "16.0 GT/s PCIe", Width: 4, MaxSpeed: "16.0 GT/s PCIe", MaxWidth: 16, PortMaxSpeed: "16.0 GT/s PCIe", PortMaxWidth: 16}
	q.observe(&model.PCIePassive{Sampled: true, Configs: map[string]model.PCIeConfig{"gpu3": narrow}})
	if rep, ok := q.due(t0.Add(10*time.Second), true); ok {
		t.Fatalf("passive report %+v ten seconds after an idle run named the same cause", rep.Causes)
	}
	if rep, ok := q.due(t0.Add(cfg.IdleInterval), true); !ok || len(rep.Causes) != 1 || rep.Causes[0].Code != model.CauseGPUPCIeFailure {
		t.Fatalf("report %+v (due %v) one idle interval later, want the down-train cause", rep, ok)
	}
}

// A cause that goes away is logged, one by one: a link that trained up again
// by the passive watch, also while another cause stands, and a link-error
// finding by the monitor that held it. A condition that is over is not
// reported again.
func TestPassiveWatchLogsADownTrainThatEnds(t *testing.T) {
	var logs []string
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), func(f string, a ...any) { logs = append(logs, fmt.Sprintf(f, a...)) })
	narrow := model.PCIeConfig{Speed: "16.0 GT/s PCIe", Width: 4, MaxSpeed: "16.0 GT/s PCIe", MaxWidth: 16, PortMaxSpeed: "16.0 GT/s PCIe", PortMaxWidth: 16}
	wide := narrow
	wide.Width = 16
	errs := []model.PCIeLinkFinding{{Link: "pcie.gpu1", State: model.PCIeLinkSustained, WindowSeconds: 60}}
	t0 := time.Unix(1_700_000_000, 0)
	p.observe(&model.PCIePassive{Sampled: true, Findings: errs, Configs: map[string]model.PCIeConfig{"gpu3": narrow, "rnic2": narrow}})
	rep, ok := p.due(t0, false)
	if !ok || len(rep.Causes) != 3 {
		t.Fatalf("report %+v (due %v), want the two down-trains and the link errors", rep.Causes, ok)
	}
	p.emitted(t0, rep)
	// gpu3 trains up again; the other two causes stand.
	p.observe(&model.PCIePassive{Sampled: true, Findings: errs, Configs: map[string]model.PCIeConfig{"gpu3": wide, "rnic2": narrow}})
	if want := []string{"hostping: pcie: pcie.gpu3: no longer reads as trained below its capability; the passive gpu_pcie_failure finding ends"}; !slices.Equal(logs, want) {
		t.Fatalf("logs %q, want %q", logs, want)
	}
	if rep, ok := p.due(t0.Add(time.Hour), false); !ok || len(rep.Causes) != 2 {
		t.Fatalf("report %+v (due %v) an hour later, want the two causes that stand and not the one that ended", rep.Causes, ok)
	}
	// The link errors end: the monitor's line, none here.
	p.observe(&model.PCIePassive{Sampled: true, Configs: map[string]model.PCIeConfig{"gpu3": wide, "rnic2": narrow}})
	if len(logs) != 1 {
		t.Fatalf("logs %q, want no line for a link-error finding the monitor logs", logs[1:])
	}
}

// An uncorrectable link error is an event: its finding ends after a few
// windows, which can be before the cause is due again. It is still named by
// two reports, the second after its finding ended, because one report raises
// no alert that wants a code twice.
func TestPassiveWatchOwesAnUncorrectableErrorTwoReports(t *testing.T) {
	var logs []string
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), func(f string, a ...any) { logs = append(logs, fmt.Sprintf(f, a...)) })
	every := passiveConfig().IdleInterval
	down := model.PCIeLinkFinding{Link: "pcie.rnic2", State: model.PCIeLinkUncorrectable, BudgetPerMinute: 15.36, WindowSeconds: 60,
		Ends: []model.PCIeLinkEnd{{BDF: "0000:38:00.0", Port: true, Uncorrectable: map[string]uint64{"SDES": 1}}}}
	sample := func(fs ...model.PCIeLinkFinding) { p.observe(&model.PCIePassive{Sampled: true, Findings: fs}) }
	t0 := time.Unix(1_700_000_000, 0)

	sample(down)
	rep, ok := p.due(t0, false)
	if !ok || len(rep.Causes) != 1 || strings.Contains(rep.Causes[0].Evidence, "repeated") {
		t.Fatalf("report %+v (due %v), want the error at once", rep.Causes, ok)
	}
	first := rep.Causes[0].Evidence
	p.emitted(t0, rep)

	// The finding ends three windows later, two minutes before the cause is
	// due again: it is kept, and that is logged.
	sample()
	if want := []string{"hostping: pcie: pcie.rnic2: the finding ended after 1 of the 2 reports that name every uncorrectable link error; the cause stays in the passive reports until the rest are written"}; !slices.Equal(logs, want) {
		t.Fatalf("logs %q, want %q", logs, want)
	}
	if got := p.need(); len(got) != 0 {
		t.Fatalf("need %v for a finding that ended: nothing is left to probe", got)
	}
	if _, ok := p.due(t0.Add(every-time.Second), false); ok {
		t.Fatal("the second report comes before the cause is due")
	}
	rep, ok = p.due(t0.Add(every), false)
	if !ok || len(rep.Causes) != 1 || rep.Causes[0].Code != model.CausePCIeLinkErrors || len(rep.PCIeLinks) != 0 {
		t.Fatalf("report %+v (due %v), want the error named once more, without a standing finding", rep, ok)
	}
	if want := first + owedEvidence; rep.Causes[0].Evidence != want {
		t.Fatalf("evidence %q, want %q", rep.Causes[0].Evidence, want)
	}
	p.emitted(t0.Add(every), rep)
	if _, ok := p.due(t0.Add(100*every), false); ok {
		t.Fatal("a third report of one uncorrectable error")
	}

	// Another window with exactly the same error is a fresh event.
	// Even a late idle report of the old window cannot acknowledge it.
	t1 := t0.Add(time.Hour)
	down.LastEvent = t1
	sample(down)
	rep, _ = p.due(t1, false)
	p.emitted(t1, rep)
	sample()
	next := t1.Add(4 * time.Minute)
	down.LastEvent = next
	sample(down)
	rep.Trigger = model.TriggerIdle
	p.emitted(next, rep)
	rep, ok = p.due(next, false)
	if !ok || len(rep.Causes) != 1 || strings.Contains(rep.Causes[0].Evidence, "repeated") {
		t.Fatalf("new event not reported immediately: %+v", rep)
	}
	p.emitted(next, rep)
	sample()
	rep, ok = p.due(next.Add(every), false)
	if !ok || !strings.HasSuffix(rep.Causes[0].Evidence, owedEvidence) {
		t.Fatalf("new event missing its second report: %+v", rep)
	}
	p.emitted(next.Add(every), rep)
	down.LastEvent = time.Time{}

	// An engine run that names it counts as one of the two.
	t2 := t1.Add(time.Hour)
	sample(down)
	p.emitted(t2, model.Report{Trigger: model.TriggerIdle, Causes: []model.RootCause{
		{Code: model.CausePCIeLinkErrors, Summary: "PCIe link reported an uncorrectable link error", Links: []string{"pcie.rnic2"}}}})
	sample()
	rep, ok = p.due(t2.Add(every), false)
	if !ok || !strings.HasSuffix(rep.Causes[0].Evidence, owedEvidence) {
		t.Fatalf("report %+v (due %v), want the error named once more after the run that named it", rep.Causes, ok)
	}
	p.emitted(t2.Add(every), rep)
	if _, ok := p.due(t2.Add(100*every), false); ok {
		t.Fatal("a report after the run and the passive report had named the error")
	}

	// A run that names the link's error rate does not name the error: the
	// two are causes of their own.
	t2b := t2.Add(30 * time.Minute)
	sample(down)
	p.emitted(t2b, model.Report{Trigger: model.TriggerIdle, Causes: []model.RootCause{
		{Code: model.CausePCIeLinkErrors, Summary: "PCIe link counts link errors beyond its bit-error budget", Links: []string{"pcie.rnic2"}}}})
	if rep, ok = p.due(t2b, false); !ok || len(rep.Causes) != 1 || !analyzer.UncorrectableLinkCause(rep.Causes[0]) {
		t.Fatalf("report %+v (due %v), want the uncorrectable error at once although a run just named the link's rate", rep.Causes, ok)
	}
	p.emitted(t2b, rep)
	sample()
	rep, _ = p.due(t2b.Add(every), false)
	p.emitted(t2b.Add(every), rep)

	// A rate that ended is a condition that is over: not repeated.
	t3 := t2.Add(time.Hour)
	sample(model.PCIeLinkFinding{Link: "pcie.rnic2", State: model.PCIeLinkSustained, WindowSeconds: 60})
	rep, _ = p.due(t3, false)
	p.emitted(t3, rep)
	sample()
	if _, ok := p.due(t3.Add(100*every), false); ok {
		t.Fatal("a sustained finding that ended is reported again")
	}
	if len(p.events) != 0 {
		t.Fatalf("events left behind: %v", p.events)
	}
}

// An error that was counted as an idle-mode run started is named by the run's
// report. When load returns and that report is discarded, no report has named
// it yet, and the run may have taken so long that the next window counted an
// error too. Both are still named by two reports, and so is one that a third
// window replaces after a single report.
func TestPassiveWatchOwesReplacedErrorsTwoReports(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	t0 := time.Unix(1_700_000_000, 0)
	named := map[int]int{}
	count := func(n int) {
		p.observe(&model.PCIePassive{Sampled: true, Findings: []model.PCIeLinkFinding{{
			Link: "pcie.rnic2", State: model.PCIeLinkUncorrectable, WindowSeconds: 60, LastEvent: t0.Add(time.Duration(n) * time.Minute),
			Ends: []model.PCIeLinkEnd{{BDF: "0000:38:00.0", Port: true, Uncorrectable: map[string]uint64{"SDES": uint64(n)}}}}}})
	}
	report := func(at time.Time) {
		t.Helper()
		rep, ok := p.due(at, false)
		if !ok || len(rep.Causes) != 1 {
			t.Fatalf("report %+v (due %v), want one cause", rep.Causes, ok)
		}
		p.includePrevious(rep)
		p.emitted(at, rep)
		for n := 1; n <= 3; n++ {
			if strings.Contains(rep.Causes[0].Evidence, fmt.Sprintf("SDES=%d", n)) {
				named[n]++
			}
		}
	}

	count(1) // and an idle-mode run starts, whose report is discarded
	count(2)
	report(t0.Add(2 * time.Minute))
	count(3)
	report(t0.Add(3 * time.Minute))
	p.observe(&model.PCIePassive{Sampled: true})
	report(t0.Add(3*time.Minute + passiveConfig().IdleInterval))
	if named[1] != 2 || named[2] != 2 || named[3] != 2 {
		t.Fatalf("reports per error %v, want two each", named)
	}
	if len(p.events) != 0 {
		t.Fatalf("events left behind: %v", p.events)
	}
}

// idleRunOver stands for an idle-mode run that was handed window n, and whose
// held report is confirmed after window n+1 was counted.
func idleRunOver(p *passiveWatch, t0 time.Time, n int) model.Report {
	p.observe(uncorrectableWindow(t0, n))
	rep := model.Report{Trigger: model.TriggerIdle, Causes: slices.Clone(p.causes), PCIeLinks: p.findings()}
	p.observe(uncorrectableWindow(t0, n+1))
	p.includePrevious(rep)
	p.emitted(t0.Add(time.Duration(n+1)*time.Minute), rep)
	return rep
}

// uncorrectableWindow is the reading after the n-th minute counted an error. The
// count tells the windows apart in the evidence.
func uncorrectableWindow(t0 time.Time, n int) *model.PCIePassive {
	return &model.PCIePassive{Sampled: true, Findings: []model.PCIeLinkFinding{{
		Link: "pcie.rnic2", State: model.PCIeLinkUncorrectable, WindowSeconds: 60, LastEvent: t0.Add(time.Duration(n) * time.Minute),
		Ends: []model.PCIeLinkEnd{{BDF: "0000:38:00.0", Port: true, Uncorrectable: map[string]uint64{"SDES": uint64(n)}}}}}}
}

// Idle runs that follow each other without a pause leave no room for a passive
// report, and every one of them is handed an error that a newer one has replaced
// by the time its report is written. The report still counts for the error it
// names, so nothing piles up.
func TestPassiveWatchCountsAHeldReportOfAReplacedError(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	t0 := time.Unix(1_700_000_000, 0)
	named := map[int64]int{}
	note := func(rep model.Report) {
		for _, n := range eventsIn(rep.Causes[0].Evidence) {
			named[n]++
		}
	}
	const runs = 50
	for n := 1; n <= runs; n++ {
		note(idleRunOver(p, t0, n))
		for _, ev := range p.events {
			if len(ev.previous) > 1 {
				t.Fatalf("after run %d: %d replaced errors kept, want one at the most", n, len(ev.previous))
			}
		}
	}
	// The runs pause, and the finding ends.
	at := t0.Add((runs + 1) * time.Minute)
	for range 2 {
		rep, ok := p.due(at, false)
		if !ok {
			t.Fatalf("no passive report at %v", at)
		}
		p.includePrevious(rep)
		p.emitted(at, rep)
		note(rep)
		p.observe(&model.PCIePassive{Sampled: true})
		at = at.Add(passiveConfig().IdleInterval)
	}
	for n := int64(1); n <= runs+1; n++ {
		if named[n] != 2 {
			t.Errorf("error %d named by %d reports, want two", n, named[n])
		}
	}
	if len(p.events) != 0 {
		t.Fatalf("events left behind: %v", p.events)
	}
}

// Two errors can be counted while a report is held. It names and counts for neither.
func TestPassiveWatchHeldReportLeavesNewerErrorsOwed(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	t0 := time.Unix(1_700_000_000, 0)
	p.observe(uncorrectableWindow(t0, 1))
	held := model.Report{Trigger: model.TriggerIdle, Causes: slices.Clone(p.causes), PCIeLinks: p.findings()}
	p.observe(uncorrectableWindow(t0, 2))
	p.observe(uncorrectableWindow(t0, 3))
	at := t0.Add(4 * time.Minute)
	for i, want := range [][]int64{{1}, {3, 1, 2}, {3, 2}} {
		rep := held
		if i > 0 {
			var ok bool
			if rep, ok = p.due(at, false); !ok {
				t.Fatalf("report %d is not due", i)
			}
		}
		p.includePrevious(rep)
		p.emitted(at, rep)
		if i > 0 {
			at = at.Add(passiveConfig().IdleInterval)
		}
		if got := eventsIn(rep.Causes[0].Evidence); !slices.Equal(got, want) {
			t.Fatalf("report %d names errors %v, want %v", i, got, want)
		}
		p.observe(&model.PCIePassive{Sampled: true})
	}
	if len(p.events) != 0 {
		t.Fatalf("events left behind: %v", p.events)
	}
}

// What is said of an error whose finding ended stays the end of the evidence when
// the report also names an earlier error.
func TestPassiveWatchEndsTheEvidenceOfAnEndedError(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	t0 := time.Unix(1_700_000_000, 0)
	p.observe(uncorrectableWindow(t0, 1))
	p.observe(uncorrectableWindow(t0, 2))
	p.observe(&model.PCIePassive{Sampled: true})
	rep, ok := p.due(t0.Add(3*time.Minute), false)
	if !ok {
		t.Fatal("no report")
	}
	p.includePrevious(rep)
	e := rep.Causes[0].Evidence
	if !strings.HasSuffix(e, owedEvidence) || !slices.Equal(eventsIn(e), []int64{2, 1}) || !strings.Contains(e, "; previous uncorrectable window (") {
		t.Fatalf("evidence %q, want errors 2 and 1, and then %q", e, owedEvidence)
	}
}

// The first report of an error can be deferred past the window that counted it.
// It still has the evidence of that window, not of the latest one.
func TestPassiveWatchKeepsTheEvidenceOfADeferredError(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	t0 := time.Unix(1_700_000_000, 0)
	p.observe(uncorrectableWindow(t0, 7))
	later := uncorrectableWindow(t0, 7)
	later.Findings[0].Ends[0].Uncorrectable = nil
	p.observe(later)
	rep, ok := p.due(t0.Add(8*time.Minute), false)
	if !ok || !slices.Equal(eventsIn(rep.Causes[0].Evidence), []int64{7}) {
		t.Fatalf("report %+v (due %v), want the count of the window with the error", rep.Causes, ok)
	}
}

// A passive report that cannot be written is not retried: it counts as one of the
// two that name an error, and the next one follows the usual pace.
func TestDaemonPassiveReportThatIsLostCounts(t *testing.T) {
	cfg := passiveConfig()
	pd := newPassiveDaemon(t, cfg, "")
	pd.mon.ResumeIdle(pd.clk.Add(1000 * time.Hour)) // no run
	pd.mon.PCIeNeed = nil
	pd.mon.ObservePCIe = func(*model.PCIePassive) { pd.passive.observe(uncorrectableWindow(pd.clk.Truncate(1000*time.Hour), 1)) }
	stdout := pd.rp.stdout
	pd.rp.stdout = failWriter{}
	pd.step()
	pd.step()
	pd.rp.stdout = stdout
	pd.step()
	if reps := pd.reports(); len(reps) != 0 {
		t.Fatalf("a lost report was retried at once: %+v", reps)
	}
	pd.stepFor(cfg.IdleInterval)
	if reps := pd.reports(); len(reps) != 1 || reps[0].Trigger != model.TriggerPassive {
		t.Fatalf("reports %+v, want one passive report after --idle-interval", reps)
	}
	for _, ev := range pd.passive.events {
		if ev.reports != 2 {
			t.Fatalf("%d reports counted, want the lost one and the written one", ev.reports)
		}
	}
}

// An uncorrectable error on a link whose error rate already stands is a new
// event, not more of the same cause: it is reported at once, although a
// report named the link's rate a minute ago, and a second time like every
// uncorrectable error, then next to the rate, which stands again. The second
// report reads as the window that counted the error did.
func TestPassiveWatchReportsAnUncorrectableErrorOnALinkWithAStandingCause(t *testing.T) {
	p := newPassiveWatch(passiveConfig(), topology.Fig2(), nolog)
	every := passiveConfig().IdleInterval
	rate := model.PCIeLinkFinding{Link: "pcie.rnic2", State: model.PCIeLinkSustained, ErrorsPerMinute: new(100.0), BudgetPerMinute: 15.36, WindowSeconds: 60,
		RecentWindows: 9, OverBudgetWindows: 9, OverBudgetRuns: 1, OverBudgetLongestRun: 9, RecentErrorsPerMinute: 100, RecentBudgetPerMinute: 16}
	down := rate
	down.State = model.PCIeLinkUncorrectable
	down.Ends = []model.PCIeLinkEnd{{BDF: "0000:38:00.0", Port: true, Uncorrectable: map[string]uint64{"SDES": 1}}}
	later := rate
	later.State = model.PCIeLinkUncorrectable // the windows after: the error still stands, the row is not in the last window
	sample := func(fs ...model.PCIeLinkFinding) { p.observe(&model.PCIePassive{Sampled: true, Findings: fs}) }
	t0 := time.Unix(1_700_000_000, 0)

	sample(rate)
	rep, ok := p.due(t0, false)
	if !ok || len(rep.Causes) != 1 || analyzer.UncorrectableLinkCause(rep.Causes[0]) {
		t.Fatalf("report %+v (due %v), want the rate", rep.Causes, ok)
	}
	p.emitted(t0, rep)

	// A minute later the port counts a Surprise Down.
	sample(down)
	rep, ok = p.due(t0.Add(time.Minute), false)
	if !ok || len(rep.Causes) != 1 || !analyzer.UncorrectableLinkCause(rep.Causes[0]) || !strings.Contains(rep.Causes[0].Evidence, "0000:38:00.0 (port): uncorrectable SDES=1") {
		t.Fatalf("report %+v (due %v) a minute after the rate was reported, want the uncorrectable error at once", rep.Causes, ok)
	}
	shown := rep.Causes[0].Evidence
	p.emitted(t0.Add(time.Minute), rep)
	sample(later)
	if _, ok := p.due(t0.Add(2*time.Minute), false); ok {
		t.Fatal("a third report within two minutes")
	}

	// Three windows later the link is sustained again. The rate is due one
	// idle interval after its report, and that report also names the error
	// a second time, as it was counted.
	sample(rate)
	if _, ok := p.due(t0.Add(every-time.Second), false); ok {
		t.Fatal("a report before the rate is due again")
	}
	rep, ok = p.due(t0.Add(every), false)
	if !ok || len(rep.Causes) != 2 {
		t.Fatalf("report %+v (due %v), want the rate and the error", rep.Causes, ok)
	}
	if analyzer.UncorrectableLinkCause(rep.Causes[0]) || !analyzer.UncorrectableLinkCause(rep.Causes[1]) || rep.Causes[1].Evidence != shown+owedEvidence {
		t.Fatalf("causes %+v, want the standing rate, then the error as counted with %q", rep.Causes, owedEvidence)
	}
	p.emitted(t0.Add(every), rep)

	// From then on the rate alone.
	rep, ok = p.due(t0.Add(2*every), false)
	if !ok || len(rep.Causes) != 1 || analyzer.UncorrectableLinkCause(rep.Causes[0]) {
		t.Fatalf("report %+v (due %v), want the rate alone", rep.Causes, ok)
	}
	if len(p.events) != 0 {
		t.Fatalf("events left behind: %v", p.events)
	}
}

// An --idle-interval shorter than a minute does not make a standing cause a
// report per poll: the pace has a floor.
func TestPassiveWatchPaceFloor(t *testing.T) {
	cfg := passiveConfig()
	cfg.IdleInterval = 0
	p := newPassiveWatch(cfg, topology.Fig2(), nolog)
	p.observe(&model.PCIePassive{Sampled: true, Findings: []model.PCIeLinkFinding{{Link: "pcie.gpu1", State: model.PCIeLinkSustained}}})
	t0 := time.Unix(1_700_000_000, 0)
	rep, ok := p.due(t0, false)
	if !ok {
		t.Fatal("no report for a new cause")
	}
	p.emitted(t0, rep)
	if _, ok := p.due(t0.Add(59*time.Second), false); ok {
		t.Fatal("a second report within a minute at --idle-interval 0")
	}
	if _, ok := p.due(t0.Add(time.Minute), false); !ok {
		t.Fatal("no report a minute later")
	}
}

// Without --pcie-interval, and in a one-shot run, there is no passive watch,
// and every method of a nil one is a no-op.
func TestPassiveWatchOff(t *testing.T) {
	g := topology.Fig2()
	cfg := config.Defaults()
	if p := newPassiveWatch(cfg, g, nolog); p != nil {
		t.Fatalf("passive watch %+v without --pcie-interval", p)
	}
	cfg.PCIeInterval = time.Second
	cfg.Once = true
	p := newPassiveWatch(cfg, g, nolog)
	if p != nil {
		t.Fatalf("passive watch %+v in a one-shot run", p)
	}
	p.observe(&model.PCIePassive{Sampled: true})
	p.emitted(time.Now(), model.Report{})
	if _, ok := p.due(time.Now(), true); ok || p.need() != nil || p.findings() != nil {
		t.Fatal("a nil passive watch reports something")
	}
}

func TestPCIeProbeUsesCurrentSample(t *testing.T) {
	for _, tc := range []struct {
		name       string
		gpu0, gpu3 int
		want       string
	}{
		{"recovered", 16, 16, ""},
		{"persistent", 16, 8, "rnic1"},
		{"one recovered", 8, 16, "rnic0"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := passiveConfig()
			cfg.PCIeInterval = time.Second
			pd := newPassiveDaemon(t, cfg, "gpu_pcie:gpu3", "rnic0", "rnic1")
			width := func(id string, n int) {
				c := pd.world.PCIe[id]
				c.Width = n
				pd.world.PCIe[id] = c
			}
			width("gpu3", 8)
			if tc.gpu0 == 8 {
				width("gpu0", 8)
			}
			pd.step()
			pd.step()
			pd.reports()
			// Make probing eligible on the poll that may clear a finding.
			pd.mon.Cfg.PCIeProbeInterval = 10 * time.Minute
			width("gpu0", tc.gpu0)
			width("gpu3", tc.gpu3)
			check := func(want string) {
				t.Helper()
				pd.step()
				var got []string
				for _, r := range pd.reports() {
					if r.Trigger == model.TriggerPCIeLink {
						for _, p := range r.Paths {
							got = append(got, p.RNIC)
						}
					}
				}
				if want == "" && len(got) != 0 || want != "" && !slices.Equal(got, []string{want, want, want, want}) {
					t.Fatalf("swept %v, want RNIC %q", got, want)
				}
			}
			check(tc.want)
			if tc.want == "" {
				// No cooldown or per-link interval was spent on recovery.
				width("gpu3", 8)
				check("")
				check("rnic1")
			}
		})
	}
}
