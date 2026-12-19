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
	byLink := map[string][]model.CollectivePath{}
	fanIn := map[string]int{}
	for i, m := range solo {
		c := loaded[i]
		p, ok := g.Path(m.RNIC, m.Endpoint)
		if !ok || c.RNIC != m.RNIC || c.Endpoint != m.Endpoint || (i > 0 && p.Distance.Key() != round.Distance) {
			return round, nil, fmt.Errorf("mismatched collective path %s->%s", c.RNIC, c.Endpoint)
		}
		if c.Addressing != m.Addressing {
			return round, nil, fmt.Errorf("collective addressing changed for %s->%s: solo %+v, concurrent %+v", m.RNIC, m.Endpoint, m.Addressing, c.Addressing)
		}
		if m.BandwidthBPS == 0 || m.SmallLatNsP50 == 0 || c.BandwidthBPS == 0 || c.SmallLatNsP50 == 0 {
			return round, nil, fmt.Errorf("unusable collective reading %s->%s", m.RNIC, m.Endpoint)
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
		fanIn[m.Endpoint]++
		for _, id := range row.LinkIDs {
			byLink[id] = append(byLink[id], row)
		}
	}
	for _, l := range g.Links {
		if paths := byLink[l.ID]; len(paths) >= 2 {
			bw, lat := collectiveMedians(paths)
			round.SharedLinks = append(round.SharedLinks, model.CollectiveLink{
				ID: l.ID, Paths: len(paths), BandwidthRatio: bw, LatencyRatio: lat,
			})
		}
	}
	var causes []model.RootCause
	for i, m := range solo {
		if !soloPassed(m) {
			continue
		}
		n, _ := g.RNIC(m.RNIC)
		var peers []model.CollectivePath
		for j, other := range solo {
			peer, _ := g.RNIC(other.RNIC)
			if i != j && soloPassed(other) && other.BaselineClass == m.BaselineClass &&
				peer.LineRate == n.LineRate && peer.PCIeCapBPS == n.PCIeCapBPS && fanIn[other.Endpoint] == fanIn[m.Endpoint] {
				peers = append(peers, round.Paths[j])
			}
		}
		if len(peers) == 0 {
			continue
		}
		row := &round.Paths[i]
		bw, lat := collectiveMedians(peers)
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
					m.RNIC, m.Endpoint, round.Distance, row.BandwidthRatio, row.LatencyRatio, bw, lat, len(peers)),
			})
		}
	}
	return round, causes, nil
}

// A cross-root GPU can meet its solo baseline without proving all its hops
// healthy. A cleared recheck leaves the original bandwidth or latency outlier
// in the report. That reading is unsuitable as a denominator for a verdict.
func soloPassed(m model.PathMeasurement) bool {
	return m.BWRecheck == nil && m.LatencyRecheck == nil && m.LatencyStatus != model.LatencyAbnormal &&
		(m.Status == model.PathNormal || m.UncertainReason == model.UncertainNonAffinitive || m.UncertainReason == model.UncertainBelowCeiling)
}

func collectiveMedians(rows []model.CollectivePath) (float64, float64) {
	var bw, lat []float64
	for _, row := range rows {
		bw = append(bw, row.BandwidthRatio)
		lat = append(lat, row.LatencyRatio)
	}
	median := func(v []float64) float64 {
		slices.Sort(v)
		return (v[(len(v)-1)/2] + v[len(v)/2]) / 2
	}
	return median(bw), median(lat)
}
