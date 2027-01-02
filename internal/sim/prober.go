package sim

import (
	"context"
	"fmt"

	"github.com/yuuki/hostping/internal/model"
)

// Prober answers the engine's probes (engine.Prober) from a World, by the
// paper's Eq.1. It is the prober of --sim and of the tests, and opens no
// device.
type Prober struct {
	World *World
	// MutualIters is the round trips of one mutual burst (--mutual-iters);
	// 0 means 64.
	MutualIters uint32
}

func (p Prober) Loopback(ctx context.Context, rnic model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	if err := ctx.Err(); err != nil {
		return model.PathMeasurement{}, err
	}
	return p.World.Loopback(rnic.ID, ep.ID, small, large)
}

func (p Prober) Mutual(ctx context.Context, src, dst model.RNIC) (model.MutualMeasurement, error) {
	if err := ctx.Err(); err != nil {
		return model.MutualMeasurement{}, err
	}
	iters := p.MutualIters
	if iters == 0 {
		iters = defaultMutualIters
	}
	return p.World.MutualBurst(src.ID, dst.ID, iters), nil
}

// Collective models all paths under the same load. A contention fault halves
// bandwidth and adds 1 us only while the other RNICs are active.
func (p Prober) Collective(ctx context.Context, targets []model.LoopbackTarget, small, large uint32) ([]model.PathMeasurement, error) {
	if err := model.CheckCollectiveSize(len(targets)); err != nil {
		return nil, err
	}
	var rows []model.PathMeasurement
	for _, t := range targets {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		path, ok := p.World.Graph.Path(t.RNIC.ID, t.Endpoint.ID)
		if !ok {
			return nil, fmt.Errorf("no path %s -> %s", t.RNIC.ID, t.Endpoint.ID)
		}
		bw, lat := p.World.CollectiveValues(path)
		rows = append(rows, p.World.measure(path, small, large, bw, lat))
	}
	return rows, nil
}
