package analyzer

import (
	"fmt"

	"github.com/yuuki/hostping/internal/model"
)

// diagnoseBusyEqualRNIC is NSDI'23 §4.3: on a PFC/drop-triggered host, sibling
// classification leaves an equally-throttled RNIC entirely uncertain. If
// tomography found no abnormal hop, the RNIC PCIe link may still be the bottleneck.
func diagnoseBusyEqualRNIC(in Input, paths []model.PathMeasurement, st map[string]model.LinkState, already []model.RootCause) []model.RootCause {
	if in.Mode != model.ModeBusy {
		return nil
	}
	if anyLinkAbnormal(st) {
		return nil
	}
	pm := pathMap(paths)
	var out []model.RootCause
	for _, n := range in.Graph.RNICs {
		if !in.BusyRNICs[n.ID] {
			continue
		}
		if hasCauseFor(already, "", n.ID, "") {
			continue
		}
		aff := in.Graph.AffinitiveEndpoints(n.ID)
		if len(aff) == 0 {
			continue
		}
		// Do not re-apply the idle bandwidth baseline (banned for loaded RNICs).
		// Only util, negotiated PCIe, or device-config hints may name a cause.
		if !allAffinitivePresentUncertain(aff, n.ID, pm) {
			continue
		}
		pcieID := model.PCIeLinkID(n.ID)
		ls := st[pcieID]
		cfg := in.PCIe[n.ID]
		switch {
		case utilAtLeast(ls, in.Cfg.UtilHigh):
			out = append(out, model.RootCause{
				Code: model.CauseOverloadedRNICPCIe, Summary: "RNIC PCIe link overloaded (loopback contention)",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceHigh,
				Evidence: fmt.Sprintf("busy equal-throttle fallback; %s", utilEvidence(ls)),
			})
		case in.RNICHints[n.ID] == model.HintTxWindow:
			out = append(out, model.RootCause{
				Code: model.CauseRNICTxWindow, Summary: "RNIC Tx window too small",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceHigh,
				Evidence: "busy equal-throttle fallback with Tx window configuration",
			})
		case in.RNICHints[n.ID] == model.HintSlowStart:
			out = append(out, model.RootCause{
				Code: model.CauseRNICSlowStart, Summary: "RNIC-wide bandwidth cap (slow start)",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceMedium,
				Evidence: "busy equal-throttle fallback with slow-start configuration",
			})
		case rnicPCIeDegraded(cfg, n.LineRate):
			out = append(out, model.RootCause{
				Code: model.CauseRNICPCIeFailure, Summary: "RNIC PCIe link failed or down-trained",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceHigh,
				Evidence: fmt.Sprintf("busy equal-throttle fallback; PCIe %s trained below its maximum", pcieEvidence(cfg)),
			})
		}
	}
	return out
}

// allAffinitivePresentUncertain reports whether the RNIC has a measured
// affinitive path and none of them is abnormal.
func allAffinitivePresentUncertain(aff []model.Endpoint, rnic string, pm map[string]model.PathMeasurement) bool {
	eps, abnormal := measuredAffinitive(aff, rnic, pm)
	return len(eps) > 0 && abnormal == 0
}

func anyLinkAbnormal(st map[string]model.LinkState) bool {
	for _, ls := range st {
		if ls.Status == model.LinkAbnormal {
			return true
		}
	}
	return false
}
