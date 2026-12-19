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
		func(m *model.PathMeasurement) { m.LatencyRecheck = &model.LatencyRecheck{PathNsP50: 1000} },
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

func TestCollectiveComparableReadings(t *testing.T) {
	g := topology.Fig2()
	solo := classPaths(t, g, 6)[4:6]
	for i := range solo {
		solo[i].Status = model.PathNormal
	}
	solo[0].SmallLatNsP50 = 1500
	loaded := slices.Clone(solo)
	loaded[0].SmallLatNsP50 = 2000
	_, causes, err := analyzer.CollectiveRound(g, config.Defaults(), solo, loaded)
	if err != nil || len(causes) != 1 {
		t.Fatalf("500ns exactly: %v %v", causes, err)
	}
	solo[0].SmallLatNsP50 = 3000
	solo[0].LatencyRecheck = &model.LatencyRecheck{PathNsP50: 1000, SiblingNsP50: 1000}
	loaded[1].SmallLatNsP50 = 2000
	round, causes, err := analyzer.CollectiveRound(g, config.Defaults(), solo, loaded)
	if err != nil || len(causes) != 0 || round.Paths[1].PeerLatencyRatio != 0 {
		t.Fatalf("recheck contributed to verdict: %+v %v", round, err)
	}
	for _, a := range []model.PortAddressing{{Port: 1}, {LID: 5}, {Mode: model.AddrIBLID}} {
		loaded[0].Addressing = a
		if _, _, err := analyzer.CollectiveRound(g, config.Defaults(), solo, loaded); err == nil {
			t.Errorf("accepted changed address %+v", a)
		}
	}
}

func TestCollectiveSharedLinkCountsDistinctPaths(t *testing.T) {
	g := topology.Fig2()
	solo := classPaths(t, g, 2)
	for i := range g.Paths {
		p := &g.Paths[i]
		if p.RNIC == solo[0].RNIC && p.Endpoint == solo[0].Endpoint {
			p.LinkIDs = append(p.LinkIDs, p.LinkIDs[0])
		}
	}
	r, _, err := analyzer.CollectiveRound(g, config.Defaults(), solo, solo)
	if err != nil || len(r.SharedLinks) != 0 || len(r.Paths[0].LinkIDs) != 3 {
		t.Fatalf("duplicated link: %+v, err=%v", r, err)
	}
}

func TestCollectiveInterleavedPeerGroups(t *testing.T) {
	g := topology.Fig2()
	var solo []model.PathMeasurement
	for i, n := range g.RNICs {
		solo = append(solo, model.PathMeasurement{
			RNIC: n.ID, Endpoint: g.Endpoints[2*i].ID, Status: model.PathNormal,
			BaselineClass: []string{"a", "b"}[i%2], BandwidthBPS: 100, SmallLatNsP50: 1000,
		})
	}
	loaded := slices.Clone(solo)
	loaded[0].BandwidthBPS, loaded[1].BandwidthBPS = 40, 30
	loaded[3].BandwidthBPS = 50
	round, causes, err := analyzer.CollectiveRound(g, config.Defaults(), solo, loaded)
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range []float64{1, .5, .4, .3} {
		if got := round.Paths[i].PeerBandwidthRatio; got != want {
			t.Errorf("path %d: peer bandwidth ratio %v, want %v", i, got, want)
		}
	}
	if len(causes) != 2 || !slices.Equal(causes[0].RNICs, []string{solo[0].RNIC}) ||
		!slices.Equal(causes[1].RNICs, []string{solo[1].RNIC}) {
		t.Fatalf("want the first two paths in input order, got %+v", causes)
	}
}
