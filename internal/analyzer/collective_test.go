package analyzer_test

import (
	"slices"
	"testing"

	"github.com/yuuki/hostping/internal/analyzer"
	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

func TestCollectivePeerThresholds(t *testing.T) {
	g := topology.Fig2()
	var base []model.PathMeasurement
	for i, n := range g.RNICs {
		base = append(base, model.PathMeasurement{RNIC: n.ID, Endpoint: g.Endpoints[2*i].ID, Status: model.PathNormal, BandwidthBPS: 100, SmallLatNsP50: 1000})
	}
	for _, tc := range []struct {
		name    string
		bw, lat uint64
		want    bool
	}{
		{"bandwidth", 79, 1000, true},
		{"threshold", 80, 1000, false},
		{"latency below floor", 100, 1499, false},
		{"latency alone", 100, 1600, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			loaded := slices.Clone(base)
			loaded[0].BandwidthBPS, loaded[0].SmallLatNsP50 = tc.bw, tc.lat
			round, causes, err := analyzer.CollectiveRound(g, config.Defaults(), base, loaded)
			if err != nil || (len(causes) == 1) != tc.want || round.Paths[0].Asymmetric != tc.want {
				t.Fatalf("round=%+v causes=%v err=%v", round, causes, err)
			}
		})
	}
	for _, change := range []func(*model.PathMeasurement){
		func(m *model.PathMeasurement) { m.Status = model.PathAbnormal },
		func(m *model.PathMeasurement) { m.BWRecheck = &model.BandwidthRecheck{} },
		func(m *model.PathMeasurement) { m.LatencyStatus = model.LatencyAbnormal },
		func(m *model.PathMeasurement) { m.BaselineClass = "other" },
	} {
		solo, loaded := slices.Clone(base), slices.Clone(base)
		change(&solo[0])
		loaded[0].BandwidthBPS = 10
		round, causes, err := analyzer.CollectiveRound(g, config.Defaults(), solo, loaded)
		if err != nil || len(causes) != 0 || round.Paths[0].PeerBandwidthRatio != 0 || round.Paths[0].BandwidthRatio != .1 {
			t.Errorf("ineligible path used in verdict: %+v causes=%v err=%v", round, causes, err)
		}
	}
	zero, wrong := slices.Clone(base), slices.Clone(base)
	zero[2].SmallLatNsP50 = 0
	wrong[1].Endpoint = "gpu7"
	for _, bad := range [][]model.PathMeasurement{base[:2], zero, wrong} {
		if _, _, err := analyzer.CollectiveRound(g, config.Defaults(), base, bad); err == nil {
			t.Fatal("accepted incomplete concurrent readings")
		}
	}
}
