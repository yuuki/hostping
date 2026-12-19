package engine

import (
	"context"
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

func TestCollectivePlan(t *testing.T) {
	for _, g := range []topology.Graph{topology.Fig2(), topology.Fig2Rails(), topology.Fig2SNC()} {
		e := quietEngine(config.Defaults(), g, &flatProber{})
		rep := runWith(t, e, RunRequest{Mode: model.ModeIdle})
		batches, skipped := e.collectivePlan(rep.Paths, nil)
		seen := map[[2]string]bool{}
		for _, b := range batches {
			if len(b.targets) != len(g.RNICs) {
				t.Fatalf("%s: partial round %+v", g.Name, b.targets)
			}
			nics, roots := map[string]bool{}, map[string]bool{}
			var cross bool
			for i, v := range b.targets {
				key := [2]string{v.RNIC.ID, v.Endpoint.ID}
				if nics[key[0]] || seen[key] || b.solo[i].RNIC != key[0] || b.solo[i].Endpoint != key[1] {
					t.Fatalf("duplicate or mismatched target %v", key)
				}
				nics[key[0]], seen[key] = true, true
				if v.Endpoint.Kind == model.EndpointGPU {
					if roots[v.Endpoint.RootPort] {
						t.Fatalf("unbalanced GPU roots: %v", b.targets)
					}
					roots[v.Endpoint.RootPort] = true
				}
				if i > 0 && cross != (v.RNIC.Socket != v.Endpoint.Socket) {
					t.Fatal("inter-socket and intra-socket paths mixed")
				}
				cross = v.RNIC.Socket != v.Endpoint.Socket
			}
		}
		if len(seen) != len(g.Paths) || len(skipped) != 0 {
			t.Fatalf("%s: measured %d of %d paths, skipped %v", g.Name, len(seen), len(g.Paths), skipped)
		}
	}
}

type failingCollective struct {
	flatProber
	rounds, releases int
}

func (p *failingCollective) ReleaseGPU() { p.releases++ }
func (p *failingCollective) Collective(_ context.Context, targets []model.LoopbackTarget, _, _ uint32) ([]model.PathMeasurement, error) {
	p.rounds++
	if p.rounds == 2 {
		return nil, model.ErrNoGDR
	}
	var rows []model.PathMeasurement
	for _, v := range targets {
		rows = append(rows, flatMeasurement(v.RNIC, v.Endpoint))
	}
	return rows, nil
}

func TestCollectivePartialMesh(t *testing.T) {
	g := topology.Fig2()
	p := &failingCollective{}
	e := quietEngine(config.Defaults(), g, p)
	e.OneShot = true
	req := RunRequest{Mode: model.ModeIdle, HostIdle: true}
	rep := runWith(t, e, req)
	// Only the first four same-switch paths and one extra path answered.
	// GPU0 became exclusive after the sweep and GPU2's row lacks latency.
	rep.Paths = []model.PathMeasurement{
		pathOf(t, rep, "rnic0", "gpu0"), pathOf(t, rep, "rnic1", "gpu2"),
		pathOf(t, rep, "rnic2", "gpu4"), pathOf(t, rep, "rnic3", "gpu6"),
		pathOf(t, rep, "rnic2", "gpu5"),
	}
	rep.Paths[1].SmallLatNsP50 = 0
	req.GPUComputeMode = map[string]string{"gpu0": model.ComputeModeExclusiveProcess}
	if err := e.RunCollective(t.Context(), &rep, req); err != nil {
		t.Fatal(err)
	}
	s := rep.Collective
	if len(s.Rounds) != 1 || len(s.Rounds[0].Paths) != 2 || len(s.Skipped) != 3 {
		t.Fatalf("partial mesh %+v", s)
	}
	for i, id := range []string{"gpu0", "gpu2", "gpu5"} {
		if s.Skipped[i].Endpoint != id || s.Skipped[i].Reason == "" {
			t.Errorf("missing skip for %s: %+v", id, s.Skipped)
		}
	}
	// Losing the last peer should fail before any further WRITEs.
	req.GPUComputeMode["gpu6"] = model.ComputeModeProhibited
	rep.Collective = nil
	if err := e.RunCollective(t.Context(), &rep, req); err == nil || p.rounds != 1 || rep.Collective != nil {
		t.Fatalf("unpaired run: error=%v rounds=%d", err, p.rounds)
	}
}

func TestCollectiveFailure(t *testing.T) {
	p := &failingCollective{}
	e := quietEngine(config.Defaults(), topology.Fig2(), p)
	e.OneShot = true
	req := RunRequest{Mode: model.ModeIdle, HostIdle: true}
	rep := runWith(t, e, req)
	if err := e.RunCollective(t.Context(), &rep, req); !errors.Is(err, model.ErrNoGDR) || p.releases != 2 || p.rounds != 2 || rep.Collective != nil {
		t.Fatalf("error=%v releases=%d rounds=%d", err, p.releases, p.rounds)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := e.RunCollective(ctx, &rep, req); !errors.Is(err, context.Canceled) || p.rounds != 2 {
		t.Fatalf("canceled stress err=%v rounds=%d", err, p.rounds)
	}
	req.CPULoad = []model.CPULoad{{High: true}}
	if err := e.RunCollective(t.Context(), &rep, req); err == nil || p.rounds != 2 {
		t.Fatal("accepted CPU load")
	}
}

// Exercise every partial 3x3 mesh, including cases where both RNICs are
// left with the same GPU and there is no wide round to take a peer from.
func TestCollectiveSparseMeshes(t *testing.T) {
	g := topology.Fig2()
	g.RNICs = g.RNICs[:3]
	g.Endpoints = g.Endpoints[:3]
	for i := range g.RNICs {
		g.RNICs[i].Socket = 0
	}
	for i := range g.Paths {
		g.Paths[i].Distance = g.Paths[0].Distance
	}
	e := quietEngine(config.Defaults(), g, &flatProber{})
	for mask := 1; mask < 1<<9; mask++ {
		var rows []model.PathMeasurement
		var degree [6]int
		for i, n := range g.RNICs {
			for j, ep := range g.Endpoints {
				if mask&(1<<(i*3+j)) != 0 {
					rows = append(rows, flatMeasurement(n, ep))
					degree[i]++
					degree[3+j]++
				}
			}
		}
		batches, skipped := e.collectivePlan(rows, nil)
		var maxDegree int
		for _, d := range degree {
			maxDegree = max(maxDegree, d)
		}
		// Each path through the busiest device needs one other path.
		wantSkipped := max(0, 2*maxDegree-len(rows))
		if len(skipped) != wantSkipped {
			t.Fatalf("mask %09b: skipped %v, want %d", mask, skipped, wantSkipped)
		}
		seen := map[[2]string]bool{}
		for _, b := range batches {
			if len(b.targets) < 2 {
				t.Fatal("unpaired batch")
			}
			nics, gpus := map[string]bool{}, map[string]bool{}
			for i, p := range b.targets {
				k := [2]string{p.RNIC.ID, p.Endpoint.ID}
				if seen[k] || nics[k[0]] || gpus[k[1]] || b.solo[i].RNIC != k[0] || b.solo[i].Endpoint != k[1] {
					t.Fatalf("mask %09b: duplicate or mismatched target %+v", mask, b)
				}
				seen[k], nics[k[0]], gpus[k[1]] = true, true, true
			}
		}
		if len(seen)+len(skipped) != len(rows) {
			t.Fatalf("mask %09b: missing path", mask)
		}
	}
}
