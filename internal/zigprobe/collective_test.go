package zigprobe_test

import (
	"context"
	"errors"
	"runtime"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/topology"
	"github.com/yuuki/hostping/internal/zigprobe"
)

func TestCollectiveFailsClosed(t *testing.T) {
	p := zigprobe.Prober{}
	g := topology.Fig2()
	var targets []model.LoopbackTarget
	for _, n := range g.RNICs {
		n.Device = "hostping_absent_" + n.ID
		targets = append(targets, model.LoopbackTarget{RNIC: n, Endpoint: g.Endpoints[8]})
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if rows, err := p.Collective(ctx, targets, 1, 4096); !errors.Is(err, context.Canceled) || rows != nil {
		t.Fatalf("canceled: %v %v", rows, err)
	}
	for _, count := range []int{0, 1, 65} {
		bad := make([]model.LoopbackTarget, count)
		if rows, err := p.Collective(t.Context(), bad, 1, 4096); err == nil || rows != nil {
			t.Errorf("accepted %d streams", count)
		}
		if _, err := (sim.Prober{}).Collective(t.Context(), bad, 1, 4096); err == nil {
			t.Errorf("Go simulation accepted %d streams", count)
		}
	}
	if rows, err := p.Collective(t.Context(), targets, 4096, 4096); !errors.Is(err, model.ErrProbe) || rows != nil {
		t.Errorf("invalid sizes: %v %v", rows, err)
	}
	wantDetail := "rnic0->mem0"
	if runtime.GOOS != "linux" {
		// The verbs stub rejects the whole round before opening any device.
		wantDetail = "CollectiveRound: NoDevice"
	}
	if rows, err := p.Collective(t.Context(), targets, 1, 4096); !errors.Is(err, model.ErrNoDevice) || !strings.Contains(err.Error(), wantDetail) || rows != nil {
		t.Errorf("absent device: %v %v", rows, err)
	}
}
