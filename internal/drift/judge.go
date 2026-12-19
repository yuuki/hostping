package drift

import (
	"math"

	"github.com/yuuki/hostping/internal/model"
)

// signal is one tracked reading: where it lives in a Reading, and which
// direction is worse.
type signal struct {
	name  model.DriftSignal
	value func(Reading) float64
	// higherIsWorse is false for bandwidth.
	higherIsWorse bool
}

var signals = []signal{
	{model.DriftBandwidth, func(r Reading) float64 { return r.BandwidthBPS }, false},
	{model.DriftLatencyP50, func(r Reading) float64 { return r.LatP50Ns }, true},
	{model.DriftLatencyP99, func(r Reading) float64 { return r.LatP99Ns }, true},
}

// worse turns a value of s into one for which higher is worse, whatever the
// signal: a bandwidth is negated.
func (s signal) worse(v float64) float64 {
	if s.higherIsWorse {
		return v
	}
	return -v
}

// change is how far v lies on the worse side of ref, as a fraction of ref.
func (s signal) change(ref, v float64) float64 {
	return (s.worse(v) - s.worse(ref)) / ref
}

// threshold is the change the signal s of the path has to reach to be judged
// drifted: th, or noiseK times the scatter of its window when that is more.
// It is computed anew from the window with every run and is never frozen:
// a threshold taken from a young window is too rough to hold a verdict for
// months. For a signal that is drifted the scatter is read with less slack
// (staySlack).
func (h *PathHistory) threshold(s signal, th float64, drifted bool) float64 {
	ref := s.value(h.Ref.Reading)
	xs := make([]float64, len(h.Days))
	for i, d := range h.Days {
		xs[i] = s.worse(s.value(d.Reading))
	}
	slack := float64(enterSlack)
	if drifted {
		slack = staySlack
	}
	return math.Max(th, noiseK*scatter(xs, s.worse(ref), slack)/ref)
}

type comparison struct {
	model.DriftChange
	reference, current float64
	worseDays          int
}

func (s signal) compare(reference, current Reading, recent []Day, threshold float64) comparison {
	ref, now := s.value(reference), s.value(current)
	c := comparison{
		DriftChange: model.DriftChange{Signal: s.name, Change: s.change(ref, now), Threshold: threshold},
		reference:   ref, current: now,
	}
	for _, d := range recent {
		if s.change(ref, s.value(d.Reading)) >= threshold {
			c.worseDays++
		}
	}
	return c
}

// judge is the path's state at day and the findings of its drifted signals.
// It updates the verdicts in h and returns a log line per signal that
// drifted or stopped being drifted.
//
// A signal becomes drifted when the median of its recent days has moved by
// its threshold. It stops when that median is back inside half the
// threshold and at most one of the recent days still reads worse than the
// reference by the whole of it. Half the threshold, so that a level that
// sits near the threshold does not change its verdict with every day's
// noise. And the single days, so that a device that is degraded on some
// days and fine on others is not reported as recovered in a week in which
// the fine days are the majority.
func (t *Tracker) judge(p PathIdent, h *PathHistory, day int) (model.PathDrift, []model.DriftFinding, []string) {
	pd := model.PathDrift{RNIC: p.RNIC, Endpoint: p.Endpoint}
	if h.Ref == nil {
		pd.Reason = model.DriftCollectingReference
		return pd, nil, nil
	}
	recent := h.recent(day)
	if len(recent) < minRecentDays {
		pd.Reason = model.DriftFewRecentDays
		return pd, nil, nil
	}
	pd.Status = model.DriftStable
	cur := medianReading(readings(recent), minRecentDays)
	var findings []model.DriftFinding
	var logs []string
	for _, s := range signals {
		v, was := h.Drifted[s.name]
		c := s.compare(h.Ref.Reading, cur, recent, h.threshold(s, t.th, was))
		pd.Changes = append(pd.Changes, c.DriftChange)
		switch {
		case !was && c.Change < c.Threshold:
			continue
		case was && c.Change < c.Threshold/2 && c.worseDays <= 1:
			delete(h.Drifted, s.name)
			logs = append(logs, formatRecovery(p, s, c, v))
			continue
		case !was:
			v = Verdict{Since: day, Threshold: c.Threshold}
			if h.Drifted == nil {
				h.Drifted = map[model.DriftSignal]Verdict{}
			}
			h.Drifted[s.name] = v
		}
		pd.Status = model.DriftDrifted
		f := model.DriftFinding{
			RNIC: p.RNIC, Endpoint: p.Endpoint, Signal: s.name,
			Change: c.Change, Threshold: c.Threshold, WorseDays: c.worseDays, RecentDays: len(recent),
			Reference: c.reference, Recent: c.current,
			ReferenceFrom: dateOf(h.Ref.From), ReferenceTo: dateOf(h.Ref.To),
			RecentFrom: dateOf(recent[0].Day), RecentTo: dateOf(recent[len(recent)-1].Day),
			Since:       dateOf(v.Since),
			Temperature: temperature(p, h.Ref.Reading, cur),
		}
		var stepDay int
		f.Shape, stepDay = shapeOf(s, h.Days, math.Abs(c.current-c.reference))
		if f.Shape == model.DriftShapeStep {
			f.StepOn = dateOf(stepDay)
		}
		findings = append(findings, f)
		if !was {
			logs = append(logs, "drifted: "+FormatFinding(f)+formatChanges(t.softwareSince(h.Ref.From)))
		}
	}
	return pd, findings, logs
}

// temperature compares the temperature of the path's devices in the
// reference days (ref) with that in the recent days (cur). Only a device read
// on both sides is compared, and the verdict is steady only when every device
// of the path that can have a sensor was.
func temperature(p PathIdent, ref, cur Reading) model.DriftTemperature {
	type device struct {
		id       string
		ref, cur *float64
	}
	devs := []device{{p.RNIC, ref.TempRNIC, cur.TempRNIC}}
	if p.EndpointSensor {
		devs = append(devs, device{p.Endpoint, ref.TempEndpoint, cur.TempEndpoint})
	}
	out := model.DriftTemperature{Status: model.DriftTempSteady}
	missing := ""
	for _, d := range devs {
		switch {
		case d.ref != nil && d.cur != nil:
			out.Devices = append(out.Devices, model.DriftDeviceTemp{Device: d.id, ReferenceC: *d.ref, RecentC: *d.cur})
			if *d.cur-*d.ref >= thermalRiseC {
				out.Status = model.DriftTempRose
			}
		case missing != "":
		case d.ref == nil && d.cur == nil:
			missing = d.id + ": " + model.DriftTempNoSensor
		case d.ref == nil:
			missing = d.id + ": " + model.DriftTempNoReference
		default:
			missing = d.id + ": " + model.DriftTempNoRecent
		}
	}
	if out.Status != model.DriftTempRose && missing != "" {
		out.Status, out.Reason = model.DriftTempUnknown, missing
	}
	return out
}

// shapeOf reads how the signal s moved over the daily values ds, given the
// size of its change against the reference (in the signal's unit). It
// returns the first day at the new level for a step.
func shapeOf(s signal, ds []Day, change float64) (model.DriftShape, int) {
	if len(ds) < minShapeDays {
		return model.DriftShapeUnknown, 0
	}
	// worse holds the daily values with "higher is worse" for every signal,
	// and times the days they are of.
	worse, times := make([]float64, len(ds)), make([]float64, len(ds))
	for i, d := range ds {
		worse[i], times[i] = s.worse(s.value(d.Reading)), float64(d.Day)
	}
	// A step must carry most of the change and describe the window better
	// than a straight line does. The second test is what keeps a decline
	// that began inside the window from reading as a step in its middle.
	if at, rise, cost, ok := bestStep(worse); ok && rise >= stepShare*change && cost < lineCost(times, worse) {
		return model.DriftShapeStep, ds[at].Day
	}
	if mannKendallZ(worse) >= trendZ {
		return model.DriftShapeGradual, 0
	}
	return model.DriftShapeSustained, 0
}
