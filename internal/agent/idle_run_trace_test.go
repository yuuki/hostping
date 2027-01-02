package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/state"
	"github.com/yuuki/hostping/internal/topology"
)

// Traces of the streaks across idle-mode runs, discards and restarts, for the
// model lean/Hostping/IdleRun. See trace_test.go.
//
// The daemon runs on the simulated host and the fake clock of testing/synctest.
// The execution chooses what a poll finds, what a run reads of one memory link,
// and when the daemon stops, is killed, and starts again.

var idleRunTraces = traceSuite[idleRunAction]{
	name: "idle_run",
	header: struct {
		Model    string `json:"model"`
		Flap     int    `json:"flap"`
		Interval int    `json:"interval"`
	}{"idle_run", idleRunFlap, idleRunInterval},
	situations: idleRunSituations,
	start: func(t *testing.T, dir string, seen map[string]int) traceDriver[idleRunAction] {
		return newIdleRunDriver(t, dir, seen)
	},
	bubble: func(t *testing.T, f func(*testing.T)) {
		t.Helper()
		synctest.Test(t, f)
	},
}

// TestIdleRunTraces runs the committed executions again.
func TestIdleRunTraces(t *testing.T) { idleRunTraces.testCommitted(t) }

// TestIdleRunRandomTraces records new ones (make test-traces).
func TestIdleRunRandomTraces(t *testing.T) { idleRunTraces.testRandom(t) }

// idleRunAction is one tick, or the end or the start of the daemon.
type idleRunAction struct {
	Kind    string `json:"kind"`              // tick, stop, crash, start, down
	Poll    string `json:"poll,omitempty"`    // fails, host_idle, host_busy, host_unknown
	Alarm   bool   `json:"alarm"`             // an engine run is asked for
	Reading string `json:"reading,omitempty"` // gray, clean, untested, run_fails
	Reboot  bool   `json:"reboot"`
}

// The sizes of the executions.
const (
	idleRunTick     = time.Minute
	idleRunFlap     = 3
	idleRunInterval = 3
	idleRunOld      = idleRunFlap*idleRunInterval + 1
)

// idleRunLinks are the links of the path from rnic0 to mem0. A slow path grays all
// of them, so they have the same streak: that of the model's link.
var idleRunLinks = []string{"pcie.rnic0", "sw.0", "rp.0", "mem.0"}

// idleRunStreak is the streak of the links, up to the flap window.
func idleRunStreak(gray map[string]int) (int64, error) {
	n := gray[idleRunLinks[0]]
	for _, link := range idleRunLinks {
		if gray[link] != n {
			return 0, fmt.Errorf("the links of one path have different streaks: %v", gray)
		}
	}
	if n > 0 && len(gray) != len(idleRunLinks) {
		return 0, fmt.Errorf("streaks of other links: %v", gray)
	}
	return int64(min(n, idleRunFlap)), nil
}

var idleRunSituations = []string{
	"idle report with a flapping link", "busy report with a flapping link",
	"idle report confirmed", "gray run discarded on a busy host", "gray run discarded on an unclassified host",
	"alarm run held", "failed run", "failed poll while a report is held",
	"stopped with a report held", "killed with a report held",
	"streak restored", "streak restored at the age limit", "busy run that changes no streak", "file of an earlier boot", "file too old",
}

// readingProber is the simulated host on which a run reads the link as the
// execution says.
type readingProber struct {
	sim.Prober
	reading *string
}

func (p readingProber) Loopback(ctx context.Context, n model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	switch {
	case *p.reading == "run_fails":
		return failingProber{}.Loopback(ctx, n, ep, small, large)
	case *p.reading == "untested" && (n.ID == "rnic0" || ep.RootPort == "rp.0" || ep.ID == "mem0"):
		// No path that crosses one of the links is measured.
		return model.PathMeasurement{}, model.ErrNoDevice
	}
	polluted := *p.reading == "gray"
	return pollutedProber{Prober: p.Prober, polluted: &polluted}.Loopback(ctx, n, ep, small, large)
}

type idleRunDriver struct {
	cfg  config.Config
	seen map[string]int

	d       *daemon // nil while the daemon is down
	boot    int
	out     bytes.Buffer
	logs    logLines
	gpus    []model.GPUStatus
	fail    bool
	alarm   bool
	reading string
	written []idleRunReport
}

type idleRunReport struct {
	Mode   model.RunMode     `json:"mode"`
	Causes []model.RootCause `json:"causes"`
}

func (r idleRunReport) flapping() bool {
	return hasFlapping(model.Report{Causes: r.Causes})
}

func newIdleRunDriver(t *testing.T, dir string, seen map[string]int) *idleRunDriver {
	cfg := config.Defaults()
	cfg.StateDir = dir
	cfg.FlapWindow, cfg.IdleInterval = idleRunFlap, idleRunInterval*idleRunTick
	// The alarm starts a run whenever the execution says so.
	cfg.BusyCooldown, cfg.MutualWindow, cfg.BusyInterval = 0, 0, 0
	r := &idleRunDriver{cfg: cfg, seen: seen}
	if err := r.start(); err != nil {
		t.Fatal(err)
	}
	return r
}

// start builds a daemon as Run does, over the state directory of the execution.
func (r *idleRunDriver) start() error {
	g := topology.Fig2()
	w := sim.New(g)
	eng := engine.New(r.cfg, g, readingProber{Prober: sim.Prober{World: w}, reading: &r.reading})
	eng.Logf = nolog
	r.gpus = idleGPUs(g, nil)
	mon := monitor.New(r.cfg, g, flakySampler{StaticSampler: monitor.StaticSampler{GPU: r.gpus}, fail: &r.fail})
	mon.Logf = nolog
	mon.MutualAlarm = func() bool { return r.alarm }
	r.logs = nil
	ps, err := newPersister(r.cfg, g, bootID(fmt.Sprintf("boot-%d", r.boot)), time.Now, r.logs.logf)
	if err != nil {
		return err
	}
	ps.restore(eng, mon)
	r.d = &daemon{
		rig: &rig{g: g, eng: eng, host: simHost{world: w}, mon: mon, logf: nolog},
		rp:  &reporter{format: config.ReportFormatJSON, stdout: &r.out, now: time.Now, logf: nolog},
		ps:  ps, now: mon.Now,
	}
	return nil
}

// next chooses an idle host and a gray link more often, so that streaks grow.
func (r *idleRunDriver) next(rng *rand.Rand) idleRunAction {
	if r.d == nil {
		switch rng.IntN(3) {
		case 0:
			return idleRunAction{Kind: "start"}
		case 1:
			return idleRunAction{Kind: "start", Reboot: coin(rng)}
		default:
			return idleRunAction{Kind: "down"}
		}
	}
	switch n := rng.IntN(10); {
	case n < 5:
		return idleRunAction{Kind: "tick", Poll: "host_idle", Alarm: coin(rng), Reading: "gray"}
	case n < 8:
		return idleRunAction{
			Kind: "tick", Poll: pick(rng, "fails", "host_idle", "host_busy", "host_unknown"), Alarm: coin(rng),
			Reading: pick(rng, "gray", "clean", "untested", "run_fails"),
		}
	case n == 8:
		return idleRunAction{Kind: "stop"}
	default:
		return idleRunAction{Kind: "crash"}
	}
}

func (r *idleRunDriver) step(a *idleRunAction) error {
	r.written = nil
	if (r.d == nil) != (a.Kind == "start" || a.Kind == "down") {
		return fmt.Errorf("%s: the daemon is up: %v", a.Kind, r.d != nil)
	}
	switch a.Kind {
	case "tick":
		return r.tick(*a)
	case "stop":
		if r.d.pending.held {
			r.seen["stopped with a report held"]++
		}
		r.d.ps.shutdown(r.d.eng, &r.d.pending)
		r.d = nil
	case "crash":
		if r.d.pending.held {
			r.seen["killed with a report held"]++
		}
		r.d = nil
	case "start":
		if a.Reboot {
			r.boot++
		}
		if err := r.start(); err != nil {
			return err
		}
		if len(r.d.eng.Gray) > 0 {
			r.seen["streak restored"]++
			if idleRunAge(r.d.ps.cur.LastTest()) == idleRunOld-1 {
				r.seen["streak restored at the age limit"]++
			}
		}
		if r.logs.has("rebooted") {
			r.seen["file of an earlier boot"]++
		}
		if r.logs.has("more than --flap-window") {
			r.seen["file too old"]++
		}
	case "down":
		time.Sleep(idleRunTick)
	default:
		return unknownName("kind", a.Kind)
	}
	return nil
}

func (r *idleRunDriver) tick(a idleRunAction) error {
	if !slices.Contains([]string{"fails", "host_idle", "host_busy", "host_unknown"}, a.Poll) {
		return unknownName("poll", a.Poll)
	}
	if !slices.Contains([]string{"gray", "clean", "untested", "run_fails"}, a.Reading) {
		return unknownName("reading", a.Reading)
	}
	r.alarm, r.reading, r.fail = a.Alarm, a.Reading, a.Poll == "fails"
	for i := range r.gpus {
		r.gpus[i].Idle, r.gpus[i].Unknown = a.Poll == "host_idle", a.Poll == "host_unknown"
	}
	before, grayBefore := r.d.pending, r.d.eng.Gray[idleRunLinks[0]]
	time.Sleep(idleRunTick)
	if !r.d.tick(context.Background()) {
		return errors.New("tick stopped the loop without a shutdown")
	}
	for _, line := range strings.Split(strings.TrimSpace(r.out.String()), "\n") {
		if line == "" {
			continue
		}
		var rep idleRunReport
		if err := json.Unmarshal([]byte(line), &rep); err != nil {
			return err
		}
		r.written = append(r.written, rep)
	}
	r.out.Reset()
	r.note(a.Poll, before, grayBefore)
	return nil
}

// note counts the situations that a tick reached.
func (r *idleRunDriver) note(poll string, before idleHold, grayBefore int) {
	confirmed := false
	for _, rep := range r.written {
		idle := rep.Mode == model.ModeIdle
		confirmed = confirmed || idle
		if idle {
			r.seen["idle report confirmed"]++
		}
		if !idle && r.d.eng.Gray[idleRunLinks[0]] == grayBefore && r.reading != "gray" {
			r.seen["busy run that changes no streak"]++
		}
		if rep.flapping() {
			r.seen[fmt.Sprintf("%s report with a flapping link", rep.Mode)]++
		}
	}
	h := r.d.pending
	if before.held && h.held && r.fail {
		r.seen["failed poll while a report is held"]++
	}
	if before.held && !confirmed && !h.held && grayBefore > before.streaks.Gray[idleRunLinks[0]] {
		switch poll {
		case "host_busy":
			r.seen["gray run discarded on a busy host"]++
		case "host_unknown":
			r.seen["gray run discarded on an unclassified host"]++
		}
	}
	if h.held && h.rep.Trigger == model.TriggerMutualTimeout {
		r.seen["alarm run held"]++
	}
	if r.reading == "run_fails" && poll == "host_idle" && r.alarm && !h.held {
		r.seen["failed run"]++
	}
}

type (
	idleRunState struct {
		Up      bool             `json:"up"`
		Streak  int64            `json:"streak"`
		Held    idleRunHeld      `json:"held"`
		File    idleRunFile      `json:"file"`
		Written []idleRunWritten `json:"written"`
	}
	idleRunHeld struct {
		Held     bool   `json:"held"`
		Trigger  string `json:"trigger"`
		Before   int64  `json:"before"`
		Flapping bool   `json:"flapping"`
		Age      int64  `json:"age"`
	}
	idleRunFile struct {
		Exists   bool  `json:"exists"`
		ThisBoot bool  `json:"this_boot"`
		Streak   int64 `json:"streak"`
		Updated  int64 `json:"updated"`
		LastIdle int64 `json:"last_idle"`
	}
	idleRunWritten struct {
		Idle     bool `json:"idle"`
		Flapping bool `json:"flapping"`
	}
)

func (r *idleRunDriver) observe() (any, error) {
	out := idleRunState{Up: r.d != nil, Held: idleRunHeld{Trigger: "idle"}, Written: []idleRunWritten{}}
	var err error
	if r.d != nil {
		if out.Streak, err = idleRunStreak(r.d.eng.Gray); err != nil {
			return nil, err
		}
		if h := r.d.pending; h.held {
			out.Held = idleRunHeld{Held: true, Trigger: "idle", Flapping: hasFlapping(h.rep), Age: idleRunAge(runEnd(h.rep))}
			if h.rep.Trigger != model.TriggerIdle {
				out.Held.Trigger = "alarm"
			}
			if out.Held.Before, err = idleRunStreak(h.streaks.Gray); err != nil {
				return nil, err
			}
		}
	}
	for _, rep := range r.written {
		out.Written = append(out.Written, idleRunWritten{Idle: rep.Mode == model.ModeIdle, Flapping: rep.flapping()})
	}
	out.File, err = r.file()
	return out, err
}

// file is the state file on disk.
func (r *idleRunDriver) file() (idleRunFile, error) {
	boot := fmt.Sprintf("boot-%d", r.boot)
	f := state.File{BootID: boot}
	b, err := os.ReadFile(filepath.Join(r.cfg.StateDir, state.FileName))
	exists := err == nil
	if exists {
		err = json.Unmarshal(b, &f)
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return idleRunFile{}, err
	}
	streak, err := idleRunStreak(f.Gray)
	return idleRunFile{
		Exists: exists, ThisBoot: f.BootID == boot, Streak: streak,
		Updated: idleRunAge(f.GrayUpdatedAt), LastIdle: idleRunAge(f.LastIdleEnd),
	}, err
}

// idleRunAge is the ticks since at, up to the age that is too old to matter,
// which also stands for "never".
func idleRunAge(at time.Time) int64 {
	if at.IsZero() {
		return idleRunOld
	}
	return min(int64(time.Since(at)/idleRunTick), idleRunOld)
}
