package analyzer

import (
	"fmt"
	"maps"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/yuuki/hostping/internal/model"
)

// diagnoseDrops reports each dropping RNIC once. A hardware discard/OOB delta
// is already per RNIC, so it never repeats per mutual pair. Probe loss is only
// known per pair, so it is attributed with dropSuspects: one faulty RNIC shows
// up on every pair it is probed over, and reporting the pairs as evidence keeps
// that visible without emitting the same RNIC once per peer. Lossy-class drops
// (--lossless-priorities) are reported apart, as rnic_lossy_class_discards.
func diagnoseDrops(in Input) []model.RootCause {
	pairsOf := map[string][]string{}
	for _, m := range in.Mutual {
		if !m.Connected {
			continue
		}
		label := m.Src + " ↔ " + m.Dst
		pairsOf[m.Src] = append(pairsOf[m.Src], label)
		pairsOf[m.Dst] = append(pairsOf[m.Dst], label)
	}

	var out []model.RootCause
	counted := map[string]bool{}
	ids := make([]string, 0, len(in.DropDelta))
	for id := range in.DropDelta {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		d := in.DropDelta[id].FaultTotal()
		if d == 0 {
			continue
		}
		counted[id] = true
		ev := fmt.Sprintf("%s discard/OOB delta=%d (%s)", id, d, formatCounters(in.DropDelta[id].Fault))
		if p := pairsOf[id]; len(p) > 0 {
			ev += fmt.Sprintf(" on %s (RC loss_ratio ignored)", strings.Join(p, ", "))
		}
		out = append(out, model.RootCause{
			Code: model.CauseRNICPacketDrops, Summary: "packet drops on RNIC hardware counters",
			RNICs: []string{id}, Confidence: model.ConfidenceHigh,
			Evidence: ev,
		})
	}
	for _, id := range ids {
		lossy := in.DropDelta[id].Lossy
		if len(lossy) == 0 {
			continue
		}
		out = append(out, model.RootCause{
			Code: model.CauseRNICLossyClassDiscards, Summary: "discards on RNIC priorities without PFC",
			RNICs: []string{id}, Confidence: model.ConfidenceLow,
			Evidence: fmt.Sprintf("%s lossy-class delta=%d (%s); lossless priorities %s",
				id, in.DropDelta[id].LossyTotal(), formatCounters(lossy), formatPriorities(in.Cfg.LosslessPriorities)),
		})
	}

	// Pairs whose counter drops are not already explained by a per-RNIC delta,
	// and unreliable-probe loss. RC loss_ratio is never drop evidence. A pair
	// with an RNIC --drop-ignore-rnic names is left out: the probe cannot
	// tell which side dropped, and that RNIC's drops are not diagnosed.
	ignored := map[string]bool{}
	for _, n := range in.Graph.RNICs {
		if in.Cfg.DropIgnored(n) {
			ignored[n.ID] = true
		}
	}
	var counterPairs, lossPairs []model.MutualMeasurement
	for _, m := range in.Mutual {
		if !m.Connected || counted[m.Src] || counted[m.Dst] || ignored[m.Src] || ignored[m.Dst] {
			continue
		}
		switch {
		case m.Reliable && m.CounterDrops > 0:
			counterPairs = append(counterPairs, m)
		case !m.Reliable && m.LossRatio > 0:
			lossPairs = append(lossPairs, m)
		}
	}
	out = append(out, dropCauses(counterPairs, "packet drops on RNIC hardware counters",
		func(m model.MutualMeasurement) string {
			return fmt.Sprintf("%s ↔ %s discard/OOB delta=%d", m.Src, m.Dst, m.CounterDrops)
		})...)
	out = append(out, dropCauses(lossPairs, "packet drops on RNIC mutual probe",
		func(m model.MutualMeasurement) string {
			return fmt.Sprintf("%s → %s loss=%.4f rtt_p50=%dns", m.Src, m.Dst, m.LossRatio, m.RTTnsP50)
		})...)
	return out
}

// formatCounters lists per-counter deltas as name=delta, by name.
func formatCounters(m map[string]uint64) string {
	names := slices.Sorted(maps.Keys(m))
	parts := make([]string, len(names))
	for i, n := range names {
		parts[i] = fmt.Sprintf("%s=%d", n, m[n])
	}
	return strings.Join(parts, ", ")
}

// formatPriorities is a --lossless-priorities value as it was given.
func formatPriorities(ps []int) string {
	parts := make([]string, len(ps))
	for i, p := range ps {
		parts[i] = strconv.Itoa(p)
	}
	return strings.Join(parts, ",")
}

// dropCauses emits one cause per suspected RNIC, or one per pair when no RNIC
// is common to a group.
func dropCauses(pairs []model.MutualMeasurement, summary string, evidence func(model.MutualMeasurement) string) []model.RootCause {
	var out []model.RootCause
	for _, g := range dropSuspects(pairs) {
		ev := make([]string, 0, len(g.pairs))
		for _, m := range g.pairs {
			ev = append(ev, evidence(m))
		}
		if len(g.rnics) == 0 {
			// Nothing is common to the group (a lossy triangle, say), so no
			// single RNIC explains it: report the pairs as before.
			for i, m := range g.pairs {
				out = append(out, model.RootCause{
					Code: model.CauseRNICPacketDrops, Summary: summary,
					RNICs: []string{m.Src, m.Dst}, Confidence: model.ConfidenceHigh,
					Evidence: ev[i],
				})
			}
			continue
		}
		out = append(out, model.RootCause{
			Code: model.CauseRNICPacketDrops, Summary: summary,
			RNICs: g.rnics, Confidence: model.ConfidenceHigh,
			Evidence: strings.Join(ev, "; "),
		})
	}
	return out
}

// dropGroup is one connected group of dropping pairs and the RNICs that take
// part in every pair of it.
type dropGroup struct {
	rnics []string
	pairs []model.MutualMeasurement
}

// dropSuspects splits dropping pairs into connected groups and names, per
// group, the RNICs present in every pair of that group. A single faulty RNIC
// yields exactly one suspect; a single dropping pair names both of its RNICs,
// because the probe cannot tell which side dropped.
func dropSuspects(pairs []model.MutualMeasurement) []dropGroup {
	sets := unionFind{}
	for _, m := range pairs {
		sets.union(m.Src, m.Dst)
	}
	var order []string
	byRoot := map[string][]model.MutualMeasurement{}
	for _, m := range pairs {
		r := sets.find(m.Src)
		if _, ok := byRoot[r]; !ok {
			order = append(order, r)
		}
		byRoot[r] = append(byRoot[r], m)
	}
	out := make([]dropGroup, 0, len(order))
	for _, r := range order {
		ms := byRoot[r]
		seen := map[string]int{}
		for _, m := range ms {
			seen[m.Src]++
			if m.Dst != m.Src {
				seen[m.Dst]++
			}
		}
		var common []string
		for id, n := range seen {
			if n == len(ms) {
				common = append(common, id)
			}
		}
		sort.Strings(common)
		out = append(out, dropGroup{rnics: common, pairs: ms})
	}
	return out
}
