package engine

import (
	"context"
	"fmt"
	"slices"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
)

// sweepRNIC probes every path of n the run's mode takes (Graph.ProbePaths),
// in order: the measurements it got, one per path that answered, and the
// paths it skipped with their reasons. A path on a loaded RNIC is read
// busyRepeated times and reduced to its median. An error ends the run: a
// cancelled context, or a probe failure the run cannot skip.
func (e *Engine) sweepRNIC(ctx context.Context, req RunRequest, n model.RNIC) (ms []model.PathMeasurement, skips []probeSkip, err error) {
	paths := e.Graph.ProbePaths(n.ID, req.Mode)
	repeated := e.busyRepeated(req, n.ID, paths)
	samples := busySampleCount(e.Cfg)
	// portFail is the failure that showed this RNIC's port cannot loop
	// back (portFailFast); answered is whether any of its probes returned
	// a reading in this run.
	var portFail error
	answered := false
	for _, p := range paths {
		ep, ok := e.Graph.Endpoint(p.Endpoint)
		if !ok {
			continue
		}
		if err := computeModeSkip(ep, req.GPUComputeMode); err != nil {
			skips = append(skips, probeSkip{rnic: n.ID, ep: ep.ID, kind: ep.Kind, err: err})
			continue
		}
		if portFail != nil {
			skips = append(skips, probeSkip{rnic: n.ID, ep: ep.ID, kind: ep.Kind, err: notProbedError(portFail)})
			continue
		}
		want := 1
		if repeated[p.Endpoint] {
			want = samples
		}
		var got []model.PathMeasurement
		var skipErr error
		for i := 0; i < want; i++ {
			// A prober blocks until its own timeout, so the run can only be
			// interrupted between probes; abort before starting another one.
			if err := ctx.Err(); err != nil {
				return nil, nil, err
			}
			m, err := e.Prober.Loopback(ctx, n, ep, e.Cfg.SmallMsgBytes, e.Cfg.LargeMsgBytes)
			if err != nil {
				if !skippableProbe(err) {
					return nil, nil, fmt.Errorf("loopback %s->%s: %w", n.ID, ep.ID, err)
				}
				// The reasons a probe is skippable (no GDR, no device, no
				// GID, a failed setup) do not come and go between two
				// readings of the same path, so spend no further probes on
				// it. A path that already answered keeps the readings it
				// has: it is measured, not skipped, and counting it as both
				// would double it in the report.
				skipErr = err
				break
			}
			m.EndpointKind = ep.Kind
			e.reportAddressing(n, m.Addressing)
			got = append(got, m)
		}
		if len(got) == 0 {
			skips = append(skips, probeSkip{rnic: n.ID, ep: ep.ID, kind: ep.Kind, err: skipErr})
			if !answered && portFailFast(n, skipErr) {
				portFail = skipErr
			}
			continue
		}
		answered = true
		ms = append(ms, medianMeasurement(got))
	}
	return ms, skips, nil
}

// busyRepeated is the set of this RNIC's endpoints whose path is measured
// Cfg.BusySamples times instead of once, keyed by endpoint ID.
//
// A loaded RNIC cannot be judged against the idle baseline, so §4.3 compares
// its endpoints against each other. One reading per endpoint leaves that
// comparison as noisy as a single probe: the spread between two readings of the
// same healthy path clears --abnormal-th often enough to report a different
// sibling abnormal on every run. Classifying the median of several readings
// removes that, at the price of probe time on an RNIC that is already carrying
// service traffic — which is the overhead §4.3 wants kept small. So the extra
// probes are spent only where they can change a verdict:
//
//   - Busy mode only, and only on the RNICs the monitor reported loaded. Every
//     other RNIC is judged against the idle baseline, which does not compare
//     paths with each other, so an idle run probes each path exactly once.
//   - Only where the RNIC has a second endpoint at the same communication
//     distance. A distance holding one endpoint has no other reading to be
//     judged against and falls through to uncertain whatever it reads
//     (analyzer.busyRef), so repeating it buys nothing.
//
// This mirrors the analyzer's comparison rather than sharing it. The two can
// only disagree about a path that is measured once but compared after all,
// which is the single-sample behaviour this replaces, not a new failure.
func (e *Engine) busyRepeated(req RunRequest, rnic string, paths []model.Path) map[string]bool {
	if req.Mode != model.ModeBusy || !req.BusyRNICs[rnic] || busySampleCount(e.Cfg) < 2 {
		return nil
	}
	// In busy mode ProbePaths has already reduced paths to the busy probe set,
	// which is the set the sibling comparison draws on.
	siblings := map[model.Distance]int{}
	for _, p := range paths {
		siblings[p.Distance]++
	}
	out := map[string]bool{}
	for _, p := range paths {
		if siblings[p.Distance] > 1 {
			out[p.Endpoint] = true
		}
	}
	return out
}

// busySampleCount is Cfg.BusySamples as a usable probe count: a zero value
// (a Config built as a literal rather than from Defaults) and an explicit
// --busy-samples 0 both mean the single reading of §4.3 as written.
func busySampleCount(cfg config.Config) int {
	if cfg.BusySamples < 1 {
		return 1
	}
	return int(cfg.BusySamples)
}

// medianMeasurement reduces repeated readings of one path to the row the
// analyzer classifies.
//
// Each field takes its own median rather than one whole reading being picked by
// its bandwidth, because the analyzer reads them independently: bandwidth
// against the §4.3 sibling reference or the distance baseline, SmallLatNsP50
// against the same_switch latency baseline for ACS/ATS. Carrying one reading's
// outlier latency next to another's median bandwidth would leave half the noise
// in place. The result is therefore a summary of the samples rather than a
// single observation — every field is a level the path held in at least half of
// them. The status fields are left as the prober returned them, exactly as they
// are for a single reading: classifying the row is the analyzer's.
func medianMeasurement(ms []model.PathMeasurement) model.PathMeasurement {
	out := ms[0]
	if len(ms) == 1 {
		return out
	}
	out.BandwidthBPS = medianOf(ms, func(m model.PathMeasurement) uint64 { return m.BandwidthBPS })
	out.SmallLatNsP50 = medianOf(ms, func(m model.PathMeasurement) uint64 { return m.SmallLatNsP50 })
	out.SmallLatNsP99 = medianOf(ms, func(m model.PathMeasurement) uint64 { return m.SmallLatNsP99 })
	out.LargeLatNsP50 = medianOf(ms, func(m model.PathMeasurement) uint64 { return m.LargeLatNsP50 })
	out.Verbs = model.VerbNs{
		GPUAlloc:  medianOf(ms, func(m model.PathMeasurement) uint64 { return m.Verbs.GPUAlloc }),
		MRReg:     medianOf(ms, func(m model.PathMeasurement) uint64 { return m.Verbs.MRReg }),
		QPSetup:   medianOf(ms, func(m model.PathMeasurement) uint64 { return m.Verbs.QPSetup }),
		MemWarmup: medianOf(ms, func(m model.PathMeasurement) uint64 { return m.Verbs.MemWarmup }),
	}
	return out
}

// medianOf is the median of one field over the samples, averaging the two
// middle readings when there is an even number of them. Probe values are
// bandwidths and nanosecond latencies, far below the range where the sum of two
// uint64 could overflow.
func medianOf(ms []model.PathMeasurement, field func(model.PathMeasurement) uint64) uint64 {
	v := make([]uint64, len(ms))
	for i, m := range ms {
		v[i] = field(m)
	}
	slices.Sort(v)
	if len(v)%2 == 1 {
		return v[len(v)/2]
	}
	return (v[len(v)/2-1] + v[len(v)/2]) / 2
}
