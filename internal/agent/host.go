package agent

import (
	"context"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/mutual"
	"github.com/yuuki/hostping/internal/pci"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/topology"
	"github.com/yuuki/hostping/internal/zigprobe"
)

// host is where a run's inputs other than the probes come from, and how the
// host is confirmed idle around a run: the machine (liveHost) or the --sim
// world (simHost). A rig holds exactly one, chosen once in newRig, so neither
// reads the other's source: a live run never takes a value from the
// simulator.
type host interface {
	// util assembles Input.Util, keyed by topology link ID, for the run
	// about to start. rnic is the RNIC PCIe utilization the monitor derived
	// from the counter delta that triggered the run. A link no source reads
	// is left out, which the analyzer treats as unknown.
	util(ctx context.Context, rnic map[string]float64) map[string]float64
	// pcie is the PCIe configuration of the RNICs, the GPUs and the links
	// above them, keyed by RNIC, GPU or link ID.
	pcie() map[string]model.PCIeConfig
	// hints is the RNIC hints of Input.RNICHints.
	hints() map[string]string
	// onceRequest is the request of a one-shot run (--once, hostpingctl
	// diagnose).
	onceRequest(ctx context.Context) (engine.RunRequest, error)
	// confirmIdle reports whether the host stayed idle during an idle-mode
	// run that just ended, and why not. before is the CPU load the run
	// started with.
	confirmIdle(ctx context.Context, before []model.CPULoad) (ok bool, why string, err error)
	// mutualTransport opens the probe path of the mutual probe schedule for
	// rnics; nil when the schedule cannot run, which it has then logged.
	// lossIsDrop is whether a lost probe is a dropped packet there.
	mutualTransport(rnics []model.RNIC, logf func(string, ...any)) (tr mutual.Transport, lossIsDrop bool)
	// calibrateGate checks idle state for calibration and collective stress.
	calibrateGate() idleGate
}

// simHost is the --sim world: every input is the world's own, and no load
// comes back during a run.
type simHost struct {
	world *sim.World
}

func (h simHost) util(context.Context, map[string]float64) map[string]float64 {
	return h.world.Util()
}

func (h simHost) pcie() map[string]model.PCIeConfig { return h.world.PCIeConfigs() }

func (h simHost) hints() map[string]string { return h.world.Hints() }

func (h simHost) onceRequest(context.Context) (engine.RunRequest, error) {
	req := engine.RunRequest{
		Trigger:        model.TriggerManual,
		PCIe:           h.pcie(),
		Hints:          h.hints(),
		HostIdle:       true,
		Mode:           model.ModeIdle,
		GPUComputeMode: h.world.ComputeModes(),
		BusyRNICs:      h.world.Busy,
		Util:           h.world.Util(),
	}
	if len(req.BusyRNICs) > 0 {
		req.Mode = model.ModeBusy
		req.HostIdle = false
	}
	return req, nil
}

func (simHost) confirmIdle(context.Context, []model.CPULoad) (bool, string, error) {
	return true, "", nil
}

func (h simHost) mutualTransport(rnics []model.RNIC, _ func(string, ...any)) (mutual.Transport, bool) {
	return &mutual.SimTransport{World: h.world, RNICs: rnics}, true
}

func (h simHost) calibrateGate() idleGate { return simGate{h: h} }

// liveHost is the machine: the sampler and sysfs give the inputs, and the
// hardware monitor says whether the host is idle.
type liveHost struct {
	g       topology.Graph
	sampler monitor.Sampler
	mon     *monitor.Monitor
	cfg     config.Config
}

// util overlays the monitor's RNIC utilization with whatever the sampler
// reads now, before any probe is sent (GPU PCIe, and the bus links
// --uncore-util reads).
func (h liveHost) util(ctx context.Context, rnic map[string]float64) map[string]float64 {
	out := map[string]float64{}
	for id, u := range rnic {
		out[id] = u
	}
	if h.sampler != nil {
		for id, u := range h.sampler.Bus(ctx) {
			out[id] = u
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func (h liveHost) pcie() map[string]model.PCIeConfig {
	out := map[string]model.PCIeConfig{}
	put := func(key, bdf string) {
		if key == "" || bdf == "" {
			return
		}
		if _, ok := out[key]; ok {
			return
		}
		c, err := pci.ReadLink("/sys", bdf)
		if err != nil {
			return
		}
		out[key] = c
	}
	for _, n := range h.g.RNICs {
		put(n.ID, n.PCIeBDF)
	}
	for _, e := range h.g.Endpoints {
		if e.Kind == model.EndpointGPU {
			put(e.ID, e.PCIeBDF)
		}
	}
	for _, l := range h.g.Links {
		if l.Kind != model.LinkKindRootPort && l.Kind != model.LinkKindPCIeSwitch {
			continue
		}
		put(l.ID, bdfFromTopoID(l.ID))
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func bdfFromTopoID(id string) string {
	for _, p := range []string{"rp.", "sw."} {
		if len(id) > len(p) && id[:len(p)] == p {
			rest := id[len(p):]
			if pci.IsBDF(rest) {
				return rest
			}
		}
	}
	return ""
}

// hints is nil: a live run has no source for the RNIC hints.
func (liveHost) hints() map[string]string { return nil }

func (h liveHost) onceRequest(ctx context.Context) (engine.RunRequest, error) {
	// Read before the warmup polls, as the PCIe configuration always was.
	pcie := h.pcie()
	// liveRequest is a complete request (requestFromDecision fills every
	// field, Trigger included); only the PCIe configuration and the
	// utilization are added here.
	req, err := liveRequest(ctx, h.mon, h.cfg)
	if err != nil {
		return engine.RunRequest{}, err
	}
	req.PCIe, req.Hints = pcie, h.hints()
	// Sampled after the warmup polls and before the probes start, so the
	// utilization is the host's load, not hostping's own traffic.
	req.Util = h.util(ctx, req.Util)
	return req, nil
}

func (h liveHost) confirmIdle(ctx context.Context, before []model.CPULoad) (bool, string, error) {
	return confirmIdleAfterRun(ctx, h.mon, h.cfg, before)
}

func (h liveHost) mutualTransport(rnics []model.RNIC, logf func(string, ...any)) (mutual.Transport, bool) {
	ud, errs, err := zigprobe.OpenUD(rnics, h.cfg.MutualMsgBytes)
	if err != nil {
		logf("hostping: mutual probe schedule unavailable, probing pairs per engine run instead: %v", err)
		return nil, false
	}
	for i, e := range errs {
		if e != nil {
			logf("hostping: mutual probe endpoint %s unavailable (retried every 30s): %v", rnics[i].ID, e)
		}
	}
	return ud, false
}

func (h liveHost) calibrateGate() idleGate { return liveGate{h: h} }
