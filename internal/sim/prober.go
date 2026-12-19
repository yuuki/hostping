package sim

import (
	"context"
	"fmt"

	"github.com/yuuki/hostping/internal/model"
)

// Prober uses the paper Eq.1 world. It is the engine's prober (engine.Prober)
// over a World, for tests and the simulated agent.
type Prober struct{ World *World }

func (p Prober) Loopback(_ context.Context, rnic model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	return p.World.Loopback(rnic.ID, ep.ID, small, large)
}

func (p Prober) Mutual(_ context.Context, src, dst model.RNIC) (model.MutualMeasurement, error) {
	return p.World.Mutual(src.ID, dst.ID), nil
}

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
