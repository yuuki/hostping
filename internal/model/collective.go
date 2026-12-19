package model

import "fmt"

// MaxCollectiveStreams matches HOSTPING_COLLECTIVE_MAX_STREAMS in hostping.h.
const MaxCollectiveStreams = 64

func CheckCollectiveSize(n int) error {
	if n < 2 || n > MaxCollectiveStreams {
		return fmt.Errorf("collective needs 2 to %d streams, got %d", MaxCollectiveStreams, n)
	}
	return nil
}

// LoopbackTarget identifies one member of a synchronized WRITE round.
type LoopbackTarget struct {
	RNIC     RNIC
	Endpoint Endpoint
}

// CollectiveSummary is separate from the solo sweep and Algorithm 1.
// A skipped path has a solo row but no usable concurrent comparison.
type CollectiveSummary struct {
	Rounds  []CollectiveRound `json:"rounds"`
	Skipped []CollectiveSkip  `json:"skipped,omitempty"`
}

type CollectiveSkip struct {
	RNIC     string `json:"rnic"`
	Endpoint string `json:"endpoint"`
	Reason   string `json:"reason"`
}

type CollectiveRound struct {
	Distance    string           `json:"distance"`
	Paths       []CollectivePath `json:"paths"`
	SharedLinks []CollectiveLink `json:"shared_links,omitempty"`
}

// Ratios are concurrent divided by solo. Bandwidth falls below one under
// contention, latency rises above one. The solo readings are in Report.Paths.
type CollectivePath struct {
	RNIC           string   `json:"rnic"`
	Endpoint       string   `json:"endpoint"`
	LinkIDs        []string `json:"link_ids"`
	BandwidthBPS   uint64   `json:"bandwidth_bps"`
	SmallLatNsP50  uint64   `json:"small_lat_ns_p50"`
	BandwidthRatio float64  `json:"bandwidth_ratio"`
	LatencyRatio   float64  `json:"latency_ratio"`
	// Both peer medians are absent without a comparable solo baseline.
	PeerBandwidthRatio float64 `json:"peer_bandwidth_ratio,omitempty"`
	PeerLatencyRatio   float64 `json:"peer_latency_ratio,omitempty"`
	Asymmetric         bool    `json:"asymmetric,omitempty"`
}

// CollectiveLink summarizes the paths sharing a hop in this round.
// These medians describe end-to-end changes, not measured link utilization.
type CollectiveLink struct {
	ID             string  `json:"id"`
	Paths          int     `json:"paths"`
	BandwidthRatio float64 `json:"bandwidth_ratio"`
	LatencyRatio   float64 `json:"latency_ratio"`
}
