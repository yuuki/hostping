package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
)

func collectiveRig(t *testing.T, fault string) *rig {
	t.Helper()
	cfg := config.Defaults()
	cfg.Sim, cfg.Once, cfg.CollectiveStress, cfg.SimFault = true, true, true, fault
	rt, err := newRig(cfg, nolog)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(rt.close)
	rt.eng.Logf = nolog
	return rt
}

func TestCollectiveSim(t *testing.T) {
	ctx := t.Context()
	rt := collectiveRig(t, "contention:pcie.rnic0")
	rep, err := rt.collectiveStress(ctx, rt.host.calibrateGate())
	if err != nil {
		t.Fatal(err)
	}
	healthy := collectiveRig(t, "")
	req, _ := healthy.host.onceRequest(ctx)
	solo, err := healthy.eng.Run(ctx, req)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(rep.Paths, solo.Paths) || !reflect.DeepEqual(rep.Links, solo.Links) || len(rep.AbnormalRNIC) != 0 {
		t.Fatal("concurrent load changed the solo report")
	}
	if len(rep.Collective.Rounds) != 10 || len(rep.Collective.Skipped) != 0 || len(rep.Causes) != 10 {
		t.Fatalf("rounds=%d skipped=%v causes=%v", len(rep.Collective.Rounds), rep.Collective.Skipped, rep.Causes)
	}
	for _, c := range rep.Causes {
		if c.Code != model.CauseCollectiveContention || c.Confidence != model.ConfidenceMedium || len(c.RNICs) != 1 || c.RNICs[0] != "rnic0" || len(c.Links) != 0 {
			t.Errorf("unexpected cause %+v", c)
		}
	}
	for _, r := range rep.Collective.Rounds {
		for _, p := range r.Paths {
			if p.Asymmetric != (p.RNIC == "rnic0") || p.PeerBandwidthRatio != 1 || p.PeerLatencyRatio != 1 {
				t.Errorf("unexpected comparison %+v", p)
			}
		}
	}

	// An inter-socket bus that slows every crossing equally has a ratio,
	// but the common loss is not an asymmetric path diagnosis.
	rt = collectiveRig(t, "contention:upi.0")
	rep, err = rt.collectiveStress(ctx, rt.host.calibrateGate())
	if err != nil {
		t.Fatal(err)
	}
	shared := 0
	for _, r := range rep.Collective.Rounds {
		for _, l := range r.SharedLinks {
			if l.ID == "upi.0" {
				shared++
				if l.Paths != 4 || l.BandwidthRatio < .49 || l.BandwidthRatio > .51 || l.LatencyRatio <= 1 {
					t.Errorf("wrong shared ratios %+v", l)
				}
			}
		}
	}
	if shared != 5 || len(rep.Causes) != 0 {
		t.Fatalf("shared UPI rounds=%d causes=%v", shared, rep.Causes)
	}
}

func TestCollectiveOneShotOptIn(t *testing.T) {
	for _, on := range []bool{false, true} {
		rt := collectiveRig(t, "contention:pcie.rnic0;compute_mode:gpu0")
		rt.eng.Cfg.CollectiveStress = on
		var buf bytes.Buffer
		if err := runOnce(t.Context(), rt, nil, testReporter(t, config.ReportFormatJSON, "", &buf)); err != nil {
			t.Fatal(err)
		}
		var got struct {
			Collective *model.CollectiveSummary `json:"collective"`
			Causes     []model.RootCause        `json:"causes"`
		}
		if err := json.Unmarshal(buf.Bytes(), &got); err != nil {
			t.Fatal(err)
		}
		if (got.Collective != nil) != on || (len(got.Causes) > 0) != on {
			t.Fatalf("enabled=%v, got %+v", on, got)
		}
		if on {
			for _, r := range got.Collective.Rounds {
				for _, p := range r.Paths {
					if p.Endpoint == "gpu0" {
						t.Fatal("probed an exclusive GPU")
					}
				}
			}
		}
	}
}

type stressGate struct {
	idleGate
	checks int
	busyAt int
}

func (g *stressGate) before(ctx context.Context) (engine.RunRequest, error) {
	g.checks++
	if g.checks == g.busyAt {
		return engine.RunRequest{}, errHostBusy
	}
	return g.idleGate.before(ctx)
}

func (g *stressGate) after(context.Context) (bool, string, error) {
	return g.busyAt != 3, "load resumed", nil
}

func TestCollectiveRequiresIdle(t *testing.T) {
	busy := collectiveRig(t, "busy:rnic0")
	var buf bytes.Buffer
	if err := runOnce(t.Context(), busy, nil, testReporter(t, config.ReportFormatJSON, "", &buf)); !errors.Is(err, errHostBusy) || buf.Len() != 0 {
		t.Fatalf("busy host: err %v, output %q", err, buf.String())
	}
	for i := 1; i <= 3; i++ {
		rt := collectiveRig(t, "")
		gate := &stressGate{idleGate: rt.host.calibrateGate(), busyAt: i}
		rep, err := rt.collectiveStress(t.Context(), gate)
		if err == nil || rep.Collective != nil || !strings.Contains(err.Error(), "busy") && !errors.Is(err, errHostBusy) {
			t.Errorf("check %d failed open: %v", i, err)
		}
	}
}

func TestCollectiveRefusals(t *testing.T) {
	for _, change := range []func(*rig){
		func(rt *rig) { rt.g.RNICs = rt.g.RNICs[:1] },
		func(rt *rig) { rt.eng.Cfg.SmallMsgBytes = rt.eng.Cfg.LargeMsgBytes },
		func(rt *rig) { rt.eng.Cfg.AbnormalTh = 1 },
		func(rt *rig) { rt.eng.Cfg.IdleGateCommand = "/missing/hostping_gate" },
	} {
		rt := collectiveRig(t, "")
		change(rt)
		if _, err := rt.collectiveStress(t.Context(), rt.host.calibrateGate()); err == nil {
			t.Fatal("invalid collective request accepted")
		}
	}
}
