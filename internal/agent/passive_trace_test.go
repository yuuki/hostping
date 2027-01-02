package agent

import (
	"context"
	"maps"
	"math/rand/v2"
	"regexp"
	"slices"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/tracetest"
)

// The reports of uncorrectable PCIe link errors against the formal model
// specs/Hostping/PassiveEvents: random polls, engine runs and errors drive the
// daemon's tick, and each step is written down with the reports it wrote and the
// bookkeeping it left. The model replays them. See specs/README.md.
//
// The daemon runs on the simulated host and the test's clock. Two things are
// replaced: the findings of the passive reading, and the mutual alarm, which
// starts the engine runs.

var passiveSuite = tracetest.Suite{
	Model:      "passive_events",
	Params:     map[string]int{"every": passiveEvery, "holdLimit": passiveHoldTicks},
	Situations: passiveSituations,
	Record: func(t *testing.T, rng *rand.Rand, steps int, seen map[string]int) []any {
		t.Helper()
		d := newPassiveDriver(t, seen)
		var lines []any
		for range steps {
			lines = append(lines, d.take(rng))
		}
		return lines
	},
}

// TestPassiveEventsTraces compares the daemon with the committed executions.
func TestPassiveEventsTraces(t *testing.T) { passiveSuite.TestCommitted(t, "../../specs/traces") }

// TestPassiveEventsFreshTraces records new executions (make test-traces).
func TestPassiveEventsFreshTraces(t *testing.T) { passiveSuite.TestFresh(t) }

// passiveStep is one tick: what the test chose, whether an engine run started,
// and what the daemon wrote and keeps. The times are in ticks.
type passiveStep struct {
	Sample string `json:"sample"`
	Rate   bool   `json:"rate"`
	Poll   string `json:"poll"`
	Alarm  bool   `json:"alarm"`

	Started    bool            `json:"started"`
	Written    []passiveReport `json:"written"`
	Track      passiveTrack    `json:"track"`
	Held       passiveHeld     `json:"held"`
	SinceEvent int64           `json:"sinceEvent"`
	SinceRate  int64           `json:"sinceRate"`
}

type passiveReport struct {
	Kind   string  `json:"kind"`
	Events []int64 `json:"events"`
	Rate   bool    `json:"rate"`
}

type passiveOwed struct {
	Win     int64 `json:"win"`
	Reports int   `json:"reports"`
}

type passiveTrack struct {
	Win      int64         `json:"win"`
	Reports  int           `json:"reports"`
	Ended    bool          `json:"ended"`
	Previous []passiveOwed `json:"previous"`
}

type passiveHeld struct {
	Held bool  `json:"held"`
	Win  int64 `json:"win"`
	Rate bool  `json:"rate"`
	Age  int64 `json:"age"`
}

// The parameters of the executions, in ticks.
const (
	passiveTick      = 30 * time.Second
	passiveEvery     = 4
	passiveHoldTicks = 2 // the documented minute, not the daemon's constant
	passiveReports   = 2 // likewise, and REPORTS in the model
)

// The link whose uncorrectable errors the model follows, and the one whose
// error rate stands now and then.
const (
	passiveEventLink = "pcie.rnic2"
	passiveRateLink  = "pcie.gpu3"
)

var passiveSituations = []string{
	"passive report names a standing event", "passive report names an ended event",
	"passive report names a replaced event", "passive report names two replaced events",
	"passive report names the rate alone",
	"engine report names the event", "engine report names a replaced event",
	"confirmed report names an event that a newer one replaced",
	"held report discarded with an event in it",
	"two reports on one poll",
	"passive report while polls fail", "passive report past the hold limit",
	"failed poll holds the passive report back", "clean poll without a report", "alarm without a run",
}

type passiveDriver struct {
	*passiveDaemon
	failPoll bool
	alarm    bool
	probes   atomic.Int64
	event    int64 // the last event that was counted
	finding  int64 // the event whose finding stands
	rate     bool
	written  []model.Report
	seen     map[string]int
}

func newPassiveDriver(t *testing.T, seen map[string]int) *passiveDriver {
	cfg := passiveConfig()
	cfg.IdleInterval = passiveEvery * passiveTick
	// The alarm starts a run on any poll that can.
	cfg.BusyCooldown, cfg.MutualWindow, cfg.BusyInterval = 0, 0, 0
	d := &passiveDriver{passiveDaemon: newPassiveDaemon(t, cfg, ""), seen: seen}
	d.mon.Sampler = passiveSampler{StaticSampler: d.mon.Sampler.(monitor.StaticSampler), d: d}
	d.mon.MutualAlarm = func() bool { return d.alarm }
	d.eng.Prober = countingProber{Prober: d.eng.Prober, n: &d.probes}
	d.mon.PCIeNeed = nil
	d.mon.ResumeIdle(d.clk.Add(1000 * time.Hour)) // no run but the alarm's
	d.mon.ObservePCIe = func(*model.PCIePassive) { d.passive.observe(d.reading()) }
	return d
}

// countingProber counts the probes, which tell whether a run started.
type countingProber struct {
	engine.Prober
	n *atomic.Int64
}

func (p countingProber) Loopback(ctx context.Context, n model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	p.n.Add(1)
	return p.Prober.Loopback(ctx, n, ep, small, large)
}

// passiveSampler lets the test fail a poll and load the GPUs.
type passiveSampler struct {
	monitor.StaticSampler
	d *passiveDriver
}

func (s passiveSampler) RNIC(ctx context.Context, n model.RNIC) (model.RNICCounters, error) {
	return flakySampler{StaticSampler: s.StaticSampler, fail: &s.d.failPoll}.RNIC(ctx, n)
}

// reading is the passive reading that the test chose.
func (d *passiveDriver) reading() *model.PCIePassive {
	out := &model.PCIePassive{Sampled: true}
	if d.finding != 0 {
		out.Findings = append(out.Findings, model.PCIeLinkFinding{
			Link: passiveEventLink, State: model.PCIeLinkUncorrectable, WindowSeconds: 60,
			LastEvent: time.Unix(d.finding, 0),
			// The count names the event in the evidence of a report.
			Ends: []model.PCIeLinkEnd{{BDF: "0000:38:00.0", Port: true, Uncorrectable: map[string]uint64{"SDES": uint64(d.finding)}}},
		})
	}
	if d.rate {
		out.Findings = append(out.Findings, model.PCIeLinkFinding{Link: passiveRateLink, State: model.PCIeLinkSustained, WindowSeconds: 60})
	}
	return out
}

// take chooses and runs one tick.
func (d *passiveDriver) take(rng *rand.Rand) passiveStep {
	samples := []string{"counted", "unchanged"}
	if d.finding != 0 {
		samples = append(samples, "ends")
	}
	step := passiveStep{
		Sample: tracetest.Pick(rng, samples...), Rate: tracetest.Pick(rng, true, false),
		Poll: tracetest.Pick(rng, "fails", "hostIdle", "hostBusy"), Alarm: tracetest.Pick(rng, true, false),
	}
	d.rate, d.alarm, d.failPoll = step.Rate, step.Alarm, step.Poll == "fails"
	switch step.Sample {
	case "counted":
		d.event++
		d.finding = d.event
	case "ends":
		d.finding = 0
	}
	heldBefore := d.pending
	gpus := d.mon.Sampler.(passiveSampler).GPU
	for i := range gpus {
		gpus[i].Idle = step.Poll == "hostIdle"
	}
	d.probes.Store(0)
	d.stepFor(passiveTick)
	d.written = d.reports()
	step.Started = d.probes.Load() > 0
	d.note(heldBefore, !d.failPoll)
	d.observe(&step)
	return step
}

// note counts the situations that the step reached.
func (d *passiveDriver) note(before idleHold, clean bool) {
	for _, rep := range d.written {
		events, rate := d.namedCauses(rep)
		if rep.Trigger == model.TriggerPassive {
			switch {
			case len(events) == 0 && rate:
				d.seen["passive report names the rate alone"]++
			case len(events) > 0 && d.finding != 0:
				d.seen["passive report names a standing event"]++
			case len(events) > 0:
				d.seen["passive report names an ended event"]++
			}
			if len(events) > 1 {
				d.seen["passive report names a replaced event"]++
			}
			if len(events) > 2 {
				d.seen["passive report names two replaced events"]++
			}
			if !clean {
				d.seen["passive report while polls fail"]++
				if d.pending.held {
					d.seen["passive report past the hold limit"]++
				}
			}
			continue
		}
		if len(events) > 0 {
			d.seen["engine report names the event"]++
		}
		if len(events) > 1 {
			d.seen["engine report names a replaced event"]++
		}
		if len(events) > 0 && slices.Max(events) < d.event {
			d.seen["confirmed report names an event that a newer one replaced"]++
		}
	}
	if len(d.written) > 1 {
		d.seen["two reports on one poll"]++
	}
	if before.held && !d.pending.held && len(before.rep.PCIeLinks) > 0 && !slices.ContainsFunc(d.written, func(r model.Report) bool { return r.Trigger != model.TriggerPassive }) {
		d.seen["held report discarded with an event in it"]++
	}
	if !clean && before.held && len(d.written) == 0 {
		d.seen["failed poll holds the passive report back"]++
	}
	if clean && len(d.written) == 0 {
		d.seen["clean poll without a report"]++
	}
	if d.alarm && d.probes.Load() == 0 {
		d.seen["alarm without a run"]++
	}
}

var evidenceEvent = regexp.MustCompile(`SDES=(\d+)`)

func eventsIn(evidence string) []int64 {
	var out []int64
	for _, m := range evidenceEvent.FindAllStringSubmatch(evidence, -1) {
		n, _ := strconv.ParseInt(m[1], 10, 64)
		out = append(out, n)
	}
	return out
}

// namedCauses is what a report says: the events its evidence names, and
// whether it names the rate of the other link.
func (d *passiveDriver) namedCauses(rep model.Report) (events []int64, rate bool) {
	d.t.Helper()
	for _, c := range rep.Causes {
		switch {
		case c.Code != model.CausePCIeLinkErrors:
			d.t.Fatalf("unexpected cause %s on %v", c.Code, c.Links)
		case analyzer.UncorrectableLinkCause(c) && slices.Equal(c.Links, []string{passiveEventLink}):
			events = append(events, eventsIn(c.Evidence)...)
		case !analyzer.UncorrectableLinkCause(c) && slices.Equal(c.Links, []string{passiveRateLink}) && !rate:
			rate = true
		default:
			d.t.Fatalf("unexpected cause %q on %v", c.Summary, c.Links)
		}
	}
	return events, rate
}

// observe writes down what the daemon wrote and keeps.
func (d *passiveDriver) observe(step *passiveStep) {
	d.t.Helper()
	step.Written = []passiveReport{}
	for _, rep := range d.written {
		events, rate := d.namedCauses(rep)
		kind := "engine"
		if rep.Trigger == model.TriggerPassive {
			kind = "passive"
		}
		// The order of the causes is no matter of the model.
		slices.Sort(events)
		step.Written = append(step.Written, passiveReport{Kind: kind, Events: append([]int64{}, events...), Rate: rate})
	}
	step.Track = d.track()
	if d.pending.held {
		step.Held = passiveHeld{Held: true, Age: min(int64(d.clk.Sub(d.heldAt)/passiveTick), passiveHoldTicks)}
		for _, f := range d.pending.rep.PCIeLinks {
			if f.Link == passiveRateLink {
				step.Held.Rate = true
			} else {
				step.Held.Win = f.LastEvent.Unix()
			}
		}
	}
	step.SinceEvent = passiveEvery
	if len(d.passive.events) > 0 {
		step.SinceEvent = d.since(model.PCIeLinkUncorrectable, passiveEventLink)
	}
	step.SinceRate = d.since(model.PCIeLinkSustained, passiveRateLink)
}

// track is the daemon's bookkeeping of the link's last event.
func (d *passiveDriver) track() passiveTrack {
	d.t.Helper()
	if len(d.passive.events) > 1 {
		d.t.Fatalf("events of more than one link: %v", slices.Collect(maps.Keys(d.passive.events)))
	}
	out := passiveTrack{Previous: []passiveOwed{}}
	for _, ev := range d.passive.events {
		out.Win, out.Reports, out.Ended = ev.window.Unix(), min(ev.reports, passiveReports), ev.ended
		for _, w := range ev.previous {
			named := eventsIn(w.evidence)
			if len(named) != 1 {
				d.t.Fatalf("the evidence of one event names %v: %s", named, w.evidence)
			}
			out.Previous = append(out.Previous, passiveOwed{Win: named[0], Reports: w.reports})
		}
	}
	return out
}

// since is the ticks since a report last named the cause of a finding in this
// state on link, up to --idle-interval; that is also "never".
func (d *passiveDriver) since(state model.PCIeLinkState, link string) int64 {
	for _, c := range analyzer.PassiveCauses(d.g, model.PCIePassive{Findings: []model.PCIeLinkFinding{{Link: link, State: state}}}) {
		if at, ok := d.passive.named[passiveKey(c)]; ok {
			return min(int64(d.clk.Sub(at)/passiveTick), passiveEvery)
		}
	}
	return passiveEvery
}
