package analyzer

import (
	"fmt"
	"slices"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// CollectiveRound compares like-for-like changes within one synchronized
// round. A shared decline is useful evidence, but cannot by itself single
// out a rail. Keep these observations separate from Algorithm 1.
func CollectiveRound(g topology.Graph, cfg config.Config, solo, loaded []model.PathMeasurement) (model.CollectiveRound, []model.RootCause, error) {
	var round model.CollectiveRound
	if len(solo) < 2 || len(solo) != len(loaded) {
		return round, nil, fmt.Errorf("incomplete collective round: %d solo, %d concurrent", len(solo), len(loaded))
	}
	for i, m := range solo {
		if err := appendCollectivePath(&round, g, m, loaded[i]); err != nil {
			return round, nil, err
		}
	}
	round.SharedLinks = sharedCollectiveLinks(g, round.Paths)
	groups := collectiveGroups(g, solo)
	var causes []model.RootCause
	// Report causes in input order, even when peer groups are interleaved.
	for i, m := range solo {
		group := groups[i]
		if len(group) < 2 {
			continue
		}
		row := &round.Paths[i]
		bw, lat := collectiveMedians(round.Paths, group, i)
		row.PeerBandwidthRatio, row.PeerLatencyRatio = bw, lat
		// Require a real change from solo as well as a gap to the other
		// streams. A peer that sped up cannot make an unchanged path slow.
		drop := row.BandwidthRatio < min(1, bw)*(1-cfg.AbnormalTh)
		ref := max(1, lat)
		rise := row.LatencyRatio > ref*(1+cfg.AbnormalTh) &&
			float64(row.SmallLatNsP50) >= ref*float64(m.SmallLatNsP50)+float64(cfg.LatencyFloor.Nanoseconds())
		if drop || rise {
			row.Asymmetric = true
			causes = append(causes, model.RootCause{
				Code: model.CauseCollectiveContention, Confidence: model.ConfidenceMedium,
				Summary: "path degraded disproportionately under concurrent loopback load",
				RNICs:   []string{m.RNIC}, Endpoints: []string{m.Endpoint},
				Evidence: fmt.Sprintf("%s->%s (%s) concurrent/solo bandwidth %.3f, latency %.3f, peer medians %.3f and %.3f across %d other RNICs",
					m.RNIC, m.Endpoint, round.Distance, row.BandwidthRatio, row.LatencyRatio, bw, lat, len(group)-1),
			})
		}
	}
	return round, causes, nil
}

func appendCollectivePath(round *model.CollectiveRound, g topology.Graph, m, c model.PathMeasurement) error {
	p, ok := g.Path(m.RNIC, m.Endpoint)
	if !ok || c.RNIC != m.RNIC || c.Endpoint != m.Endpoint || (len(round.Paths) > 0 && p.Distance.Key() != round.Distance) {
		return fmt.Errorf("mismatched collective path %s->%s", c.RNIC, c.Endpoint)
	}
	if c.Addressing != m.Addressing {
		return fmt.Errorf("collective addressing changed for %s->%s: solo %+v, concurrent %+v", m.RNIC, m.Endpoint, m.Addressing, c.Addressing)
	}
	if m.BandwidthBPS == 0 || m.SmallLatNsP50 == 0 || c.BandwidthBPS == 0 || c.SmallLatNsP50 == 0 {
		return fmt.Errorf("unusable collective reading %s->%s", m.RNIC, m.Endpoint)
	}
	round.Distance = p.Distance.Key()
	row := model.CollectivePath{
		RNIC: m.RNIC, Endpoint: m.Endpoint,
		BandwidthBPS: c.BandwidthBPS, SmallLatNsP50: c.SmallLatNsP50,
		BandwidthRatio: float64(c.BandwidthBPS) / float64(m.BandwidthBPS),
		LatencyRatio:   float64(c.SmallLatNsP50) / float64(m.SmallLatNsP50),
	}
	// Count a hop only once per distinct path, including routes
	// supplied by a topology file that lists the same hop twice.
	for _, id := range p.LinkIDs {
		if !slices.Contains(row.LinkIDs, id) {
			row.LinkIDs = append(row.LinkIDs, id)
		}
	}
	round.Paths = append(round.Paths, row)
	return nil
}

func sharedCollectiveLinks(g topology.Graph, rows []model.CollectivePath) []model.CollectiveLink {
	byLink := map[string][]int{}
	for i, row := range rows {
		for _, id := range row.LinkIDs {
			byLink[id] = append(byLink[id], i)
		}
	}
	var links []model.CollectiveLink
	for _, l := range g.Links {
		if paths := byLink[l.ID]; len(paths) >= 2 {
			bw, lat := collectiveMedians(rows, paths, -1)
			links = append(links, model.CollectiveLink{
				ID: l.ID, Paths: len(paths), BandwidthRatio: bw, LatencyRatio: lat,
			})
		}
	}
	return links
}

// collectiveGroups returns the comparable solo paths for each row, including
// itself. All streams contribute to endpoint load, even those without a verdict.
func collectiveGroups(g topology.Graph, solo []model.PathMeasurement) [][]int {
	fanIn := map[string]int{}
	for _, m := range solo {
		fanIn[m.Endpoint]++
	}
	type peerClass struct {
		baseline          string
		lineRate, pcieCap uint64
		fanIn             int
	}
	classes := map[peerClass][]int{}
	for i, m := range solo {
		if !soloPassed(m) {
			continue
		}
		n, _ := g.RNIC(m.RNIC)
		key := peerClass{m.BaselineClass, n.LineRate, n.PCIeCapBPS, fanIn[m.Endpoint]}
		classes[key] = append(classes[key], i)
	}
	groups := make([][]int, len(solo))
	for _, indices := range classes {
		for _, i := range indices {
			groups[i] = indices
		}
	}
	return groups
}

// A cross-root GPU can meet its solo baseline without proving all its hops
// healthy. A cleared recheck leaves the original bandwidth or latency outlier
// in the report. That reading is unsuitable as a denominator for a verdict.
func soloPassed(m model.PathMeasurement) bool {
	return m.BWRecheck == nil && m.LatencyRecheck == nil && m.LatencyStatus != model.LatencyAbnormal &&
		(m.Status == model.PathNormal || m.UncertainReason == model.UncertainNonAffinitive || m.UncertainReason == model.UncertainBelowCeiling)
}

// For a path verdict exclude the path itself. A shared link uses all its
// paths (exclude = -1). Both callers require at least one remaining row.
func collectiveMedians(rows []model.CollectivePath, indices []int, exclude int) (float64, float64) {
	bw := make([]float64, 0, len(indices))
	lat := make([]float64, 0, len(indices))
	for _, i := range indices {
		if i == exclude {
			continue
		}
		row := &rows[i]
		bw = append(bw, row.BandwidthRatio)
		lat = append(lat, row.LatencyRatio)
	}
	median := func(v []float64) float64 {
		slices.Sort(v)
		return (v[(len(v)-1)/2] + v[len(v)/2]) / 2
	}
	return median(bw), median(lat)
}
