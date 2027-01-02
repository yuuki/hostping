package agent

import (
	"context"
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strconv"
	"testing"
	"time"

	quintconnect "github.com/senna-lang/quint-connect-go"
	"github.com/senna-lang/quint-connect-go/mbt"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/mbttest"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
)

// Model-based test of the reports of uncorrectable PCIe link errors:
// executions of the Quint model specs/passive_events.qnt are replayed against
// the daemon's tick, and the reports it writes and its bookkeeping are compared
// with the model after every step. See specs/README.md.
//
// The daemon runs on the simulated host and the test's clock. Two things are
// replaced: the findings of the passive reading, which the execution chooses, and
// the mutual alarm, which starts the engine runs.

var passiveSuite = mbttest.Suite{
	Model:     "../../specs/passive_events.qnt",
	Dir:       "testdata/passive_events",
	Observe:   []string{"written", "track", "held", "sinceEvent", "sinceRate"},
	Instances: []mbttest.Instance{{Name: "replayed", Situations: passiveSituations}},
	Replay: func(t *testing.T, _ mbttest.Instance, opts mbt.Options) map[string]int {
		t.Helper()
		seen := map[string]int{}
		mbt.Run(t, func() quintconnect.Driver { return newPassiveDriver(t, seen) }, opts)
		return seen
	},
}

// TestPassiveEventsTraces replays the committed executions of the model.
func TestPassiveEventsTraces(t *testing.T) { passiveSuite.TestTraces(t) }

// TestPassiveEventsModel samples fresh executions (make test-mbt).
func TestPassiveEventsModel(t *testing.T) { passiveSuite.TestModel(t) }

// TestUpdatePassiveEventsTraces chooses the committed executions anew (make
// update-mbt-traces).
func TestUpdatePassiveEventsTraces(t *testing.T) { passiveSuite.Update(t) }

// The constants of the instance "replayed", in ticks.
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
	starts   bool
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
	d.mon.MutualAlarm = func() bool { return d.starts }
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

// Step implements quintconnect.Driver.
func (d *passiveDriver) Step(action string, picks map[string]quintconnect.Value) error {
	if action == "init" {
		return nil
	}
	sample, err := mbttest.Tag(picks, "sample")
	if err != nil {
		return err
	}
	poll, err := mbttest.Tag(picks, "poll")
	if err != nil {
		return err
	}
	var okRate, okStarts bool
	d.rate, okRate = picks["rate"].AsBool()
	d.starts, okStarts = picks["starts"].AsBool()
	if !okRate || !okStarts {
		return fmt.Errorf("%s: incomplete picks %v", action, picks)
	}
	switch sample {
	case "Counted":
		d.event++
		d.finding = d.event
	case "Ends":
		d.finding = 0
	case "Unchanged":
	default:
		return fmt.Errorf("unknown sample %q", sample)
	}
	d.failPoll = poll == "Fails"
	heldBefore, clean := d.pending, !d.failPoll
	gpus := d.mon.Sampler.(passiveSampler).GPU
	for i := range gpus {
		gpus[i].Idle = poll == "HostIdle"
	}
	d.stepFor(passiveTick)
	d.written = d.reports()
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

// Observe implements quintconnect.Driver.
func (d *passiveDriver) Observe() (map[string]quintconnect.Value, error) {
	var written []quintconnect.Value
	for _, rep := range d.written {
		events, rate, err := namedCauses(rep)
		if err != nil {
			return nil, err
		}
		kind := "Engine"
		if rep.Trigger == model.TriggerPassive {
			kind = "Passive"
		}
		written = append(written, quintconnect.Record(map[string]quintconnect.Value{
			"kind": mbttest.Variant(kind), "events": quintconnect.Set(ints(events)...), "rate": quintconnect.Bool(rate),
		}))
	}
	track, err := d.track()
	if err != nil {
		return nil, err
	}
	held := map[string]quintconnect.Value{
		"held": quintconnect.Bool(d.pending.held), "win": quintconnect.Int64(0), "rate": quintconnect.Bool(false), "age": quintconnect.Int64(0),
	}
	if d.pending.held {
		held["age"] = quintconnect.Int64(min(int64(d.clk.Sub(d.heldAt)/passiveTick), passiveHoldTicks))
		for _, f := range d.pending.rep.PCIeLinks {
			if f.Link == passiveRateLink {
				held["rate"] = quintconnect.Bool(true)
			} else {
				held["win"] = quintconnect.Int64(f.LastEvent.Unix())
			}
		}
	}
	sinceEvent := quintconnect.Int64(passiveEvery)
	if len(d.passive.events) > 0 {
		sinceEvent = d.since(model.PCIeLinkUncorrectable, passiveEventLink)
	}
	return map[string]quintconnect.Value{
		"written": quintconnect.List(written...), "track": track, "held": quintconnect.Record(held),
		"sinceEvent": sinceEvent,
		"sinceRate":  d.since(model.PCIeLinkSustained, passiveRateLink),
	}, nil
}

// track is the daemon's bookkeeping of the link's last event.
func (d *passiveDriver) track() (quintconnect.Value, error) {
	if len(d.passive.events) > 1 {
		return quintconnect.Value{}, fmt.Errorf("events of more than one link: %v", slices.Collect(maps.Keys(d.passive.events)))
	}
	win, reports, ended := int64(0), 0, false
	var previous []quintconnect.Value
	for _, ev := range d.passive.events {
		win, reports, ended = ev.window.Unix(), ev.reports, ev.ended
		for _, w := range ev.previous {
			named := eventsIn(w.evidence)
			if len(named) != 1 {
				return quintconnect.Value{}, fmt.Errorf("the evidence of one event names %v: %s", named, w.evidence)
			}
			previous = append(previous, quintconnect.Record(map[string]quintconnect.Value{
				"win": quintconnect.Int64(named[0]), "reports": quintconnect.Int64(int64(w.reports)),
			}))
		}
	}
	return quintconnect.Record(map[string]quintconnect.Value{
		"win": quintconnect.Int64(win), "reports": quintconnect.Int64(int64(min(reports, passiveReports))),
		"ended": quintconnect.Bool(ended), "previous": quintconnect.List(previous...),
	}), nil
}

// since is the ticks since a report last named the cause of a finding in this
// state on link, up to --idle-interval; that is also "never".
func (d *passiveDriver) since(state model.PCIeLinkState, link string) quintconnect.Value {
	for _, c := range analyzer.PassiveCauses(d.g, model.PCIePassive{Findings: []model.PCIeLinkFinding{{Link: link, State: state}}}) {
		if at, ok := d.passive.named[passiveKey(c)]; ok {
			return quintconnect.Int64(min(int64(d.clk.Sub(at)/passiveTick), passiveEvery))
		}
	}
	return quintconnect.Int64(passiveEvery)
}

func ints(ns []int64) []quintconnect.Value {
	var out []quintconnect.Value
	for _, n := range ns {
		out = append(out, quintconnect.Int64(n))
	}
	return out
}
