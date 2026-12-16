package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

// newRig chooses the host once: the world with --sim, the machine without
// it. A topology file is still the machine.
func TestNewRigChoosesHost(t *testing.T) {
	cfg := config.Defaults()
	cfg.Sim = true
	rt, err := newRig(cfg, nolog)
	if err != nil {
		t.Fatal(err)
	}
	rt.close()
	if _, ok := rt.host.(simHost); !ok {
		t.Errorf("--sim: host is %T, want simHost", rt.host)
	}

	raw, err := json.Marshal(topology.Fig2())
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(t.TempDir(), "topology.json")
	if err := os.WriteFile(file, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	cfg = config.Defaults()
	cfg.TopologyFile = file
	rt, err = newRig(cfg, nolog)
	if err != nil {
		t.Fatal(err)
	}
	rt.close()
	live, ok := rt.host.(liveHost)
	if !ok {
		t.Fatalf("--topology-file: host is %T, want liveHost", rt.host)
	}
	if live.mon != rt.mon {
		t.Error("the live host does not confirm idle on the rig's monitor")
	}
}

// A live host none of whose mutual probe endpoints opens has no probe
// schedule: the transport is nil, not a closed one, so the daemon keeps
// probing pairs in a burst per engine run, and the reason is logged.
func TestLiveMutualTransportUnavailable(t *testing.T) {
	g := topology.Fig2()
	for i := range g.RNICs {
		// No machine has these devices, RDMA hardware or not.
		g.RNICs[i].Device = fmt.Sprintf("hostping_absent_%d", i)
	}
	cfg := config.Defaults()
	cfg.MutualTransport = model.MutualTransportUD
	cfg.MutualInterval = time.Millisecond
	var logged []string
	logf := func(f string, a ...any) { logged = append(logged, fmt.Sprintf(f, a...)) }
	h := liveHost{g: g, cfg: cfg}

	tr, lossIsDrop := h.mutualTransport(g.RNICs, logf)
	if tr != nil {
		tr.Close()
		t.Fatalf("transport = %T, want nil", tr)
	}
	if lossIsDrop {
		t.Error("a lost probe on the machine is a timeout, not a drop")
	}
	if l, done := startMutualLoop(context.Background(), cfg, g, h, logf); l != nil || done != nil {
		t.Error("the loop started without a transport")
	}
	if !slices.ContainsFunc(logged, func(l string) bool { return strings.Contains(l, "mutual probe schedule unavailable") }) {
		t.Errorf("the reason is not logged: %q", logged)
	}
}

// A one-shot run on the world needs no monitor: the world says which RNICs
// are busy, and nothing comes back during the run.
func TestSimHostOnceRequest(t *testing.T) {
	cfg := config.Defaults()
	cfg.Sim = true
	cfg.SimFault = "overload_upi;busy:rnic0"
	rt, err := newRig(cfg, nolog)
	if err != nil {
		t.Fatal(err)
	}
	defer rt.close()
	req, err := rt.host.onceRequest(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if req.Mode != model.ModeBusy || req.HostIdle || !req.BusyRNICs["rnic0"] {
		t.Errorf("mode=%s host_idle=%v busy=%v, want a busy run on rnic0", req.Mode, req.HostIdle, req.BusyRNICs)
	}
	if req.Trigger != model.TriggerManual || len(req.Util) == 0 || len(req.PCIe) == 0 {
		t.Errorf("trigger=%s util=%d pcie=%d, want a manual run with the world's utilization and PCIe configuration", req.Trigger, len(req.Util), len(req.PCIe))
	}
	if ok, why, err := rt.host.confirmIdle(context.Background(), nil); !ok || why != "" || err != nil {
		t.Errorf("confirmIdle = %v, %q, %v; the world stays as it is", ok, why, err)
	}
}
