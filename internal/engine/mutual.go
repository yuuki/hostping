package engine

import (
	"context"
	"fmt"
	"slices"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// sweptPairs is the mutual pairs both of whose RNICs the run sweeps: every
// pair, unless the run is restricted to some RNICs.
func sweptPairs(req RunRequest, pairs [][2]model.RNIC) [][2]model.RNIC {
	if req.OnlyRNICs == nil {
		return pairs
	}
	var out [][2]model.RNIC
	for _, p := range pairs {
		if req.sweeps(p[0].ID) && req.sweeps(p[1].ID) {
			out = append(out, p)
		}
	}
	return out
}

// mutual returns the run's mutual measurements: the scheduled probe's window
// when it is running and full, else one burst per pair from the prober.
func (e *Engine) mutual(ctx context.Context, pairs [][2]model.RNIC) ([]model.MutualMeasurement, error) {
	if e.Mutual != nil {
		if ms, ready := e.Mutual.Snapshot(); ready {
			return ms, nil
		}
	}
	var out []model.MutualMeasurement
	for _, pair := range pairs {
		a, b := pair[0], pair[1]
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		m, err := e.Prober.Mutual(ctx, a, b)
		if err != nil {
			if skippableProbe(err) {
				continue
			}
			return nil, err
		}
		out = append(out, m)
	}
	return out, nil
}

// markCrossRail sets CrossRail on every measurement whose RNICs sit on
// different rails. It is marked here, from the graph, rather than by each
// prober, so the live, simulated and test probers all agree on it.
func markCrossRail(g topology.Graph, ms []model.MutualMeasurement) {
	for i := range ms {
		a, okA := g.RNIC(ms[i].Src)
		b, okB := g.RNIC(ms[i].Dst)
		ms[i].CrossRail = okA && okB && topology.CrossRail(a, b)
	}
}

// reportMutualPairs says once that the mutual probe has nothing to measure.
// Without it an empty pair set is indistinguishable from a broken probe: no
// hostping.mutual.* series is exported and the ToN diagnoses (RNIC
// connectivity failure, RNIC packet drops) never fire, with nothing said. The
// fabric keys carry the reason. One key per RNIC under the default rail scope
// is a rail-optimized host, which --mutual-scope=host pairs across rails when
// they route to each other; "unknown" is a missing RoCEv2 GID, which no scope
// pairs.
//
// Like reportSkips this is keyed on the reported state, so a daemon polling
// every --metric-interval states a standing condition once per change, and a
// pair set that comes back clears the key. Unlike reportSkips it says nothing
// on recovery: the resumed hostping.mutual.* series is that signal, and the
// graph is fixed for the life of a process, so the agent cannot reach it.
func (e *Engine) reportMutualPairs(pairs [][2]model.RNIC) {
	if len(pairs) > 0 {
		delete(e.lastLogged, logMutualPairs)
		return
	}
	keys := e.Graph.FabricKeys()
	scope := e.Cfg.MutualScope
	if scope == "" {
		scope = model.MutualScopeRail
	}
	if !e.changed(logMutualPairs, fmt.Sprintf("%s %d %q", scope, len(e.Graph.RNICs), keys)) {
		return
	}
	need := "two RNICs with a RoCEv2 GID"
	if e.Cfg.MutualInfiniBand {
		need = "two RNICs of one link layer with a RoCEv2 GID or InfiniBand LID"
	}
	if scope == model.MutualScopeRail {
		need = "a shared IPv4 subnet or typed GID rail"
		if e.Cfg.MutualInfiniBand {
			need = "a shared IPv4 subnet, typed GID or InfiniBand subnet rail"
		}
		// Two or more probeable rails are what host scope would pair.
		rails := len(keys)
		if slices.Contains(keys, "unknown") {
			rails--
		}
		if rails > 1 {
			need += " (--mutual-scope=host pairs across rails that route to each other)"
		}
	}
	e.logf("hostping: mutual probe has no RNIC pairs (scope=%s rnics=%d fabrics=%q); pairing needs %s, so RNIC connectivity and packet drop diagnoses are unavailable",
		scope, len(e.Graph.RNICs), keys, need)
}
