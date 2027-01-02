package agent

import (
	"context"
	"fmt"
	"maps"
	"math/rand/v2"
	"regexp"
	"slices"
	"strconv"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
)

// Traces of the reports of uncorrectable PCIe link errors, for the model
// lean/Hostping/Passive. See trace_test.go.
//
// The daemon runs on the simulated host and the test's clock. Two things are
// replaced: the findings of the passive reading, which the execution chooses, and
// the mutual alarm, which starts the engine runs.

var passiveTraces = traceSuite[passiveAction]{
	name: "passive",
	header: struct {
		Model     string `json:"model"`
		Every     int    `json:"every"`
		HoldLimit int    `json:"hold_limit"`
		Reports   int    `json:"reports"`
	}{"passive", passiveEvery, passiveHoldTicks, passiveReports},
	situations: passiveSituations,
	start: func(t *testing.T, _ string, seen map[string]int) traceDriver[passiveAction] {
		return newPassiveDriver(t, seen)
	},
}

// TestPassiveTraces runs the committed executions again.
func TestPassiveTraces(t *testing.T) { passiveTraces.testCommitted(t) }

// TestPassiveRandomTraces records new ones (make test-traces).
func TestPassiveRandomTraces(t *testing.T) { passiveTraces.testRandom(t) }

// passiveAction is one tick.
type passiveAction struct {
	Sample string `json:"sample"` // counted, unchanged, ends
	Rate   bool   `json:"rate"`
	Poll   string `json:"poll"`  // fails, host_idle, host_busy
	Alarm  bool   `json:"alarm"` // an engine run is asked for
	// Starts is what the daemon made of that.
	Starts bool `json:"starts"`
}

// The sizes of the executions, in ticks.
const (
	passiveTick      = 30 * time.Second
	passiveEvery     = 4
	passiveHoldTicks = 2 // the documented minute, not the daemon's constant
	passiveReports   = 2 // likewise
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
	"failed poll holds the passive report back", "clean poll without a report",
}

type passiveDriver struct {
	*passiveDaemon
	failPoll bool
	alarm    bool
	event    int64 // the last event that was counted
	finding  int64 // the event whose finding stands
	rate     bool
	written  []model.Report
	seen     map[string]int
}

func newPassiveDriver(t *testing.T, seen map[string]int) *passiveDriver {
	cfg := passiveConfig()
	cfg.IdleInterval = passiveEvery * passiveTick
	// The alarm starts a run whenever the execution says so.
	cfg.BusyCooldown, cfg.MutualWindow, cfg.BusyInterval = 0, 0, 0
	d := &passiveDriver{passiveDaemon: newPassiveDaemon(t, cfg, ""), seen: seen}
	d.mon.Sampler = passiveSampler{StaticSampler: d.mon.Sampler.(monitor.StaticSampler), d: d}
	d.mon.MutualAlarm = func() bool { return d.alarm }
	d.mon.PCIeNeed = nil
	d.mon.ResumeIdle(d.clk.Add(1000 * time.Hour)) // no run but the alarm's
	d.mon.ObservePCIe = func(*model.PCIePassive) { d.passive.observe(d.reading()) }
	return d
}

// passiveSampler lets the execution fail a poll and load the GPUs.
type passiveSampler struct {
	monitor.StaticSampler
	d *passiveDriver
}

func (s passiveSampler) RNIC(ctx context.Context, n model.RNIC) (model.RNICCounters, error) {
	return flakySampler{StaticSampler: s.StaticSampler, fail: &s.d.failPoll}.RNIC(ctx, n)
}

// reading is the passive reading that the execution chose.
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

func (d *passiveDriver) next(rng *rand.Rand) passiveAction {
	samples := []string{"counted", "unchanged"}
	if d.finding != 0 {
		samples = append(samples, "ends")
	}
	return passiveAction{
		Sample: pick(rng, samples...), Rate: coin(rng), Poll: pick(rng, "fails", "host_idle", "host_busy"), Alarm: coin(rng),
	}
}

func (d *passiveDriver) step(a *passiveAction) error {
	d.rate, d.alarm = a.Rate, a.Alarm
	switch a.Sample {
	case "counted":
		d.event++
		d.finding = d.event
	case "ends":
		d.finding = 0
	case "unchanged":
	default:
		return unknownName("sample", a.Sample)
	}
	if !slices.Contains([]string{"fails", "host_idle", "host_busy"}, a.Poll) {
		return unknownName("poll", a.Poll)
	}
	d.failPoll = a.Poll == "fails"
	heldBefore, clean := d.pending, !d.failPoll
	gpus := d.mon.Sampler.(passiveSampler).GPU
	for i := range gpus {
		gpus[i].Idle = a.Poll == "host_idle"
	}
	d.stepFor(passiveTick)
	d.written = d.reports()
	// A run is held since this tick, or its report is out at once.
	a.Starts = d.pending.held && d.heldAt.Equal(d.clk) ||
		slices.ContainsFunc(d.written, func(r model.Report) bool { return r.Trigger != model.TriggerPassive && r.Mode == model.ModeBusy })
	return d.note(heldBefore, clean)
}

// note counts the situations that the step reached.
func (d *passiveDriver) note(before idleHold, clean bool) error {
	for _, rep := range d.written {
		events, rate, err := namedCauses(rep)
		if err != nil {
			return err
		}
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
	return nil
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
func namedCauses(rep model.Report) (events []int64, rate bool, err error) {
	for _, c := range rep.Causes {
		switch {
		case c.Code != model.CausePCIeLinkErrors:
			return nil, false, fmt.Errorf("unexpected cause %s on %v", c.Code, c.Links)
		case analyzer.UncorrectableLinkCause(c) && slices.Equal(c.Links, []string{passiveEventLink}):
			events = append(events, eventsIn(c.Evidence)...)
		case !analyzer.UncorrectableLinkCause(c) && slices.Equal(c.Links, []string{passiveRateLink}) && !rate:
			rate = true
		default:
			return nil, false, fmt.Errorf("unexpected cause %q on %v", c.Summary, c.Links)
		}
	}
	for i, e := range events {
		if slices.Contains(events[:i], e) {
			return nil, false, fmt.Errorf("a report names event %d twice: %+v", e, rep.Causes)
		}
	}
	return events, rate, nil
}

type (
	passiveState struct {
		Written    []passiveReport `json:"written"`
		Track      passiveTrack    `json:"track"`
		Held       passiveHeld     `json:"held"`
		SinceEvent int64           `json:"since_event"`
		SinceRate  int64           `json:"since_rate"`
	}
	passiveReport struct {
		Kind   string  `json:"kind"`
		Events []int64 `json:"events"`
		Rate   bool    `json:"rate"`
	}
	passiveTrack struct {
		Win      int64         `json:"win"`
		Reports  int           `json:"reports"`
		Ended    bool          `json:"ended"`
		Previous []passiveOwed `json:"previous"`
	}
	passiveOwed struct {
		Win     int64 `json:"win"`
		Reports int   `json:"reports"`
	}
	passiveHeld struct {
		Held bool  `json:"held"`
		Win  int64 `json:"win"`
		Rate bool  `json:"rate"`
		Age  int64 `json:"age"`
	}
)

func (d *passiveDriver) observe() (any, error) {
	out := passiveState{Written: []passiveReport{}, SinceEvent: passiveEvery}
	for _, rep := range d.written {
		events, rate, err := namedCauses(rep)
		if err != nil {
			return nil, err
		}
		slices.Sort(events)
		kind := "engine"
		if rep.Trigger == model.TriggerPassive {
			kind = "passive"
		}
		out.Written = append(out.Written, passiveReport{Kind: kind, Events: append([]int64{}, events...), Rate: rate})
	}
	var err error
	if out.Track, err = d.track(); err != nil {
		return nil, err
	}
	if d.pending.held {
		out.Held = passiveHeld{Held: true, Age: min(int64(d.clk.Sub(d.heldAt)/passiveTick), passiveHoldTicks)}
		for _, f := range d.pending.rep.PCIeLinks {
			if f.Link == passiveRateLink {
				out.Held.Rate = true
			} else {
				out.Held.Win = f.LastEvent.Unix()
			}
		}
	}
	if len(d.passive.events) > 0 {
		out.SinceEvent = d.since(model.PCIeLinkUncorrectable, passiveEventLink)
	}
	out.SinceRate = d.since(model.PCIeLinkSustained, passiveRateLink)
	return out, nil
}

// track is the daemon's bookkeeping of the link's last event.
func (d *passiveDriver) track() (passiveTrack, error) {
	out := passiveTrack{Previous: []passiveOwed{}}
	if len(d.passive.events) > 1 {
		return out, fmt.Errorf("events of more than one link: %v", slices.Collect(maps.Keys(d.passive.events)))
	}
	for _, ev := range d.passive.events {
		out.Win, out.Reports, out.Ended = ev.window.Unix(), min(ev.reports, passiveReports), ev.ended
		for _, w := range ev.previous {
			named := eventsIn(w.evidence)
			if len(named) != 1 {
				return out, fmt.Errorf("the evidence of one event names %v: %s", named, w.evidence)
			}
			out.Previous = append(out.Previous, passiveOwed{Win: named[0], Reports: w.reports})
		}
	}
	return out, nil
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
