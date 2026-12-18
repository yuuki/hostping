package zigprobe

/*
#include "hostping.h"
*/
import "C"

import (
	"context"
	"fmt"

	"github.com/yuuki/hostping/internal/model"
)

// Collective prepares all paths before their timed WRITEs. Calling Loopback
// concurrently would mix registration and CUDA setup into the other paths'
// measurements and race the runtime's context bookkeeping.
func (p Prober) Collective(ctx context.Context, targets []model.LoopbackTarget, small, large uint32) ([]model.PathMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.timeoutMS())
	if err != nil {
		return nil, err
	}
	if len(targets) < 2 || len(targets) > C.HOSTPING_COLLECTIVE_MAX_STREAMS {
		return nil, fmt.Errorf("collective needs 2 to %d streams, got %d", C.HOSTPING_COLLECTIVE_MAX_STREAMS, len(targets))
	}
	reqs := make([]C.hostping_loopback_req, len(targets))
	results := make([]C.hostping_loopback_res, len(targets))
	for i, t := range targets {
		reqs[i] = p.loopbackReq(t.RNIC, t.Endpoint, small, large, timeout)
	}
	rc := C.hostping_collective(&reqs[0], &results[0], C.uint32_t(len(targets)))
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if rc != 0 {
		for i, t := range targets {
			res := &results[i]
			if res.rc != 0 {
				err := mapProbeErr(int(res.rc), C.GoString(&res.err[0]))
				return nil, fmt.Errorf("collective %s->%s: %w", t.RNIC.ID, t.Endpoint.ID, err)
			}
		}
		return nil, mapProbeErr(int(rc), "collective round failed")
	}
	rows := make([]model.PathMeasurement, len(targets))
	for i, t := range targets {
		rows[i] = loopbackResult(t.RNIC, t.Endpoint, &results[i])
	}
	return rows, nil
}

// Collective models all paths under the same load. A contention fault
// halves bandwidth and adds 1 us only while the other RNICs are active.
func (p SimProber) Collective(ctx context.Context, targets []model.LoopbackTarget, small, large uint32) ([]model.PathMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.Prober.timeoutMS())
	if err != nil {
		return nil, err
	}
	rows := make([]model.PathMeasurement, len(targets))
	for i, t := range targets {
		req, err := p.loopbackReq(t.RNIC, t.Endpoint, small, large, timeout)
		if err != nil {
			return nil, err
		}
		path, _ := p.Graph.Path(t.RNIC.ID, t.Endpoint.ID)
		bw, lat := p.World.CollectiveValues(path)
		req.sim_path_bw_bps = C.uint64_t(bw)
		req.sim_path_lat_ns = C.uint64_t(lat)
		rows[i], err = callLoopback(t.RNIC, t.Endpoint, req)
		if err != nil {
			return nil, err
		}
	}
	return rows, nil
}
