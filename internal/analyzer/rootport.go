package analyzer

import (
	"fmt"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

func diagnoseRootPorts(g topology.Graph, paths []model.PathMeasurement, st map[string]model.LinkState) []model.RootCause {
	pm := pathMap(paths)
	localHealthy := localGPUsHealthyByRNIC(g, pm)
	var out []model.RootCause
	for _, l := range g.LinksByKind(model.LinkKindRootPort) {
		// Gray sibling RPs are Algorithm 1 conflicts, not isolated #5 faults.
		if st[l.ID].Status != model.LinkAbnormal {
			continue
		}
		ev, ok := rootPortEvidence(g, pm, st, localHealthy, l)
		if !ok {
			continue
		}
		out = append(out, model.RootCause{
			Code: model.CauseCPURootPortFailure, Summary: "CPU root port bandwidth degraded for transit traffic",
			Links: []string{l.ID}, Confidence: model.ConfidenceHigh,
			Evidence: ev,
		})
	}
	return out
}

// rootPortEvidence decides #5 for l, an abnormal root port, and renders its
// evidence: an isolated RP with healthy P2P under it, where either a healthy
// dest GPU fails in transit or memory on the socket is still normal.
func rootPortEvidence(g topology.Graph, pm map[string]model.PathMeasurement, st map[string]model.LinkState, localHealthy map[string]bool, l model.Link) (string, bool) {
	if !rootPortP2PHealthy(g, localHealthy, l.ID) {
		return "", false
	}
	if trans := crossRootGPUTransit(g, pm, localHealthy, l.ID); len(trans) > 0 {
		return fmt.Sprintf("P2P under %s is healthy; cross-root GPU paths fail (%s)", l.ID, joinLimited(trans, 4)), true
	}
	if socketMemoryAbnormal(g, st, l.Socket) {
		return "", false
	}
	// Fired on the memory branch: no cross-root GPU path is the evidence, the
	// abnormal paths through the root port are.
	failing := abnormalPathsThrough(g, pm, l.ID)
	return fmt.Sprintf("P2P under %s is healthy and no memory link on socket %d is abnormal; paths through it fail (%s)", l.ID, l.Socket, joinLimited(failing, 4)), true
}

// rootPortP2PHealthy reports whether every RNIC under root port rp reads its
// local GPUs healthy.
func rootPortP2PHealthy(g topology.Graph, localHealthy map[string]bool, rp string) bool {
	for _, n := range g.RNICs {
		if n.RootPort == rp && !localHealthy[n.ID] {
			return false
		}
	}
	return true
}

// socketMemoryAbnormal reports whether a memory link on socket is abnormal.
func socketMemoryAbnormal(g topology.Graph, st map[string]model.LinkState, socket int) bool {
	for _, ml := range g.LinksByKind(model.LinkKindMemory) {
		if ml.Socket == socket && st[ml.ID].Status == model.LinkAbnormal {
			return true
		}
	}
	return false
}

// crossRootGPUTransit lists, in g.Paths order, the paths through root port rp
// that fail in transit (crossRootGPUFails).
func crossRootGPUTransit(g topology.Graph, pm map[string]model.PathMeasurement, localHealthy map[string]bool, rp string) []string {
	var trans []string
	for _, p := range g.Paths {
		if p.ContainsLink(rp) && crossRootGPUFails(g, pm, localHealthy, p) {
			trans = append(trans, pathKey(p.RNIC, p.Endpoint))
		}
	}
	return trans
}

// crossRootGPUFails reports whether p reaches a GPU under another root port
// than its RNIC's and is abnormal, while both ends are healthy on their own:
// the RNIC reads its local GPUs healthy and the GPU's affinitive path is
// normal.
func crossRootGPUFails(g topology.Graph, pm map[string]model.PathMeasurement, localHealthy map[string]bool, p model.Path) bool {
	n, okN := g.RNIC(p.RNIC)
	e, okE := g.Endpoint(p.Endpoint)
	if !okN || !okE || e.Kind != model.EndpointGPU {
		return false
	}
	if e.RootPort == n.RootPort || !localHealthy[p.RNIC] {
		return false
	}
	aff := affinitiveRNIC(g, e)
	am, okAff := pm[pathKey(aff, e.ID)]
	if aff == "" || !okAff || am.Status != model.PathNormal {
		return false
	}
	m, ok := pm[pathKey(p.RNIC, p.Endpoint)]
	return ok && m.Status == model.PathAbnormal
}

// abnormalPathsThrough lists, in g.Paths order, the abnormal paths through
// link id.
func abnormalPathsThrough(g topology.Graph, pm map[string]model.PathMeasurement, id string) []string {
	var failing []string
	for _, p := range g.Paths {
		if !p.ContainsLink(id) {
			continue
		}
		if m, ok := pm[pathKey(p.RNIC, p.Endpoint)]; ok && m.Status == model.PathAbnormal {
			failing = append(failing, pathKey(p.RNIC, p.Endpoint))
		}
	}
	return failing
}

// localGPUsHealthyByRNIC is rnicLocalGPUsHealthy decided once per RNIC ID
// (the first RNIC of that ID, as g.RNIC resolves it): it reads only the RNIC
// and the paths, so diagnoseRootPorts need not decide it once per path.
func localGPUsHealthyByRNIC(g topology.Graph, pm map[string]model.PathMeasurement) map[string]bool {
	out := map[string]bool{}
	for _, n := range g.RNICs {
		if _, ok := out[n.ID]; !ok {
			out[n.ID] = rnicLocalGPUsHealthy(g, n, pm)
		}
	}
	return out
}

func rnicLocalGPUsHealthy(g topology.Graph, n model.RNIC, pm map[string]model.PathMeasurement) bool {
	for _, e := range g.Endpoints {
		if e.Kind != model.EndpointGPU || e.RootPort != n.RootPort {
			continue
		}
		m, ok := pm[pathKey(n.ID, e.ID)]
		if !ok || m.Status != model.PathNormal {
			return false
		}
	}
	return true
}
