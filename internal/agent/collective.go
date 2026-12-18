package agent

import (
	"context"
	"fmt"
	"time"

	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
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
	if len(rt.g.RNICs) < 2 {
		return model.Report{}, fmt.Errorf("--collective-stress needs at least two RNICs")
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
