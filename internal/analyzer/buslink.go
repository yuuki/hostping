package analyzer

import (
	"fmt"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// flapping reports NSDI'23 §4.3 flapping: the link is gray in this run and has
// been gray in at least window consecutive loopback tests. A streak carried
// over from earlier runs is not enough on its own; a run that did not see the
// link gray has no evidence that it is flapping now.
func flapping(ls model.LinkState, gray map[string]int, window int) bool {
	return ls.Status == model.LinkGray && gray[ls.ID] >= window
}

// busLinkRule is how one kind of bus link between NUMA nodes or memory
// channels is diagnosed: flapping (NSDI'23 §4.3) names its own cause; an
// abnormal link whose utilization is at or above UtilHigh is overloaded,
// where the kind has an overload cause; any other abnormal link failed.
type busLinkRule struct {
	kind string
	// flapCode / flapSummary name the flapping cause.
	flapCode, flapSummary string
	// overloadCode / overloadSummary name the overload cause. An empty
	// overloadCode means no source reads this kind's utilization, so an
	// abnormal link is never explained as load.
	overloadCode, overloadSummary string
	// failCode / failSummary name the failure cause; failEvidence renders
	// its evidence from the link state.
	failCode, failSummary string
	failEvidence          func(ls model.LinkState) string
}

// busLinkRules are applied in this order: memory channels, then the
// inter-socket bus, then the package mesh. Only upi.* links ever carry the
// UPI causes; a fault localized to the package mesh of a sub-NUMA-clustered
// host is reported as snc_mesh_failure instead, judged by the upi_failure
// rules.
var busLinkRules = []busLinkRule{
	{
		kind:            model.LinkKindMemory,
		flapCode:        model.CauseMemoryChannelFlapping,
		flapSummary:     "memory channel flapping",
		overloadCode:    model.CauseOverloadedMemory,
		overloadSummary: "memory channel overloaded",
		failCode:        model.CauseMemoryChannelFailure,
		failSummary:     "memory channel failed",
		failEvidence: func(ls model.LinkState) string {
			return fmt.Sprintf("abnormal_cnt=%d %s", ls.AbnormalCount, utilEvidence(ls))
		},
	},
	{
		kind:            model.LinkKindUPI,
		flapCode:        model.CauseUPIFailure,
		flapSummary:     "inter-socket bus flapping",
		overloadCode:    model.CauseOverloadedUPI,
		overloadSummary: "inter-socket bus overloaded",
		failCode:        model.CauseUPIFailure,
		failSummary:     "inter-socket bus (UPI/xGMI) failed",
		failEvidence: func(ls model.LinkState) string {
			return fmt.Sprintf("status=%s abnormal_cnt=%d", ls.Status, ls.AbnormalCount)
		},
	},
	{
		// The fabric between two NUMA nodes of one package (sub-NUMA
		// clustering). No source reads its utilization.
		kind:        model.LinkKindSNCMesh,
		flapCode:    model.CauseSNCMeshFailure,
		flapSummary: "intra-package mesh between NUMA nodes flapping",
		failCode:    model.CauseSNCMeshFailure,
		failSummary: "intra-package mesh between NUMA nodes (sub-NUMA clustering) failed",
		failEvidence: func(ls model.LinkState) string {
			return fmt.Sprintf("status=%s abnormal_cnt=%d %s", ls.Status, ls.AbnormalCount, utilEvidence(ls))
		},
	},
}

// diagnoseBusLinks applies busLinkRules, one kind at a time and each kind's
// links in g.Links order.
func diagnoseBusLinks(g topology.Graph, st map[string]model.LinkState, gray map[string]int, cfg config.Config) []model.RootCause {
	var out []model.RootCause
	for _, r := range busLinkRules {
		for _, l := range g.LinksByKind(r.kind) {
			ls := st[l.ID]
			if flapping(ls, gray, cfg.FlapWindow) {
				out = append(out, model.RootCause{
					Code: r.flapCode, Summary: r.flapSummary,
					Links: []string{l.ID}, Confidence: model.ConfidenceHigh,
					Evidence: fmt.Sprintf("gray in %d consecutive loopback tests", gray[l.ID]),
				})
				continue
			}
			// NSDI'23 §4.3 / ToN'24 §IV-C: utilization only explains a link
			// that tomography already found abnormal; a busy but healthy bus
			// is no cause.
			if ls.Status != model.LinkAbnormal {
				continue
			}
			if r.overloadCode != "" && utilAtLeast(ls, cfg.UtilHigh) {
				out = append(out, model.RootCause{
					Code: r.overloadCode, Summary: r.overloadSummary,
					Links: []string{l.ID}, Confidence: model.ConfidenceHigh,
					Evidence: fmt.Sprintf("abnormal_cnt=%d %s", ls.AbnormalCount, utilEvidence(ls)),
				})
				continue
			}
			out = append(out, model.RootCause{
				Code: r.failCode, Summary: r.failSummary,
				Links: []string{l.ID}, Confidence: model.ConfidenceHigh,
				Evidence: r.failEvidence(ls),
			})
		}
	}
	return out
}
