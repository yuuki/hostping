package engine

import (
	"context"
	"fmt"
	"slices"
	"time"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/model"
)

// A collectiveProber synchronizes the timed WRITEs after setup and returns
// one row per target in order, or an error for the entire round.
type collectiveProber interface {
	Collective(ctx context.Context, targets []model.LoopbackTarget, small, large uint32) ([]model.PathMeasurement, error)
}

// RunCollective adds maintenance measurements to a completed solo report.
// The second idle poll supplies the current compute modes, which can have
// changed during the sweep. Only paths that answered solo are eligible.
func (e *Engine) RunCollective(ctx context.Context, rep *model.Report, req RunRequest) error {
	if !e.OneShot || !rep.HostIdle || rep.Mode != model.ModeIdle || !req.HostIdle || req.Mode != model.ModeIdle ||
		len(model.CPUBusySockets(rep.CPULoad)) != 0 || len(model.CPUBusySockets(req.CPULoad)) != 0 {
		return fmt.Errorf("collective stress requires an idle one-shot run")
	}
	p, ok := e.Prober.(collectiveProber)
	if !ok {
		return fmt.Errorf("prober does not support synchronized loopbacks")
	}
	if r, ok := e.Prober.(GPUReleaser); ok {
		defer r.ReleaseGPU()
	}
	batches, skipped := e.collectivePlan(rep.Paths, req.GPUComputeMode)
	if len(batches) == 0 {
		return fmt.Errorf("collective stress needs at least two RNICs with usable solo paths at the same distance")
	}
	summary := &model.CollectiveSummary{Skipped: skipped}
	var causes []model.RootCause
	for _, batch := range batches {
		if err := ctx.Err(); err != nil {
			return err
		}
		ms, err := p.Collective(ctx, batch.targets, e.Cfg.SmallMsgBytes, e.Cfg.LargeMsgBytes)
		if err != nil {
			return err
		}
		round, findings, err := analyzer.CollectiveRound(e.Graph, e.Cfg, batch.solo, ms)
		if err != nil {
			return err
		}
		summary.Rounds = append(summary.Rounds, round)
		causes = append(causes, findings...)
	}
	rep.Collective = summary
	rep.Causes = append(rep.Causes, causes...)
	rep.Elapsed = time.Since(rep.Started)
	rep.ElapsedNs = rep.Elapsed.Nanoseconds()
	return nil
}

type collectiveBatch struct {
	solo    []model.PathMeasurement
	targets []model.LoopbackTarget
}

// Each round uses one stream per RNIC and at most one per GPU. Multiple
// RNICs may exercise the same memory node. Keep inter-socket remote memory
// separate from remote memory on the same package under SNC.
func (e *Engine) collectivePlan(rows []model.PathMeasurement, modes map[string]string) ([]collectiveBatch, []model.CollectiveSkip) {
	type class struct {
		distance    model.Distance
		crossSocket bool
	}
	var order []class
	pending := map[class]map[string][]collectiveCandidate{}
	var skipped []model.CollectiveSkip
	skip := func(m model.PathMeasurement, why string) {
		skipped = append(skipped, model.CollectiveSkip{RNIC: m.RNIC, Endpoint: m.Endpoint, Reason: why})
	}
	for _, m := range rows {
		path, ok := e.Graph.Path(m.RNIC, m.Endpoint)
		n, foundRNIC := e.Graph.RNIC(m.RNIC)
		ep, foundEP := e.Graph.Endpoint(m.Endpoint)
		modeErr := computeModeSkip(ep, modes)
		switch {
		case !ok || !foundRNIC || !foundEP || path.Distance.Key() == "":
			skip(m, "unknown route")
		case m.BandwidthBPS == 0 || m.SmallLatNsP50 == 0:
			skip(m, "unusable solo reading")
		case modeErr != nil:
			skip(m, modeErr.Error())
		default:
			k := class{path.Distance, n.Socket != ep.Socket}
			if pending[k] == nil {
				order = append(order, k)
				pending[k] = map[string][]collectiveCandidate{}
			}
			pending[k][n.ID] = append(pending[k][n.ID], collectiveCandidate{m, ep})
		}
	}
	var batches []collectiveBatch
	for _, k := range order {
		for len(pending[k]) > 0 {
			batch := e.nextCollectiveBatch(pending[k])
			if len(batch.solo) < 2 {
				skip(batch.solo[0], "no concurrent peer")
			} else {
				batches = append(batches, batch)
			}
		}
	}
	return batches, skipped
}

type collectiveCandidate struct {
	solo model.PathMeasurement
	ep   model.Endpoint
}

func (c collectiveCandidate) destination() string {
	if c.ep.Kind == model.EndpointGPU {
		return c.ep.RootPort
	}
	return c.ep.ID
}

// Prefer a different destination root (or memory node) when possible.
// Filling the first root's GPUs before moving on to the next would itself
// create an imbalance on a symmetric machine.
func (e *Engine) nextCollectiveBatch(pending map[string][]collectiveCandidate) collectiveBatch {
	var batch collectiveBatch
	usedGPU := map[string]bool{}
	load := map[string]int{}
	for _, n := range e.Graph.RNICs {
		choices := pending[n.ID]
		best := -1
		for i, c := range choices {
			if usedGPU[c.ep.ID] {
				continue
			}
			if best < 0 || load[c.destination()] < load[choices[best].destination()] {
				best = i
			}
		}
		if best < 0 {
			continue
		}
		c := choices[best]
		load[c.destination()]++
		usedGPU[c.ep.ID] = c.ep.Kind == model.EndpointGPU
		batch.targets = append(batch.targets, model.LoopbackTarget{RNIC: n, Endpoint: c.ep})
		batch.solo = append(batch.solo, c.solo)
		if len(choices) == 1 {
			delete(pending, n.ID)
		} else {
			pending[n.ID] = slices.Delete(choices, best, best+1)
		}
	}
	return batch
}
