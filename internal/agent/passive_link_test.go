package agent

import (
	"bytes"
	"context"
	"fmt"
	"math"
	"math/rand"
	"slices"
	"strings"
	"testing"
	"time"

	sdkmetric "go.opentelemetry.io/otel/sdk/metric"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/pci"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/telemetry"
	"github.com/yuuki/hostping/internal/topology"
)

// The functions of the scripted link pcie.rnic0: a root port and the RNIC
// below it.
const (
	linkPort = "0000:16:00.0"
	linkDev  = "0000:17:00.0"
)

// linkDaemon is the daemon loop over the Fig.2 host with a scripted passive
// reading of one Gen4 x16 link, pcie.rnic0, whose RNIC can leave the bus.
// The host is loaded on every RNIC, or idle. The test steps the clock the
// whole loop reads.
type linkDaemon struct {
	*passiveDaemon
	// port is the cumulative AER counts of the root port. The RNIC's own
	// stay at zero while it is on the bus.
	port pci.LinkErrors
	// gone takes rnic0 off the bus: its RDMA counters, its link attributes
	// and its AER statistics cannot be read.
	gone bool
}

func zeroLinkErrors() pci.LinkErrors {
	return pci.LinkErrors{
		Correctable:   map[string]uint64{pci.AERRxErr: 0, pci.AERBadTLP: 0, pci.AERBadDLLP: 0, pci.AERRollover: 0, pci.AERTimeout: 0},
		Uncorrectable: map[string]uint64{pci.AERDLP: 0, pci.AERSDES: 0},
	}
}

func cloneLinkErrors(e pci.LinkErrors) pci.LinkErrors {
	out := zeroLinkErrors()
	for k, v := range e.Correctable {
		out.Correctable[k] = v
	}
	for k, v := range e.Uncorrectable {
		out.Uncorrectable[k] = v
	}
	return out
}

// goneRNIC is the static sampler with an RNIC that can leave the bus: its
// counters then fail to read, as the live sampler's do for a device whose
// RDMA device and netdev are gone.
type goneRNIC struct {
	monitor.StaticSampler
	gone *bool
}

func (s goneRNIC) RNIC(ctx context.Context, n model.RNIC) (model.RNICCounters, error) {
	if *s.gone && n.ID == "rnic0" {
		return model.RNICCounters{}, fmt.Errorf("no RNIC counters readable for %s", n.Device)
	}
	return s.StaticSampler.RNIC(ctx, n)
}

func newLinkDaemon(t *testing.T, cfg config.Config, loaded bool) *linkDaemon {
	t.Helper()
	g := topology.Fig2()
	w := sim.New(g)
	ld := &linkDaemon{port: zeroLinkErrors()}
	pd := &passiveDaemon{t: t, clk: time.Unix(1_700_000_000, 0), counters: map[string]model.RNICCounters{}, world: w}
	ld.passiveDaemon = pd
	now := func() time.Time { return pd.clk }
	logf := func(f string, a ...any) { pd.logs = append(pd.logs, fmt.Sprintf(f, a...)) }
	gpus := idleGPUs(g, nil)
	if loaded {
		pd.busy = []string{"rnic0", "rnic1", "rnic2", "rnic3"}
		for i := range gpus {
			gpus[i].Idle, gpus[i].Util = false, 90
		}
	}
	link := model.PCIeConfig{BDF: linkDev, Speed: simSlotSpeed, Width: simSlotWidth, MaxSpeed: simSlotSpeed, MaxWidth: simSlotWidth, PortMaxSpeed: simSlotSpeed, PortMaxWidth: simSlotWidth}
	static := monitor.StaticSampler{Counters: pd.counters, GPU: gpus, PCIe: func(context.Context) []monitor.PCIeLinkSample {
		s := monitor.PCIeLinkSample{Link: "pcie.rnic0", Device: "rnic0", Config: link, ConfigOK: !ld.gone}
		s.Ends = []monitor.PCIeEndSample{{BDF: linkPort, Port: true, Errors: cloneLinkErrors(ld.port)}}
		if ld.gone {
			s.Ends = append(s.Ends, monitor.PCIeEndSample{BDF: linkDev, Err: fmt.Errorf("%w: %s: gone", pci.ErrAERAbsent, linkDev)})
		} else {
			s.Ends = append(s.Ends, monitor.PCIeEndSample{BDF: linkDev, Errors: zeroLinkErrors()})
		}
		return []monitor.PCIeLinkSample{s}
	}}
	s := goneRNIC{StaticSampler: static, gone: &ld.gone}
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
	pd.out = bytes.Buffer{}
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
	return ld
}

// run steps the loop through d, one second a tick, and returns the reports
// written meanwhile with the second each was written in.
func (ld *linkDaemon) run(d time.Duration) []timedReport {
	ld.t.Helper()
	var out []timedReport
	for i := 0; i < int(d/time.Second); i++ {
		ld.step()
		for _, rep := range ld.reports() {
			out = append(out, timedReport{Report: rep, at: ld.clk})
		}
	}
	return out
}

type timedReport struct {
	model.Report
	at time.Time
}

// minutes steps the loop through n minutes, one tick a minute, the port
// counting errors(i) Bad TLPs in minute i, and returns the reports written
// meanwhile. It is for tests that take hours of a daemon whose passive
// reading and poll come once a minute.
func (ld *linkDaemon) minutes(n int, errors func(i int) uint64) []timedReport {
	ld.t.Helper()
	var out []timedReport
	for i := 0; i < n; i++ {
		ld.port.Correctable[pci.AERBadTLP] += errors(i)
		ld.stepFor(time.Minute)
		for _, rep := range ld.reports() {
			out = append(out, timedReport{Report: rep, at: ld.clk})
		}
	}
	return out
}

// poissonDraw draws a Poisson count of mean lambda (Knuth's method): what a
// link that errs at random at a steady rate counts in a minute.
func poissonDraw(rng *rand.Rand, lambda float64) uint64 {
	limit := math.Exp(-lambda)
	k, p := uint64(0), 1.0
	for {
		p *= rng.Float64()
		if p <= limit {
			return k
		}
		k++
	}
}

// logged returns the log lines that contain sub.
func (pd *passiveDaemon) logged(sub string) []string {
	var out []string
	for _, l := range pd.logs {
		if strings.Contains(l, sub) {
			out = append(out, l)
		}
	}
	return out
}

// An RNIC's link goes down by surprise: its root port counts a Surprise Down
// and the RNIC leaves the bus, so every monitor poll fails on its counters
// from then on. That is when the passive reading matters most, and it does
// not stand on the RNIC: the verdict is reported while the polls fail, and a
// second time like every uncorrectable link error.
func TestDaemonReportsASurpriseDownWhileThePollsFail(t *testing.T) {
	ld := newLinkDaemon(t, passiveConfig(), true)
	if got := ld.run(2 * time.Minute); len(got) != 0 {
		t.Fatalf("reports %+v on a quiet link", got)
	}
	ld.port.Uncorrectable[pci.AERSDES]++
	ld.gone = true
	got := ld.run(90 * time.Second)
	if len(ld.logged("monitor: no RNIC counters readable")) < 80 {
		t.Fatalf("the polls did not fail: %q", ld.logs)
	}
	if len(got) != 1 || got[0].Trigger != model.TriggerPassive {
		t.Fatalf("reports %+v within 90 s of the Surprise Down, want the passive report", got)
	}
	c, ok := causeOf(got[0].Report, model.CausePCIeLinkErrors)
	if !ok || !slices.Equal(c.Links, []string{"pcie.rnic0"}) || !strings.Contains(c.Evidence, linkPort+" (port): uncorrectable SDES=1") {
		t.Fatalf("causes %+v, want pcie_link_errors on pcie.rnic0 with the port's Surprise Down", got[0].Causes)
	}
	if got[0].HostIdle {
		t.Fatal("the report of a poll that failed calls the host idle")
	}
	ms := ld.metrics()
	if n, _ := ms.sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors, "confidence", "medium"); n != 1 {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors} = %d, want 1", n)
	}
	if n, _ := ms.sum("hostping.pcie.link.errors", "link", "pcie.rnic0", "severity", telemetry.PCIeUncorrectable); n != 1 {
		t.Fatalf("hostping.pcie.link.errors{pcie.rnic0,uncorrectable} = %d, want the 1 the port counted", n)
	}

	// The RNIC stays away. The finding ends three windows later, and the
	// error is still named a second time.
	later := ld.run(20 * time.Minute)
	if len(later) != 1 || later[0].at.Sub(got[0].at) != passiveConfig().IdleInterval {
		t.Fatalf("reports %+v in the next 20 minutes of failing polls, want the second one --idle-interval after the first", later)
	}
	if c, ok := causeOf(later[0].Report, model.CausePCIeLinkErrors); !ok || !strings.HasSuffix(c.Evidence, owedEvidence) || len(later[0].PCIeLinks) != 0 {
		t.Fatalf("second report %+v, want the error named once more after its finding ended", later[0].Report)
	}
	if n, _ := ld.metrics().sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors); n != 2 {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors} = %d, want 2", n)
	}
	if lines := ld.logged("the uncorrectable finding ends"); len(lines) != 1 || !strings.Contains(lines[0], "no uncorrectable link error in the last 3 windows") {
		t.Fatalf("end of the finding logged as %q", lines)
	}
}

// A link that errs only now and then, as one that errs under traffic does:
// its port counts 1200 Bad TLPs, 75 times the budget, in one minute of every
// three and nothing in between, so it is never over the budget three windows
// in a row. The third burst makes the verdict, and it is reported like any
// standing cause from then on, without coming and going with the bursts.
func TestDaemonReportsALinkThatErrsInBursts(t *testing.T) {
	ld := newLinkDaemon(t, passiveConfig(), true)
	ld.run(time.Minute)
	start := ld.clk
	var got []timedReport
	for minute := 0; minute < 60; minute++ {
		for s := 0; s < 60; s++ {
			if minute%3 == 0 && s%5 == 0 {
				ld.port.Correctable[pci.AERBadTLP] += 100
			}
			got = append(got, ld.run(time.Second)...)
		}
	}
	if len(got) == 0 {
		t.Fatalf("no report in an hour of bursts; log %q", ld.logged("pcie:"))
	}
	// Each burst can fall across two windows, so the third is over by the
	// ninth minute at the latest.
	if first := got[0].at.Sub(start); first < 6*time.Minute || first > 9*time.Minute {
		t.Fatalf("first report after %v, want it with the third burst", first)
	}
	for i, rep := range got {
		c, ok := causeOf(rep.Report, model.CausePCIeLinkErrors)
		if rep.Trigger != model.TriggerPassive || !ok || len(rep.Causes) != 1 || c.Confidence != model.ConfidenceMedium {
			t.Fatalf("report %d: %+v, want a passive report of pcie_link_errors [medium]", i, rep.Report)
		}
		if len(rep.PCIeLinks) != 1 || rep.PCIeLinks[0].State != model.PCIeLinkSustained || rep.PCIeLinks[0].OverBudgetLongestRun > 2 {
			t.Fatalf("report %d: findings %+v, want pcie.rnic0 sustained on windows that were never three in a row", i, rep.PCIeLinks)
		}
		if i > 0 {
			if gap := rep.at.Sub(got[i-1].at); gap != passiveConfig().IdleInterval {
				t.Fatalf("report %d comes %v after the one before, want one per --idle-interval", i, gap)
			}
		}
	}
	if len(got) < 10 {
		t.Fatalf("%d reports in an hour, want one per --idle-interval from the verdict on", len(got))
	}
	if !strings.Contains(got[0].Causes[0].Evidence, "separate times, at most ") {
		t.Fatalf("evidence %q does not say what the verdict stands on", got[0].Causes[0].Evidence)
	}
	if n, _ := ld.metrics().sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors); n != int64(len(got)) {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors} = %d for %d reports", n, len(got))
	}
	if lines := ld.logged("pcie: pcie.rnic0"); len(lines) != 2 || !strings.Contains(lines[0], "suspect") || !strings.Contains(lines[1], "sustained") {
		t.Fatalf("log of the link %q, want the hint and the verdict, once each", lines)
	}
}

// One uncorrectable link error on a loaded host is named by two reports,
// --idle-interval apart, which is what the packaged alerting rules need to
// open a ticket (contrib/prometheus/hostping-rules.test.yml holds the same
// two increments). The finding itself stands three windows, less than the
// default --idle-interval, and how long a window is must not decide whether
// the second report comes.
func TestDaemonNamesOneUncorrectableErrorInTwoReports(t *testing.T) {
	for _, tc := range []struct {
		name         string
		pcieInterval time.Duration
	}{
		{"default flags and a 10 s passive reading", 10 * time.Second},
		{"windows of three minutes", 3 * time.Minute},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := config.Defaults()
			cfg.PCIeInterval = tc.pcieInterval
			ld := newLinkDaemon(t, cfg, true)
			ld.run(2 * tc.pcieInterval)
			ld.port.Uncorrectable[pci.AERSDES]++
			got := ld.run(40 * time.Minute)
			if len(got) != 2 {
				t.Fatalf("%d reports in 40 minutes, want 2; log %q", len(got), ld.logged("pcie:"))
			}
			for i, rep := range got {
				c, ok := causeOf(rep.Report, model.CausePCIeLinkErrors)
				if rep.Trigger != model.TriggerPassive || !ok || len(rep.Causes) != 1 || c.Confidence != model.ConfidenceMedium || c.Summary != "PCIe link reported an uncorrectable link error" {
					t.Fatalf("report %d: %+v", i, rep.Report)
				}
			}
			if gap := got[1].at.Sub(got[0].at); gap != cfg.IdleInterval {
				t.Fatalf("second report %v after the first, want --idle-interval (%v)", gap, cfg.IdleInterval)
			}
			if n, _ := ld.metrics().sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors, "confidence", "medium"); n != 2 {
				t.Fatalf("hostping.diagnosis.count{pcie_link_errors,medium} = %d, want 2", n)
			}
		})
	}
}

// The passive report is put off while an idle-mode report is held: the run
// behind that report was handed the same findings, so the report names the
// same cause once the next clean poll confirms it, and a passive report a
// poll ahead of it would say the cause twice.
func TestDaemonHoldsThePassiveReportBehindAnIdleReport(t *testing.T) {
	cfg := passiveConfig()
	cfg.PCIeInterval = time.Second
	// The second idle run starts on the poll that closes the first window,
	// the one the Surprise Down is counted in.
	cfg.IdleInterval = 59 * time.Second
	ld := newLinkDaemon(t, cfg, false)
	first := ld.run(30 * time.Second)
	if len(first) != 1 || first[0].Trigger != model.TriggerIdle || len(first[0].Causes) != 0 {
		t.Fatalf("reports %+v in the first 30 s of a healthy idle host, want its clean idle report", first)
	}
	ld.port.Uncorrectable[pci.AERSDES]++
	got := ld.run(45 * time.Second)
	if len(got) != 1 {
		t.Fatalf("%d reports around the second idle run, want the idle report alone: %+v", len(got), got)
	}
	c, ok := causeOf(got[0].Report, model.CausePCIeLinkErrors)
	if got[0].Trigger != model.TriggerIdle || !ok || !strings.HasSuffix(c.Evidence, "the same run names no other cause at the link (counters only)") {
		t.Fatalf("report %+v, want the idle report with the uncorrectable link error it was handed", got[0].Report)
	}
}

// A link whose errors arrive at random at 14 a minute, 91 % of the 15.36 a
// Gen4 x16 link is allowed, is over its budget in every fourth minute by
// chance alone. For a day on a loaded host it gets no report, no finding and
// no log line; its errors are counted all the same. The same link at 25 a
// minute is reported within minutes and then once per --idle-interval.
func TestDaemonReportsNothingForALinkWithinItsBudget(t *testing.T) {
	cfg := passiveConfig()
	cfg.PCIeInterval = time.Minute
	ld := newLinkDaemon(t, cfg, true)
	ld.minutes(1, func(int) uint64 { return 0 })
	rng := rand.New(rand.NewSource(14))
	var total, over uint64
	got := ld.minutes(24*60, func(int) uint64 {
		n := poissonDraw(rng, 14)
		total += n
		if n > 16 {
			over++
		}
		return n
	})
	if rate := float64(total) / (24 * 60); rate < 13.8 || rate > 14.2 || over < 300 {
		t.Fatalf("the day held %.2f errors a minute and %d minutes over the budget; want about 14 and a few hundred", rate, over)
	}
	if len(got) != 0 {
		t.Fatalf("%d reports in a day for a link at 14 errors a minute, within its budget of 15.36; the first: %+v", len(got), got[0].Report)
	}
	if lines := ld.logged("pcie:"); len(lines) != 0 {
		t.Fatalf("logged %q for a link within its budget", lines)
	}
	ms := ld.metrics()
	if n, _ := ms.sum("hostping.pcie.link.errors", "link", "pcie.rnic0", "severity", telemetry.PCIeCorrectable); n != int64(total) {
		t.Fatalf("hostping.pcie.link.errors{pcie.rnic0} = %d, want the %d errors of the day", n, total)
	}
	if n, ok := ms.sum("hostping.diagnosis.count", "code", model.CausePCIeLinkErrors); ok {
		t.Fatalf("hostping.diagnosis.count{pcie_link_errors} = %d for a link within its budget", n)
	}

	// The rate rises to 25 a minute, 1.6 times the budget.
	got = ld.minutes(2*60, func(int) uint64 { return poissonDraw(rng, 25) })
	if len(got) < 20 {
		t.Fatalf("%d reports in two hours at 25 errors a minute, want one per --idle-interval", len(got))
	}
	for i, rep := range got {
		c, ok := causeOf(rep.Report, model.CausePCIeLinkErrors)
		if rep.Trigger != model.TriggerPassive || !ok || len(rep.PCIeLinks) != 1 || rep.PCIeLinks[0].State != model.PCIeLinkSustained {
			t.Fatalf("report %d: %+v, want a passive report of a sustained finding", i, rep.Report)
		}
		// The evidence never contradicts the verdict: the rate across the
		// windows is above what the budget allows them.
		if f := rep.PCIeLinks[0]; f.RecentErrorsPerMinute <= f.RecentBudgetPerMinute || !strings.Contains(c.Evidence, "against the 16/min the budget allows them") {
			t.Fatalf("report %d: finding %+v with evidence %q", i, f, c.Evidence)
		}
	}
}

// An uncorrectable error on a link whose error rate is already a standing
// cause is a new event. It is reported at once, although the rate was
// reported a moment ago, and it is named a second time like every
// uncorrectable link error: next to the rate, once that stands again.
func TestDaemonReportsAnUncorrectableErrorOnALinkWithAStandingCause(t *testing.T) {
	cfg := passiveConfig()
	cfg.PCIeInterval = time.Minute
	ld := newLinkDaemon(t, cfg, true)
	ld.minutes(1, func(int) uint64 { return 0 })
	heavy := func(int) uint64 { return 100 }
	// The rate is reported from the third minute on, once per five minutes.
	before := ld.minutes(9, heavy)
	if len(before) != 2 || analyzer.UncorrectableLinkCause(before[1].Causes[0]) {
		t.Fatalf("reports %+v in the first nine minutes, want the rate twice", before)
	}
	last := before[1].at

	// In the second minute after that report the port counts a Surprise
	// Down.
	ld.port.Uncorrectable[pci.AERSDES]++
	got := ld.minutes(16, heavy)
	var sdes []timedReport
	for _, rep := range got {
		for _, c := range rep.Causes {
			if strings.Contains(c.Evidence, "uncorrectable SDES=1") {
				sdes = append(sdes, rep)
			}
		}
	}
	if len(sdes) != 2 {
		t.Fatalf("%d reports name the Surprise Down, want 2; all: %+v", len(sdes), got)
	}
	first, second := sdes[0], sdes[1]
	if first.at.Sub(last) != 2*time.Minute || len(first.Causes) != 1 || !analyzer.UncorrectableLinkCause(first.Causes[0]) ||
		len(first.PCIeLinks) != 1 || first.PCIeLinks[0].State != model.PCIeLinkUncorrectable {
		t.Fatalf("first report of the Surprise Down %v after the last report of the rate: %+v; want it with the window that counted it, alone", first.at.Sub(last), first.Report)
	}
	// The rate was due five minutes after its last report. By then the
	// link is sustained again, and the error is named next to it.
	if second.at.Sub(last) != cfg.IdleInterval || len(second.Causes) != 2 || analyzer.UncorrectableLinkCause(second.Causes[0]) ||
		!analyzer.UncorrectableLinkCause(second.Causes[1]) || !strings.HasSuffix(second.Causes[1].Evidence, owedEvidence) ||
		len(second.PCIeLinks) != 1 || second.PCIeLinks[0].State != model.PCIeLinkSustained {
		t.Fatalf("second report of the Surprise Down %v after the last report of the rate: %+v; want it with the rate, which stands again", second.at.Sub(last), second.Report)
	}
	// Every report after that names the rate alone.
	for _, rep := range got {
		if rep.at.After(second.at) && (len(rep.Causes) != 1 || analyzer.UncorrectableLinkCause(rep.Causes[0])) {
			t.Fatalf("report after the second naming: %+v, want the rate alone", rep.Report)
		}
	}
	if n, _ := ld.metrics().sum("hostping.pcie.link.errors", "link", "pcie.rnic0", "severity", telemetry.PCIeUncorrectable); n != 1 {
		t.Fatalf("hostping.pcie.link.errors{pcie.rnic0,uncorrectable} = %d, want 1", n)
	}
}

// A poll that fails cannot settle a held idle-mode report, so it holds the
// passive report back too, for a minute at most. When the polls recover
// within that minute the idle report names the cause, once. When they keep
// failing, the passive report is written after the minute.
func TestDaemonHoldsThePassiveReportWhileThePollsFailBriefly(t *testing.T) {
	for _, tc := range []struct {
		name    string
		failing time.Duration
		// passive is whether a passive report is written while the polls
		// fail.
		passive bool
	}{
		{"the polls fail for 40 s", 40 * time.Second, false},
		{"the polls fail for 90 s", 90 * time.Second, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := passiveConfig()
			cfg.PCIeInterval = time.Second
			// The second idle run starts on the poll that closes the first
			// window, the one the Surprise Down is counted in.
			cfg.IdleInterval = 59 * time.Second
			ld := newLinkDaemon(t, cfg, false)
			ld.run(30 * time.Second)
			ld.port.Uncorrectable[pci.AERSDES]++
			if got := ld.run(31 * time.Second); len(got) != 0 {
				t.Fatalf("reports %+v before the second idle run is settled", got)
			}
			held := ld.clk
			if !ld.pending.held {
				t.Fatal("the second idle run's report is not held")
			}

			// rnic0 leaves the bus: every poll fails.
			ld.gone = true
			got := ld.run(tc.failing)
			if !tc.passive {
				if len(got) != 0 {
					t.Fatalf("reports %+v while the polls failed for %v with an idle report held", got, tc.failing)
				}
			} else {
				if len(got) != 1 || got[0].Trigger != model.TriggerPassive || got[0].at.Sub(held) != passiveHoldLimit {
					t.Fatalf("reports %+v while the polls failed for %v, want the passive report %v after the idle report was held", got, tc.failing, passiveHoldLimit)
				}
				if _, ok := causeOf(got[0].Report, model.CausePCIeLinkErrors); !ok {
					t.Fatalf("passive report %+v does not name the Surprise Down", got[0].Report)
				}
			}

			// It comes back: the held report is settled and names the cause
			// its run was handed.
			ld.gone = false
			got = ld.run(10 * time.Second)
			idle := 0
			for _, rep := range got {
				if _, ok := causeOf(rep.Report, model.CausePCIeLinkErrors); !ok {
					continue
				}
				if rep.Trigger != model.TriggerIdle {
					t.Fatalf("a %s report names the cause after the polls recovered: %+v", rep.Trigger, rep.Report)
				}
				idle++
			}
			// After 90 s the next idle run is due as well, and names the
			// cause like the held one.
			if idle < 1 || (!tc.passive && idle != 1) {
				t.Fatalf("%d idle reports name the cause after the polls recovered, want the held one: %+v", idle, got)
			}
		})
	}
}

func TestDaemonPassiveDespiteIdleGate(t *testing.T) {
	cfg := passiveConfig()
	cfg.IdleInterval = time.Second
	ld := newLinkDaemon(t, cfg, false)
	ld.gate = &schedGate{run: func(context.Context, string, time.Duration) idleGateOutcome {
		return idleGateOutcome{reason: telemetry.GateDenied}
	}, logf: ld.logf}
	ld.step()
	ld.port.Uncorrectable[pci.AERSDES]++
	got := ld.run(10 * time.Minute)
	if len(got) < 2 || got[0].Trigger != model.TriggerPassive || got[1].at.Sub(got[0].at) != passiveMinPace {
		t.Fatalf("expected passive reports despite gate denial, got %+v", got)
	}
}

func TestDaemonReportsSuccessiveUncorrectableWindows(t *testing.T) {
	ld := newLinkDaemon(t, passiveConfig(), true)
	ld.step()
	ld.port.Uncorrectable[pci.AERSDES]++
	first := ld.run(3 * time.Minute)
	if len(first) != 1 || !strings.Contains(first[0].Causes[0].Evidence, "SDES=1") {
		t.Fatalf("first event: %+v", first)
	}
	ld.port.Uncorrectable[pci.AERDLP]++
	got := ld.run(12 * time.Minute)
	if len(got) != 2 || got[0].at.Sub(first[0].at) != 3*time.Minute || got[1].at.Sub(got[0].at) != passiveConfig().IdleInterval {
		t.Fatalf("want DLP at window close and once more, got %+v", got)
	}
	if !strings.Contains(got[0].Causes[0].Evidence, "SDES=1") || strings.Contains(got[1].Causes[0].Evidence, "SDES=1") {
		t.Fatalf("expected one reminder of the earlier SDES: %+v", got)
	}
	for _, r := range got {
		if !strings.Contains(r.Causes[0].Evidence, "DLP=1") {
			t.Fatalf("missing DLP: %+v", r)
		}
	}
}
