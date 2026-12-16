package zigprobe

/*
#include "hostping.h"
*/
import "C"

import (
	"context"
	"fmt"

	"github.com/yuuki/hostping/internal/baseline"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/topology"
)

// SimProber probes the --sim world through the same C ABI calls as Prober:
// every request carries the world's values for the path or pair and is
// answered by Eq.1 in the Zig library, which opens no device for it. World
// and Graph are required.
type SimProber struct {
	// Prober gives the probe sizes, iteration counts and timeouts. It is a
	// field, not embedded, so that none of its hardware methods is ever
	// SimProber's own.
	Prober Prober
	World  *sim.World
	Graph  topology.Graph
}

func (p SimProber) Loopback(ctx context.Context, rnic model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.Prober.timeoutMS())
	if err != nil {
		return model.PathMeasurement{}, err
	}
	req, err := p.loopbackReq(rnic, ep, small, large, timeout)
	if err != nil {
		return model.PathMeasurement{}, err
	}
	return callLoopback(rnic, ep, req)
}

func (p SimProber) loopbackReq(rnic model.RNIC, ep model.Endpoint, small, large, timeout uint32) (C.hostping_loopback_req, error) {
	req := p.Prober.loopbackReq(rnic, ep, small, large, timeout)
	path, ok := p.Graph.Path(rnic.ID, ep.ID)
	if !ok {
		return req, fmt.Errorf("no path %s -> %s", rnic.ID, ep.ID)
	}
	req.sim = 1
	req.sim_path_bw_bps = C.uint64_t(p.World.PathBW(path))
	req.sim_path_lat_ns = C.uint64_t(p.World.PathLatNs(path))
	req.sim_tproc_ns = C.uint64_t(baseline.TprocNs)
	v := p.World.Verbs(ep.ID)
	req.sim_gpu_alloc_ns = C.uint64_t(v.GPUAlloc)
	req.sim_mr_reg_ns = C.uint64_t(v.MRReg)
	req.sim_qp_setup_ns = C.uint64_t(v.QPSetup)
	return req, nil
}

func (p SimProber) Mutual(ctx context.Context, src, dst model.RNIC) (model.MutualMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.Prober.mutualTimeoutMS())
	if err != nil {
		return model.MutualMeasurement{}, err
	}
	return callMutual(src, dst, p.mutualReq(src, dst, timeout))
}

func (p SimProber) mutualReq(src, dst model.RNIC, timeout uint32) C.hostping_mutual_req {
	req := p.Prober.mutualReq(src, dst, timeout)
	req.sim = 1
	m := p.World.Mutual(src.ID, dst.ID)
	req.sim_rtt_ns = C.uint64_t(m.RTTnsP50)
	if !m.Connected {
		req.sim_connect_fail = 1
	}
	if m.LossRatio > 0 {
		req.sim_loss_ppm = C.uint32_t(m.LossRatio * 1_000_000)
	}
	return req
}

// ReleaseGPU implements engine.GPUReleaser. The simulator creates no GPU
// runtime context, so there is nothing to hand back.
func (SimProber) ReleaseGPU() {}
