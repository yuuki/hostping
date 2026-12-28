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
	if err := model.CheckCollectiveSize(len(targets)); err != nil {
		return nil, err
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
				return nil, collectiveError(t, int(res.rc), res.round_fault != 0, C.GoString(&res.err[0]))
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

// collectiveError names the path t that failed the round, unless the round
// failed as a whole (roundFault), which is no path's failure.
func collectiveError(t model.LoopbackTarget, rc int, roundFault bool, msg string) error {
	err := mapProbeErr(rc, msg)
	if roundFault {
		return err
	}
	return fmt.Errorf("collective %s->%s: %w", t.RNIC.ID, t.Endpoint.ID, err)
}

// Exercise the raw C count contract independently of the Go preflight.
// Go test files cannot import C.
func collectiveCountABI(n int) (limit, rc, first int, roundFault bool, msg string) {
	var reqs [C.HOSTPING_COLLECTIVE_MAX_STREAMS + 1]C.hostping_loopback_req
	var results [C.HOSTPING_COLLECTIVE_MAX_STREAMS + 1]C.hostping_loopback_res
	code := C.hostping_collective(&reqs[0], &results[0], C.uint32_t(n))
	return C.HOSTPING_COLLECTIVE_MAX_STREAMS, int(code), int(results[0].rc), results[0].round_fault != 0, C.GoString(&results[0].err[0])
}

// Collective models all paths under the same load. A contention fault
// halves bandwidth and adds 1 us only while the other RNICs are active.
func (p SimProber) Collective(ctx context.Context, targets []model.LoopbackTarget, small, large uint32) ([]model.PathMeasurement, error) {
	if err := model.CheckCollectiveSize(len(targets)); err != nil {
		return nil, err
	}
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
