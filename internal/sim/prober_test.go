package sim_test

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/topology"
)

func TestMutualBurstLength(t *testing.T) {
	g := topology.Fig2()
	w := sim.New(g)
	if err := w.ApplyFault("drops:rnic1;flap:rnic2;connect_fail:rnic3"); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		iters      uint32
		dst        int
		sent, recv uint32
	}{
		{0, 1, 64, 61}, // 5% of 64 is 3.2
		{64, 1, 64, 61},
		{100, 1, 100, 95},
		{8, 1, 8, 8}, // 0.4 of a probe is none
		{8, 2, 8, 6},
		{100, 3, 0, 0}, // never connected: nothing sent
	} {
		m, err := (sim.Prober{World: w, MutualIters: tc.iters}).Mutual(t.Context(), g.RNICs[0], g.RNICs[tc.dst])
		if err != nil {
			t.Fatal(err)
		}
		if m.Sent != tc.sent || m.Recv != tc.recv || m.Connected != (tc.sent > 0) {
			t.Errorf("iters=%d rnic0->rnic%d: %+v, want sent=%d recv=%d", tc.iters, tc.dst, m, tc.sent, tc.recv)
		}
		if tc.sent > 0 && m.LossRatio != float64(tc.sent-tc.recv)/float64(tc.sent) {
			t.Errorf("iters=%d rnic0->rnic%d: loss ratio %v", tc.iters, tc.dst, m.LossRatio)
		}
	}
}

// A cancelled run gets an error from the simulator, as from the live prober,
// never a reading.
func TestProberHonoursCancelledContext(t *testing.T) {
	g := topology.Fig2()
	p := sim.Prober{World: sim.New(g)}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if m, err := p.Loopback(ctx, g.RNICs[0], g.Endpoints[0], 1, 4096); !errors.Is(err, context.Canceled) {
		t.Errorf("Loopback = %+v, %v", m, err)
	}
	if m, err := p.Mutual(ctx, g.RNICs[0], g.RNICs[1]); !errors.Is(err, context.Canceled) {
		t.Errorf("Mutual = %+v, %v", m, err)
	}
	targets := []model.LoopbackTarget{{RNIC: g.RNICs[0], Endpoint: g.Endpoints[0]}, {RNIC: g.RNICs[1], Endpoint: g.Endpoints[1]}}
	if ms, err := p.Collective(ctx, targets, 1, 4096); !errors.Is(err, context.Canceled) {
		t.Errorf("Collective = %+v, %v", ms, err)
	}
}

func TestProberNoPath(t *testing.T) {
	g := topology.Fig2()
	_, err := (sim.Prober{World: sim.New(g)}).Loopback(t.Context(), g.RNICs[0], model.Endpoint{ID: "nowhere"}, 1, 4096)
	if err == nil || !strings.Contains(err.Error(), "no path") {
		t.Fatalf("Loopback = %v, want a no-path error", err)
	}
}

func TestContentionRejectsUnknownLink(t *testing.T) {
	if sim.New(topology.Fig2()).ApplyFault("contention:absent") == nil {
		t.Fatal("accepted an unknown link")
	}
}

// The verb times of the world reach the measurement: GPU allocation for a GPU
// endpoint only, and a slow registration where it is injected.
func TestProberVerbTimes(t *testing.T) {
	g := topology.Fig2()
	w := sim.New(g)
	if err := w.ApplyFault("slow_mr:gpu5"); err != nil {
		t.Fatal(err)
	}
	for _, ep := range g.Endpoints {
		m, err := (sim.Prober{World: w}).Loopback(t.Context(), g.RNICs[0], ep, 1, 4096)
		if err != nil {
			t.Fatal(err)
		}
		if m.Verbs != w.Verbs(ep.ID) || m.Verbs.MRReg == 0 || m.Verbs.QPSetup == 0 || (ep.Kind == model.EndpointGPU) != (m.Verbs.GPUAlloc != 0) {
			t.Errorf("%s: verb times %+v", ep.ID, m.Verbs)
		}
	}
	if slow, ok := w.Verbs("gpu5").MRReg, w.Verbs("gpu4").MRReg; slow <= ok {
		t.Errorf("slow_mr: %d, healthy %d", slow, ok)
	}
}
