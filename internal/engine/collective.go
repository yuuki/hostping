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
		var rounds []collectiveBatch
		for len(pending[k]) > 0 {
			rounds = append(rounds, e.nextCollectiveBatch(pending[k]))
		}
		// Preserve the root-balanced plan whenever it covers every path.
		if slices.ContainsFunc(rounds, func(r collectiveBatch) bool { return len(r.solo) == 1 }) {
			rounds = compactRounds(rounds)
		}
		for i := range rounds {
			batch := &rounds[i]
			if len(batch.solo) == 1 && !batch.findPeer(rounds) {
				skip(batch.solo[0], "no concurrent peer")
			}
		}
		for _, batch := range rounds {
			if len(batch.solo) >= 2 {
				batches = append(batches, batch)
			}
		}
	}
	return batches, skipped
}

// RNICs and GPUs form a bipartite graph. A device on d paths needs
// at least d rounds. Memory nodes can accept any number of RNICs.
// Fold excess rounds into the maximum degree before splitting wide
// rounds. Otherwise two RNICs left with the same GPU can both be lost.
func compactRounds(rounds []collectiveBatch) []collectiveBatch {
	nics, gpus := map[string]int{}, map[string]int{}
	var d int
	for _, r := range rounds {
		for _, t := range r.targets {
			nics[t.RNIC.ID]++
			d = max(d, nics[t.RNIC.ID])
			if t.Endpoint.Kind == model.EndpointGPU {
				gpus[t.Endpoint.ID]++
				d = max(d, gpus[t.Endpoint.ID])
			}
		}
	}
	for _, r := range rounds[d:] {
		for i, t := range r.targets {
			insertPath(rounds[:d], t, r.solo[i])
		}
	}
	return rounds[:d]
}

// Both ends have a free round since their degree before insertion is
// less than d. If the rounds differ, follow the alternating path from
// the RNIC, exchanging its two round assignments. It ends before reaching
// the new GPU: the only possible incoming edge there has the wrong parity.
func insertPath(rounds []collectiveBatch, t model.LoopbackTarget, m model.PathMeasurement) {
	var a, b *collectiveBatch
	for i := range rounds {
		r := &rounds[i]
		if r.conflict(t, true) < 0 {
			a = r
		}
		if r.conflict(t, false) < 0 {
			b = r
		}
		if a == r && b == r {
			break
		}
	}
	for nic := true; ; nic = !nic {
		i := b.conflict(t, nic)
		if i < 0 {
			b.targets = append(b.targets, t)
			b.solo = append(b.solo, m)
			return
		}
		b.targets[i], t = t, b.targets[i]
		b.solo[i], m = m, b.solo[i]
		a, b = b, a
	}
}

func (b collectiveBatch) conflict(t model.LoopbackTarget, nic bool) int {
	for i, other := range b.targets {
		if nic && t.RNIC.ID == other.RNIC.ID || !nic && t.Endpoint.Kind == model.EndpointGPU && t.Endpoint.ID == other.Endpoint.ID {
			return i
		}
	}
	return -1
}

// A greedy full round can strand the last path to a GPU. Move one
// compatible stream from a wide round of this class, preserving at least
// two independent RNICs on each side. At most two streams in a round
// conflict with the singleton (its RNIC and its GPU).
func (b *collectiveBatch) findPeer(rounds []collectiveBatch) bool {
	donor := -1
	for i := range rounds {
		if len(rounds[i].targets) > 2 && (donor < 0 || len(rounds[i].targets) > len(rounds[donor].targets)) {
			donor = i
		}
	}
	if donor < 0 {
		return false
	}
	d := &rounds[donor]
	lone := b.targets[0]
	for i, t := range d.targets {
		if t.RNIC.ID == lone.RNIC.ID || (t.Endpoint.Kind == model.EndpointGPU && t.Endpoint.ID == lone.Endpoint.ID) {
			continue
		}
		b.solo = append(b.solo, d.solo[i])
		b.targets = append(b.targets, t)
		d.solo = slices.Delete(d.solo, i, i+1)
		d.targets = slices.Delete(d.targets, i, i+1)
		return true
	}
	return false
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
