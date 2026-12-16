package engine

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/baseline"
	"github.com/yuuki/hostping/internal/model"
)

// recheckLatency re-measures the paths the sweep reads latency-abnormal
// against their siblings (analyzer.PlanLatencyRecheck): each path is read in
// turn with siblings of its class — path, sibling, path, sibling, ... — so both
// sides are read in the same time window, and analyzer.JudgeLatencyRecheck
// decides from the re-reads whether the verdict holds. The result is keyed by
// "rnic->endpoint" for analyzer.Input.LatencyRecheck. Only the re-reads'
// small-message p50 is used; the sweep's measurements are left as they are.
//
// Busy runs judge no latency and recheck nothing, and neither does an engine
// with SkipLatencyRecheck. A probe that fails, or returns no small-message
// latency, abandons that path's recheck and the path keeps its sweep verdict:
// a recheck that could not be completed is no evidence the verdict was wrong.
// Like the sweep, the context is checked before every probe.
//
// The second result names the candidates left out by the per-run cap, for
// analyzer.Input.LatencyRecheckSkipped. Each run that plans a recheck passes
// the engine's count of such runs as the plan's offset, so the cap rotates
// over the candidates and no RNIC is starved run after run.
func (e *Engine) recheckLatency(ctx context.Context, req RunRequest, ms []model.PathMeasurement, ov baseline.Overlay) (map[string]model.LatencyRecheck, map[string]model.LatencyRecheckSkip, error) {
	if req.Mode == model.ModeBusy || e.SkipLatencyRecheck {
		return nil, nil, nil
	}
	sel := analyzer.PlanLatencyRecheck(e.Graph, ms, req.Mode, e.Cfg, ov, e.latencyRechecks)
	plans := sel.Plans
	if len(plans) == 0 {
		return nil, nil, nil
	}
	e.latencyRechecks++
	var capped map[string]model.LatencyRecheckSkip
	if len(sel.Capped) > 0 {
		capped = map[string]model.LatencyRecheckSkip{}
		names := make([]string, 0, len(sel.Capped))
		for _, p := range sel.Capped {
			capped[p.String()] = model.LatencyRecheckSkipCap
			names = append(names, p.String())
		}
		e.logf("hostping: latency recheck capped at %d paths; %d left for a later run, their streaks held: %s", analyzer.LatencyRecheckMaxPaths, len(names), strings.Join(names, " "))
	}
	out := map[string]model.LatencyRecheck{}
	for _, plan := range plans {
		// One read of the path before each sibling: path, sib0, path, sib1, ...
		order := make([]analyzer.PathRef, 0, 2*len(plan.Siblings))
		for _, sib := range plan.Siblings {
			order = append(order, plan.Path, sib)
		}
		path, sibs, ok, err := e.recheckReads(ctx, "latency", plan.Path.String(), plan.Path, order, smallLatency, "no small-message latency")
		if err != nil {
			return nil, nil, err
		}
		if !ok {
			continue
		}
		rc := analyzer.JudgeLatencyRecheck(path, sibs, e.Cfg)
		rc.Siblings = pathNames(plan.Siblings)
		out[plan.Path.String()] = rc
	}
	return out, capped, nil
}

// recheckBusy re-reads the paths a busy sweep reads abnormal against their
// siblings on a loaded RNIC (analyzer.PlanBusyRecheck): for
// analyzer.BusyRecheckRounds rounds, each round reads the path and then every
// planned sibling once, all on the same RNIC, so both sides share a time
// window. analyzer.JudgeBusyRecheck decides from the re-reads alone whether
// the verdict holds. The result is keyed by "rnic->endpoint" for
// analyzer.Input.BusyRecheck; the sweep's measurements are left as they are.
//
// Only busy runs recheck. A probe that fails, or returns no bandwidth,
// abandons that path's recheck and the path keeps its sweep verdict: a
// recheck that could not be completed is no evidence the verdict was wrong.
// Like the sweep, the context is checked before every probe.
func (e *Engine) recheckBusy(ctx context.Context, req RunRequest, ms []model.PathMeasurement, ov baseline.Overlay) (map[string]model.BusyRecheck, error) {
	if req.Mode != model.ModeBusy {
		return nil, nil
	}
	plans := analyzer.PlanBusyRecheck(e.Graph, ms, req.Mode, req.BusyRNICs, e.Cfg, ov)
	if len(plans) == 0 {
		return nil, nil
	}
	out := map[string]model.BusyRecheck{}
	for _, plan := range plans {
		order := pathRounds(plan.Path, plan.Siblings, analyzer.BusyRecheckRounds)
		path, sibs, ok, err := e.recheckReads(ctx, "busy", plan.Path.String(), plan.Path, order, bandwidth, "no bandwidth")
		if err != nil {
			return nil, err
		}
		if !ok {
			continue
		}
		rc := analyzer.JudgeBusyRecheck(path, sibs, e.Cfg.AbnormalTh)
		rc.Rounds = analyzer.BusyRecheckRounds
		rc.Siblings = pathNames(plan.Siblings)
		out[plan.Path.String()] = rc
	}
	return out, nil
}

// recheckIdleBandwidth re-reads the groups of paths a sweep reads abnormal
// against the idle baseline (analyzer.PlanBWRecheck): for
// analyzer.BWRecheckRounds rounds, each round reads the group's
// representative and then each of its references on other RNICs once, so
// both sides share a time window. analyzer.JudgeBWRecheck decides the group
// from the re-reads alone. The result is keyed by group for
// analyzer.Input.BWRecheck; the sweep's measurements are left as they are.
//
// Idle runs recheck, and so do busy runs for the RNICs they judge against the
// idle baseline; calibration turns it off with SkipBWRecheck. A probe that
// fails, or returns no bandwidth, abandons that group's recheck and the group
// keeps its sweep verdict. Like the sweep, the context is checked before
// every probe.
func (e *Engine) recheckIdleBandwidth(ctx context.Context, req RunRequest, ms []model.PathMeasurement, ov baseline.Overlay) (map[string]model.BandwidthRecheck, error) {
	if e.SkipBWRecheck {
		return nil, nil
	}
	plans := analyzer.PlanBWRecheck(e.Graph, ms, req.Mode, req.BusyRNICs, e.Cfg, ov)
	if len(plans) == 0 {
		return nil, nil
	}
	out := map[string]model.BandwidthRecheck{}
	for _, plan := range plans {
		order := pathRounds(plan.Path, plan.Refs, analyzer.BWRecheckRounds)
		path, refs, ok, err := e.recheckReads(ctx, "bandwidth", plan.Group, plan.Path, order, bandwidth, "no bandwidth")
		if err != nil {
			return nil, err
		}
		if !ok {
			continue
		}
		rc := analyzer.JudgeBWRecheck(path, refs, plan.BaselineBPS, e.Cfg.AbnormalTh)
		rc.Path = plan.Path.String()
		rc.Rounds = analyzer.BWRecheckRounds
		rc.Refs = pathNames(plan.Refs)
		out[plan.Group] = rc
	}
	return out, nil
}

// pathRounds is the read order of a recheck that reads the path and then
// each of the others once per round, rounds times over.
func pathRounds(path analyzer.PathRef, others []analyzer.PathRef, rounds int) []analyzer.PathRef {
	round := append([]analyzer.PathRef{path}, others...)
	return slices.Repeat(round, rounds)
}

// pathNames is the "rnic->endpoint" keys of paths, in order.
func pathNames(paths []analyzer.PathRef) []string {
	out := make([]string, 0, len(paths))
	for _, p := range paths {
		out = append(out, p.String())
	}
	return out
}

// smallLatency and bandwidth are the fields a recheck reads from a probe.
func smallLatency(m model.PathMeasurement) uint64 { return m.SmallLatNsP50 }
func bandwidth(m model.PathMeasurement) uint64    { return m.BandwidthBPS }

// recheckReads makes the re-reads of one recheck plan, in the order the
// caller built (the path and its siblings or references, however they are
// interleaved), and sorts the values read: those of path into the first
// result, every other into the second, in read order. kind and key name the
// recheck in the log line when it is abandoned.
//
// A read that fails for any reason but the context abandons the plan: the
// failure is logged, keyed by the path or reference that failed, and ok is
// false, so the caller keeps the sweep verdict. A cancelled context is
// returned as err and ends the run, like the sweep's.
func (e *Engine) recheckReads(ctx context.Context, kind, key string, path analyzer.PathRef, order []analyzer.PathRef, field func(model.PathMeasurement) uint64, missing string) (pathVals, otherVals []uint64, ok bool, err error) {
	for _, r := range order {
		v, err := e.readField(ctx, r, field, missing)
		if err != nil {
			if cerr := ctx.Err(); cerr != nil {
				return nil, nil, false, cerr
			}
			e.logf("hostping: %s recheck of %s abandoned, keeping the sweep verdict: %v", kind, key, fmt.Errorf("%s: %w", r, err))
			return nil, nil, false, nil
		}
		if r == path {
			pathVals = append(pathVals, v)
		} else {
			otherVals = append(otherVals, v)
		}
	}
	return pathVals, otherVals, true, nil
}

// readField probes one path once for a recheck and returns the field of the
// reading; a reading without it (field is zero) is the error missing.
func (e *Engine) readField(ctx context.Context, p analyzer.PathRef, field func(model.PathMeasurement) uint64, missing string) (uint64, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	n, ok := e.Graph.RNIC(p.RNIC)
	if !ok {
		return 0, fmt.Errorf("no RNIC %s", p.RNIC)
	}
	ep, ok := e.Graph.Endpoint(p.Endpoint)
	if !ok {
		return 0, fmt.Errorf("no endpoint %s", p.Endpoint)
	}
	m, err := e.Prober.Loopback(ctx, n, ep, e.Cfg.SmallMsgBytes, e.Cfg.LargeMsgBytes)
	if err != nil {
		return 0, err
	}
	if v := field(m); v != 0 {
		return v, nil
	}
	return 0, errors.New(missing)
}
