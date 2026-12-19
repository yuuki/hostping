package agent

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/pci"
	"github.com/yuuki/hostping/internal/topology"
)

// collectiveStress uses the stricter calibration idle checks. Refuse a
// loaded or unclassifiable host before either phase and discard evidence
// from a run that could have been competing with a returning workload.
func (rt *rig) collectiveStress(ctx context.Context, gate idleGate) (model.Report, error) {
	cfg := rt.eng.Cfg
	if cfg.SmallMsgBytes >= cfg.LargeMsgBytes {
		return model.Report{}, fmt.Errorf("--collective-stress needs --small-msg less than --large-msg")
	}
	if !(cfg.AbnormalTh > 0 && cfg.AbnormalTh < 1) {
		return model.Report{}, fmt.Errorf("--collective-stress needs --abnormal-th between 0 and 1")
	}
	if !(cfg.ThpLowFraction > 0 && cfg.ThpLowFraction < 1) {
		return model.Report{}, fmt.Errorf("--collective-stress needs --thp-low between 0 and 1")
	}
	if !(cfg.CPUBusyHigh > 0 && cfg.CPUBusyHigh <= 1) {
		return model.Report{}, fmt.Errorf("--collective-stress needs CPU load checks enabled (--cpu-busy-high > 0 and <= 1)")
	}
	if !(cfg.PFCHigh >= 0 && cfg.PFCHigh <= 1) {
		return model.Report{}, fmt.Errorf("--collective-stress needs --pfc-high in [0, 1]")
	}
	if len(rt.g.RNICs) < 2 {
		return model.Report{}, fmt.Errorf("--collective-stress needs at least two RNICs")
	}
	if err := checkCollectiveDevices(rt.g, cfg.Sim); err != nil {
		return model.Report{}, err
	}
	scheduler := newSchedGate(cfg, rt.logf)
	before := func() (engine.RunRequest, error) {
		req, err := gate.before(ctx)
		if err != nil {
			return engine.RunRequest{}, fmt.Errorf("refusing collective stress: %w", err)
		}
		if reason := scheduler.check(ctx); reason != "" {
			return engine.RunRequest{}, fmt.Errorf("refusing collective stress: idle gate %s", reason)
		}
		return req, ctx.Err()
	}

	req, err := before()
	if err != nil {
		return model.Report{}, err
	}
	rep, err := rt.eng.Run(ctx, req)
	if err != nil {
		return model.Report{}, err
	}
	// The sweep can take tens of seconds. Re-baseline its own traffic
	// and check load and GPU compute modes again before adding traffic.
	rt.mon.MarkRun(time.Now())
	req, err = before()
	if err != nil {
		return model.Report{}, err
	}
	if err := rt.eng.RunCollective(ctx, &rep, req); err != nil {
		return model.Report{}, err
	}
	ok, why, err := gate.after(ctx)
	if err != nil {
		return model.Report{}, fmt.Errorf("cannot confirm idle after collective stress: %w", err)
	}
	if !ok {
		return model.Report{}, fmt.Errorf("discarding collective stress on a busy host: %s", why)
	}
	return rep, nil
}

// A hand-written topology can give two logical IDs to one verbs device
// or GPU. The probe opens them by device name and BDF, respectively.
func checkCollectiveDevices(g topology.Graph, sim bool) error {
	devices := map[string]string{}
	for _, n := range g.RNICs {
		if n.Device == "" && sim {
			continue
		}
		if n.Device == "" || len(n.Device) >= 64 || strings.ContainsRune(n.Device, 0) {
			return fmt.Errorf("invalid collective RNIC device for %s", n.ID)
		}
		if id, ok := devices[n.Device]; ok {
			return fmt.Errorf("collective RNICs %s and %s share device %s", id, n.ID, n.Device)
		}
		devices[n.Device] = n.ID
	}
	gpus := map[string]string{}
	for _, ep := range g.Endpoints {
		if ep.Kind != model.EndpointGPU || (ep.PCIeBDF == "" && sim) {
			continue
		}
		bdf := pci.CanonicalBDF(ep.PCIeBDF)
		if bdf == "" {
			return fmt.Errorf("invalid collective GPU BDF for %s", ep.ID)
		}
		if id, ok := gpus[bdf]; ok {
			return fmt.Errorf("collective GPUs %s and %s share BDF %s", id, ep.ID, bdf)
		}
		gpus[bdf] = ep.ID
	}
	return nil
}
