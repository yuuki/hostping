package analyzer

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"github.com/yuuki/hostping/internal/baseline"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// Input is one analyzer pass.
type Input struct {
	Graph        topology.Graph
	Cfg          config.Config
	Mode         model.RunMode
	BusyRNICs    map[string]bool
	Measurements []model.PathMeasurement
	Mutual       []model.MutualMeasurement
	Util         map[string]float64
	PCIe         map[string]model.PCIeConfig // keyed by RNIC or GPU id
	DropDelta    map[string]model.RNICDrops  // hardware discard/OOB deltas; not RC loss
	// RNICHints maps rnic id → slow_start | tx_window from device config.
	RNICHints map[string]string
	// GrayHits counts consecutive gray markings per link (flapping, §4.3).
	GrayHits map[string]int
	// SlowMRHits counts, per GPU endpoint, the consecutive idle runs whose
	// registration time crossed the gpu_mr_registration_slow threshold.
	SlowMRHits map[string]int
	// LatencyHits counts, per path keyed "rnic->endpoint", the consecutive
	// idle runs that read the path latency-abnormal against its siblings
	// (latencyStreaks).
	LatencyHits map[string]int
	// OneShot marks a run with no streaks carried from earlier runs and none
	// kept for later ones (hostpingctl diagnose, hostping --once). A sibling
	// latency verdict cannot persist across runs there, so the paired
	// recheck's confirmation stands in for the second run (diagnoseLatency).
	OneShot bool
	// Bases is a user overlay only. Zero BandwidthBPS / LatencyNs means unset.
	// Each RNIC takes the section for its Fig.4 table, or the top level.
	// Do not pass baseline.Defaults; ForRNIC scales Fig.4 then Apply.
	Bases baseline.Overlay
	// LatencyRecheck is the engine's paired re-measurement of the paths
	// PlanLatencyRecheck returned, keyed by "rnic->endpoint" and decided by
	// JudgeLatencyRecheck. A path in it whose sibling verdict was not
	// confirmed is latency-normal (LatencyRecheckCleared); it changes nothing
	// else. Nil means no recheck ran.
	LatencyRecheck map[string]model.LatencyRecheck
	// LatencyRecheckSkipped names, keyed by "rnic->endpoint", the candidates
	// PlanLatencyRecheck left out (LatencyRecheckSelection.Capped) and why. A
	// path in it still abnormal against its siblings after the recheck and
	// the locality shift is marked LatencyRecheckSkipped: it holds its
	// latency streak and is not reported in this run.
	LatencyRecheckSkipped map[string]model.LatencyRecheckSkip
	// BusyRecheck is the engine's paired re-read of the paths PlanBusyRecheck
	// returned, keyed by "rnic->endpoint" and decided by JudgeBusyRecheck. A
	// path in it whose busy sibling verdict was not confirmed is uncertain
	// with rnic_busy before Algorithm 1 and the diagnoses read it. Nil means
	// no recheck ran.
	BusyRecheck map[string]model.BusyRecheck
	// BWRecheck is the engine's paired re-read of the groups PlanBWRecheck
	// returned, keyed by BWRecheckPlan.Group and decided by JudgeBWRecheck.
	// Every path of a group that the recheck did not confirm is normal (or
	// uncertain where a baseline alone does not prove health) or uncertain
	// with host_shift before Algorithm 1 and the diagnoses read it. Nil means
	// no recheck ran.
	BWRecheck map[string]model.BandwidthRecheck
	// CPUBusySockets is the set of CPU packages whose CPU load was at or
	// above --cpu-busy-high when the run started (model.CPUBusySockets). An
	// abnormal path through one of them is uncertain with cpu_busy before
	// Algorithm 1 and the diagnoses read it. Nil means no package was loaded,
	// or the load was not read.
	CPUBusySockets map[int]bool
	// PCIeLinks is the passive findings on PCIe links that stood when the
	// run started (model.PCIePassive.Findings). The proven ones are reported
	// as pcie_link_errors (diagnoseLinkErrors); they change no path or link
	// status and no other cause. Nil means none, or no passive reading.
	PCIeLinks []model.PCIeLinkFinding
}

// Result is tomography + root-cause output.
type Result struct {
	Paths    []model.PathMeasurement
	Links    []model.LinkState
	Causes   []model.RootCause
	GrayHits map[string]int
	// SlowMRHits is Input.SlowMRHits updated by this run.
	SlowMRHits map[string]int
	// LatencyHits is Input.LatencyHits updated by this run.
	LatencyHits map[string]int
}

func Analyze(in Input) Result {
	r := in.run()
	// Every pass below judges the same paths, so their classes are resolved
	// once.
	classes := r.pathClasses(in.Measurements)
	paths := r.classifyPaths(in.Measurements, classes)
	// Applied before anything reads the bandwidth verdicts, so the links,
	// gray streaks and causes all see the confirmed ones only. The two touch
	// disjoint paths: idle-judged ones, and those of a loaded RNIC.
	paths = r.applyBWRecheck(paths, classes, in.BWRecheck)
	paths = r.applyBusyRecheck(paths, in.BusyRecheck)
	// After both rechecks, which confirm a drop that a constant CPU load
	// causes, and before anything reads the bandwidth verdicts.
	paths = applyCPUBusy(in.Graph, paths, in.CPUBusySockets)
	// Latency is judged on its own and never reaches Algorithm 1 (latency.go).
	// The order is the sweep verdict, the paired recheck, the locality shift,
	// the cap marks, then the streaks. PlanLatencyRecheck pre-applied the
	// locality shift to the sweep verdicts only to keep paths it clears off
	// the cap; it clears them again here, after the recheck.
	paths = r.classifyLatency(paths, classes)
	paths = applyLatencyRecheck(paths, in.LatencyRecheck)
	paths = r.applyLocalityShift(paths, classes)
	paths = markLatencyRecheckSkipped(paths, in.LatencyRecheckSkipped)
	paths = applyCPUBusyLatency(in.Graph, paths, in.CPUBusySockets)
	latHits := latencyStreaks(in, paths)
	links := DetectAbnormalLinks(in.Graph, paths, in.Mode, in.BusyRNICs)
	for i := range links {
		if u, ok := in.Util[links[i].ID]; ok {
			links[i].Utilization = &u
		}
	}

	// NSDI'23 §4.3: a link gray in FlapWindow consecutive loopback tests is
	// flapping. A tested link that is not gray this run — normal, abnormal, or
	// crossed by an abnormal path that could not isolate it — breaks the streak.
	// A link no decided path reached was not tested at all (for example, it sits
	// outside a loaded RNIC's reduced busy probe set), so its streak carries over.
	gray := map[string]int{}
	for k, v := range in.GrayHits {
		gray[k] = v
	}
	for _, l := range links {
		switch {
		case l.Status == model.LinkGray:
			gray[l.ID]++
		case l.Tested:
			delete(gray, l.ID)
		}
	}

	causes := diagnose(in, paths, links, gray)
	causes = append(causes, diagnoseMutual(in)...)
	mrCauses, mrHits := diagnoseSlowMR(in)
	causes = append(causes, mrCauses...)
	causes = suppressOverlaps(causes, in.Graph)
	causes = append(causes, diagnosePCIeDownTrain(in, paths, causes)...)
	causes = append(causes, diagnoseLatency(in.Graph, paths, causes, in.Cfg.AbnormalTh, in.OneShot)...)
	// Last, so the passive evidence is read by none of the rules above.
	causes = append(causes, diagnoseLinkErrors(in, causes)...)
	slices.SortStableFunc(causes, compareCauses)

	return Result{Paths: paths, Links: links, Causes: causes, GrayHits: gray, SlowMRHits: mrHits, LatencyHits: latHits}
}

// confidenceRank orders confidences high, medium, low for the report.
var confidenceRank = map[model.Confidence]int{model.ConfidenceHigh: 0, model.ConfidenceMedium: 1, model.ConfidenceLow: 2}

// causeKey is a cause's identity: its code and the RNICs, links and endpoints
// it names, in that order. Two causes with one key say the same thing about
// the same subject (dedupeCauses keeps the first), and the key breaks ties in
// the report order so that never depends on map iteration.
func causeKey(c model.RootCause) string {
	return c.Code + "\x00" +
		strings.Join(c.RNICs, ",") + "\x00" +
		strings.Join(c.Links, ",") + "\x00" +
		strings.Join(c.Endpoints, ",")
}

// compareCauses is the report order: confidence rank, then code, then the
// cause's identity (causeKey).
func compareCauses(a, b model.RootCause) int {
	if ra, rb := confidenceRank[a.Confidence], confidenceRank[b.Confidence]; ra != rb {
		return cmp.Compare(ra, rb)
	}
	if a.Code != b.Code {
		return cmp.Compare(a.Code, b.Code)
	}
	return cmp.Compare(causeKey(a), causeKey(b))
}

func diagnoseMisconfig(in Input, paths []model.PathMeasurement) []model.RootCause {
	pm := pathMap(paths)
	g := in.Graph
	var out []model.RootCause
	acsHits := 0
	var acsEps []string
	atsByRNIC := map[string][]string{}
	for _, n := range g.RNICs {
		for _, e := range g.AffinitiveEndpoints(n.ID) {
			if e.Kind != model.EndpointGPU {
				continue
			}
			m, ok := pm[pathKey(n.ID, e.ID)]
			if !ok || m.Status != model.PathAbnormal {
				continue
			}
			if !affinitiveLatencyHigh(in, n, m) {
				continue
			}
			rpc := in.PCIe[n.ID]
			if acsEnabledOnPath(in.PCIe, n, e) {
				acsHits++
				acsEps = append(acsEps, e.ID)
				continue
			}
			if rpc.ATSKnown && !rpc.ATSEnabled {
				atsByRNIC[n.ID] = append(atsByRNIC[n.ID], e.ID)
			}
		}
	}
	if acsHits > 0 {
		out = append(out, model.RootCause{
			Code: model.CauseACSEnabled, Summary: "ACS redirects GDR through the CPU root complex",
			Endpoints: unique(acsEps), Confidence: model.ConfidenceHigh,
			Evidence: fmt.Sprintf("%d affinitive GPU paths have high latency with ACS enabled", acsHits),
		})
	}
	for rnic, eps := range atsByRNIC {
		out = append(out, model.RootCause{
			Code: model.CauseATSDisabled, Summary: "ATS disabled; GDR address translation hairpins to the CPU",
			RNICs: []string{rnic}, Endpoints: unique(eps), Confidence: model.ConfidenceHigh,
			Evidence: "same-root-port GPU latency high while ATS is off",
		})
	}
	return out
}

func unique(in []string) []string {
	seen := map[string]struct{}{}
	var out []string
	for _, s := range in {
		if _, ok := seen[s]; ok {
			continue
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	return out
}

// utilAtLeast reports whether the link's utilization was read and is at
// least th. An unknown utilization never explains a link as overloaded.
func utilAtLeast(ls model.LinkState, th float64) bool {
	return ls.Utilization != nil && *ls.Utilization >= th
}

// utilEvidence renders the utilization for diagnosis evidence: "util=0.42",
// or "util=unknown" when no live source read it.
func utilEvidence(ls model.LinkState) string {
	if ls.Utilization == nil {
		return "util=unknown"
	}
	return fmt.Sprintf("util=%.2f", *ls.Utilization)
}

func diagnose(in Input, paths []model.PathMeasurement, links []model.LinkState, gray map[string]int) []model.RootCause {
	st := linkMap(links)
	pm := pathMap(paths)
	g := in.Graph
	var causes []model.RootCause
	causes = append(causes, diagnoseMisconfig(in, paths)...)

	for _, n := range g.RNICs {
		// Every measured affinitive path of the RNIC is abnormal.
		eps, abnormal := measuredAffinitive(g.AffinitiveEndpoints(n.ID), n.ID, pm)
		if len(eps) == 0 || abnormal != len(eps) {
			continue
		}
		pcieID := model.PCIeLinkID(n.ID)
		ls := st[pcieID]
		cfg := in.PCIe[n.ID]
		switch {
		case utilAtLeast(ls, in.Cfg.UtilHigh):
			causes = append(causes, model.RootCause{
				Code: model.CauseOverloadedRNICPCIe, Summary: "RNIC PCIe link overloaded (loopback contention)",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceHigh,
				Evidence: fmt.Sprintf("all affinitive paths abnormal; %s", utilEvidence(ls)),
			})
		case rnicPCIeDegraded(cfg, n.LineRate):
			causes = append(causes, model.RootCause{
				Code: model.CauseRNICPCIeFailure, Summary: "RNIC PCIe link failed or down-trained",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Confidence: model.ConfidenceHigh,
				Evidence: fmt.Sprintf("PCIe %s trained below its maximum; all affinitive endpoints abnormal", pcieEvidence(cfg)),
			})
		case in.RNICHints[n.ID] == model.HintTxWindow:
			causes = append(causes, model.RootCause{
				Code: model.CauseRNICTxWindow, Summary: "RNIC Tx window too small",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Endpoints: eps, Confidence: model.ConfidenceHigh,
				Evidence: "RNIC-wide bandwidth cap with Tx window configuration",
			})
		case in.RNICHints[n.ID] == model.HintSlowStart:
			causes = append(causes, model.RootCause{
				Code: model.CauseRNICSlowStart, Summary: "RNIC-wide bandwidth cap (slow start or small Tx window)",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Endpoints: eps, Confidence: model.ConfidenceMedium,
				Evidence: "device config shows RNIC-wide throttle (slow start); not inferred from equal BWs alone",
			})
		default:
			// The negotiated link is healthy, unknown, at its maximum, or
			// below the line rate with unknown maxima here, so nothing but
			// the equal bandwidth cap points at PCIe. NSDI'23 #9 (slow start)
			// and #10 (Tx window) cap every affinitive path the same way and
			// were first misdiagnosed as this cause; live hosts have no
			// vendor-neutral source for that device config, so the hint cases
			// above never fire there and the throttle cannot be excluded.
			causes = append(causes, model.RootCause{
				Code: model.CauseRNICPCIeFailure, Summary: "RNIC PCIe link likely failed",
				Links: []string{pcieID}, RNICs: []string{n.ID}, Endpoints: eps, Confidence: model.ConfidenceMedium,
				Evidence: "all affinitive paths from this RNIC are abnormal; " + noPCIeEvidence(cfg, n.LineRate) +
					"; an RNIC-wide throttle (slow start / Tx window, NSDI'23 #9/#10) was not ruled out",
			})
		}
	}

	for _, e := range g.Endpoints {
		if e.Kind != model.EndpointGPU {
			continue
		}
		id := model.PCIeLinkID(e.ID)
		ls := st[id]
		if ls.Status != model.LinkAbnormal {
			continue
		}
		affRNIC := affinitiveRNIC(g, e)
		latAbn := false
		if affRNIC != "" {
			if m, ok := pm[pathKey(affRNIC, e.ID)]; ok {
				latAbn = affinitiveLatencyHigh(in, mustRNIC(g, affRNIC), m)
			}
		}
		if latAbn {
			continue // ACS/ATS handled by diagnoseMisconfig
		}
		switch {
		case utilAtLeast(ls, in.Cfg.UtilHigh):
			causes = append(causes, model.RootCause{
				Code: model.CauseGPUPCIeFailure, Summary: "GPU PCIe link overloaded",
				Links: []string{id}, Endpoints: []string{e.ID}, Confidence: model.ConfidenceMedium,
				Evidence: utilEvidence(ls),
			})
		default:
			causes = append(causes, model.RootCause{
				Code: model.CauseGPUPCIeFailure, Summary: "GPU PCIe link failed",
				Links: []string{id}, Endpoints: []string{e.ID}, Confidence: model.ConfidenceHigh,
				Evidence: "GPU PCIe hop abnormal without a matching latency increase",
			})
		}
	}
	causes = append(causes, diagnoseGPUFromSiblings(g, pm, st, in)...)

	causes = append(causes, diagnoseBusLinks(g, st, gray, in.Cfg)...)

	causes = append(causes, diagnoseRootPorts(g, paths, st)...)
	causes = append(causes, diagnoseBusyEqualRNIC(in, paths, st, causes)...)

	if len(causes) == 0 {
		if anyAbnormalPath(paths) {
			causes = append(causes, model.RootCause{
				Code: model.CauseUnknown, Summary: "abnormal paths without a unique hop",
				Confidence: model.ConfidenceLow, Evidence: "tomography left only gray/uncertain links",
			})
		}
	}
	return dedupeCauses(causes)
}

// diagnoseGPUFromSiblings catches a GPU PCIe fault when Algorithm 1 cannot
// isolate the hop: a busy RNIC never paints its own PCIe Normal, so |U|>1.
// Sibling affinitive paths that are not Abnormal still name the GPU.
func diagnoseGPUFromSiblings(g topology.Graph, pm map[string]model.PathMeasurement, st map[string]model.LinkState, in Input) []model.RootCause {
	var out []model.RootCause
	for _, e := range g.Endpoints {
		if e.Kind != model.EndpointGPU {
			continue
		}
		id := model.PCIeLinkID(e.ID)
		if st[id].Status == model.LinkAbnormal {
			continue
		}
		aff := affinitiveRNIC(g, e)
		if aff == "" {
			continue
		}
		m, ok := pm[pathKey(aff, e.ID)]
		if !ok || m.Status != model.PathAbnormal {
			continue
		}
		if affinitiveLatencyHigh(in, mustRNIC(g, aff), m) {
			continue
		}
		siblingOK := false
		for _, sib := range g.AffinitiveEndpoints(aff) {
			if sib.ID == e.ID {
				continue
			}
			sm, ok := pm[pathKey(aff, sib.ID)]
			if ok && sm.Status != model.PathAbnormal {
				siblingOK = true
				break
			}
		}
		if !siblingOK {
			continue
		}
		out = append(out, model.RootCause{
			Code: model.CauseGPUPCIeFailure, Summary: "GPU PCIe link failed",
			Links: []string{id}, Endpoints: []string{e.ID}, Confidence: model.ConfidenceHigh,
			Evidence: "affinitive GPU path abnormal while sibling affinitive paths are not",
		})
	}
	return out
}

func diagnoseMutual(in Input) []model.RootCause {
	out := diagnoseTimeouts(in)
	out = append(out, diagnoseDrops(in)...)
	return dedupeCauses(out)
}

func mustRNIC(g topology.Graph, id string) model.RNIC {
	n, _ := g.RNIC(id)
	return n
}

// affinitiveLatencyHigh reports whether m, an affinitive path of RNIC n, has
// a small-message latency above the same_switch baseline: the ACS/ATS
// symptom diagnoseMisconfig reads, which the GPU PCIe rules leave to it.
func affinitiveLatencyHigh(in Input, n model.RNIC, m model.PathMeasurement) bool {
	base := baseline.ForPath(in.Bases.Effective(n), model.DistanceSameSwitch)
	return latencyHigh(m.SmallLatNsP50, base.LatencyNs, in.Cfg.AbnormalTh)
}

func affinitiveRNIC(g topology.Graph, e model.Endpoint) string {
	for _, n := range g.RNICs {
		if n.RootPort == e.RootPort {
			return n.ID
		}
	}
	return ""
}

// measuredAffinitive lists, in aff order, the affinitive endpoints of rnic
// whose path was measured, and how many of those paths are abnormal. An
// endpoint with no measurement (skipped: NoGDR / no device) is left out,
// because it is not evidence of health.
func measuredAffinitive(aff []model.Endpoint, rnic string, pm map[string]model.PathMeasurement) (eps []string, abnormal int) {
	for _, e := range aff {
		m, ok := pm[pathKey(rnic, e.ID)]
		if !ok {
			continue
		}
		eps = append(eps, e.ID)
		if m.Status == model.PathAbnormal {
			abnormal++
		}
	}
	return eps, abnormal
}

// hasCauseFor reports whether causes already name rnic (or endpoint) under
// code, or under any code when code is "".
func hasCauseFor(causes []model.RootCause, code, rnic, endpoint string) bool {
	for _, c := range causes {
		if code != "" && c.Code != code {
			continue
		}
		for _, id := range c.RNICs {
			if rnic != "" && id == rnic {
				return true
			}
		}
		for _, id := range c.Endpoints {
			if endpoint != "" && id == endpoint {
				return true
			}
		}
	}
	return false
}

func acsEnabledOnPath(pcie map[string]model.PCIeConfig, n model.RNIC, e model.Endpoint) bool {
	for _, key := range []string{e.ID, n.ID, e.RootPort, n.RootPort, e.Switch, n.Switch} {
		if key == "" {
			continue
		}
		if c, ok := pcie[key]; ok && c.ACSKnown && c.ACSEnabled {
			return true
		}
	}
	return false
}

func anyAbnormalPath(ms []model.PathMeasurement) bool {
	for _, m := range ms {
		if m.Status == model.PathAbnormal {
			return true
		}
	}
	return false
}

func joinLimited(s []string, n int) string {
	if len(s) <= n {
		return strings.Join(s, ", ")
	}
	return strings.Join(s[:n], ", ") + ", …"
}

func dedupeCauses(in []model.RootCause) []model.RootCause {
	seen := map[string]struct{}{}
	var out []model.RootCause
	for _, c := range in {
		key := causeKey(c)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, c)
	}
	return out
}
