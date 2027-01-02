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
	"github.com/yuuki/hostping/internal/tracetest"
)

// The streaks across idle-mode runs, discards and restarts against the formal
// model specs/Hostping/IdleRun: random polls, runs, stops and starts drive the
// daemon's tick, its state file and its monitor, and each step is written down
// with what it left. The model replays them. See specs/README.md.
//
// The daemon runs on the simulated host and the fake clock of testing/synctest.
// The test chooses what a poll finds, what a run reads of one memory link, and
// when the daemon stops, is killed, and starts again.

var idleRunSuite = tracetest.Suite{
	Model:      "idle_run",
	Params:     map[string]int{"flap": idleRunFlap, "interval": idleRunInterval},
	Situations: idleRunSituations,
	Record: func(t *testing.T, rng *rand.Rand, steps int, seen map[string]int) []any {
		t.Helper()
		dir := t.TempDir()
		var lines []any
		synctest.Test(t, func(t *testing.T) {
			r := newIdleRunDriver(t, dir, seen)
			r.start()
			for range steps {
				lines = append(lines, r.take(rng))
			}
		})
		return lines
	},
}

// TestIdleRunTraces compares the daemon with the committed executions.
func TestIdleRunTraces(t *testing.T) { idleRunSuite.TestCommitted(t, "../../specs/traces") }

// TestIdleRunFreshTraces records new executions (make test-traces).
func TestIdleRunFreshTraces(t *testing.T) { idleRunSuite.TestFresh(t) }

// idleRunStep is a tick of the daemon, or its end or start: what the test chose,
// and what the daemon wrote and keeps. The times are in ticks.
type idleRunStep struct {
	Action  string `json:"action"`
	Poll    string `json:"poll,omitempty"`
	Alarm   bool   `json:"alarm"`
	Reading string `json:"reading,omitempty"`
	Reboot  bool   `json:"reboot"`

	Up      bool           `json:"up"`
	Streak  int64          `json:"streak"`
	Held    idleRunHeld    `json:"held"`
	File    idleRunFile    `json:"file"`
	Written []idleRunWrote `json:"written"`
}

type idleRunHeld struct {
	Held     bool   `json:"held"`
	Trigger  string `json:"trigger"`
	Before   int64  `json:"before"`
	Flapping bool   `json:"flapping"`
	Age      int64  `json:"age"`
}

type idleRunFile struct {
	Present  bool  `json:"present"`
	ThisBoot bool  `json:"thisBoot"`
	Streak   int64 `json:"streak"`
	Updated  int64 `json:"updated"`
	LastIdle int64 `json:"lastIdle"`
}

type idleRunWrote struct {
	Idle     bool `json:"idle"`
	Flapping bool `json:"flapping"`
}

// The parameters of the executions.
const (
	idleRunTick     = time.Minute
	idleRunFlap     = 3
	idleRunInterval = 3
	idleRunOld      = idleRunFlap*idleRunInterval + 1
)

// idleRunLinks are the links of the path from rnic0 to mem0. A slow path grays all
// of them, so they have the same streak: that of the model's link.
var idleRunLinks = []string{"pcie.rnic0", "sw.0", "rp.0", "mem.0"}

// streakOf is the streak of the links, up to the flap window.
func (r *idleRunDriver) streakOf(gray map[string]int) int64 {
	r.t.Helper()
	n := gray[idleRunLinks[0]]
	for _, link := range idleRunLinks {
		if gray[link] != n {
			r.t.Fatalf("the links of one path have different streaks: %v", gray)
		}
	}
	if n > 0 && len(gray) != len(idleRunLinks) {
		r.t.Fatalf("streaks of other links: %v", gray)
	}
	return int64(min(n, idleRunFlap))
}

var idleRunSituations = []string{
	"idle report with a flapping link", "busy report with a flapping link",
	"idle report confirmed", "gray run discarded on a busy host", "gray run discarded on an unclassified host",
	"alarm run held", "failed run", "failed poll while a report is held",
	"stopped with a report held", "killed with a report held",
	"streak restored", "streak restored at the age limit", "busy run that changes no streak", "file of an earlier boot", "file too old",
}

// readingProber is the simulated host on which a run reads the link as the
// test says.
type readingProber struct {
	sim.Prober
	reading *string
}

func (p readingProber) Loopback(ctx context.Context, n model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	switch {
	case *p.reading == "runFails":
		return failingProber{}.Loopback(ctx, n, ep, small, large)
	case *p.reading == "untested" && (n.ID == "rnic0" || ep.RootPort == "rp.0" || ep.ID == "mem0"):
		// No path that crosses one of the links is measured.
		return model.PathMeasurement{}, model.ErrNoDevice
	}
	polluted := *p.reading == "gray"
	return pollutedProber{Prober: p.Prober, polluted: &polluted}.Loopback(ctx, n, ep, small, large)
}

type idleRunDriver struct {
	t    *testing.T
	cfg  config.Config
	seen map[string]int

	d       *daemon // nil while the daemon is down
	boot    int
	down    int // the ticks until it starts again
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
	// The alarm starts a run on any poll that can.
	cfg.BusyCooldown, cfg.MutualWindow, cfg.BusyInterval = 0, 0, 0
	return &idleRunDriver{t: t, cfg: cfg, seen: seen}
}

// start builds a daemon as Run does, over the same state directory each time.
func (r *idleRunDriver) start() {
	r.t.Helper()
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
		r.t.Fatal(err)
	}
	ps.restore(eng, mon)
	r.d = &daemon{
		rig: &rig{g: g, eng: eng, host: simHost{world: w}, mon: mon, logf: nolog},
		rp:  &reporter{format: config.ReportFormatJSON, stdout: &r.out, now: time.Now, logf: nolog},
		ps:  ps, now: mon.Now,
	}
}

// take chooses and runs one step.
func (r *idleRunDriver) take(rng *rand.Rand) idleRunStep {
	r.t.Helper()
	r.written = nil
	var step idleRunStep
	if r.d != nil {
		step.Action = tracetest.Pick(rng, "tick", "tick", "tick", "tick", "tick", "tick", "tick", "tick", "tick", "tick", "stop", "stop", "crash")
	} else {
		step.Action = "start"
		if r.down > 0 {
			step.Action = "stayDown"
			r.down--
		}
	}
	if step.Action == "stop" || step.Action == "crash" {
		// Often a restart, and now and then longer than a file counts.
		r.down = max(0, rng.IntN(2*idleRunOld)-idleRunOld+2)
	}
	switch step.Action {
	case "tick":
		// Mostly gray runs on an idle host, so that streaks get long.
		step.Poll, step.Reading, step.Alarm = "hostIdle", "gray", tracetest.Pick(rng, true, false)
		if rng.IntN(8) < 3 {
			step.Poll = tracetest.Pick(rng, "pollFails", "hostIdle", "hostBusy", "hostUnknown")
			step.Reading = tracetest.Pick(rng, "gray", "clean", "untested", "runFails")
		}
		r.tick(step)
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
		step.Reboot = rng.IntN(5) == 0
		if step.Reboot {
			r.boot++
		}
		r.start()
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
	case "stayDown":
		time.Sleep(idleRunTick)
	}
	r.observe(&step)
	return step
}

func (r *idleRunDriver) tick(step idleRunStep) {
	r.t.Helper()
	r.reading, r.alarm, r.fail = step.Reading, step.Alarm, step.Poll == "pollFails"
	for i := range r.gpus {
		r.gpus[i].Idle, r.gpus[i].Unknown = step.Poll == "hostIdle", step.Poll == "hostUnknown"
	}
	before, grayBefore := r.d.pending, r.d.eng.Gray[idleRunLinks[0]]
	time.Sleep(idleRunTick)
	if !r.d.tick(context.Background()) {
		r.t.Fatal("tick stopped the loop without a shutdown")
	}
	for _, line := range strings.Split(strings.TrimSpace(r.out.String()), "\n") {
		if line == "" {
			continue
		}
		var rep idleRunReport
		if err := json.Unmarshal([]byte(line), &rep); err != nil {
			r.t.Fatal(err)
		}
		r.written = append(r.written, rep)
	}
	r.out.Reset()
	r.note(step.Poll, before, grayBefore)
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
		case "hostBusy":
			r.seen["gray run discarded on a busy host"]++
		case "hostUnknown":
			r.seen["gray run discarded on an unclassified host"]++
		}
	}
	if h.held && h.rep.Trigger == model.TriggerMutualTimeout {
		r.seen["alarm run held"]++
	}
	if r.reading == "runFails" && poll == "hostIdle" && r.alarm && !h.held {
		r.seen["failed run"]++
	}
}

// observe writes down what the step wrote and left.
func (r *idleRunDriver) observe(step *idleRunStep) {
	r.t.Helper()
	step.Up, step.Held.Trigger, step.File, step.Written = r.d != nil, "idle", r.file(), []idleRunWrote{}
	for _, rep := range r.written {
		step.Written = append(step.Written, idleRunWrote{Idle: rep.Mode == model.ModeIdle, Flapping: rep.flapping()})
	}
	if r.d == nil {
		return
	}
	step.Streak = r.streakOf(r.d.eng.Gray)
	if h := r.d.pending; h.held {
		step.Held = idleRunHeld{
			Held: true, Trigger: "idle", Before: r.streakOf(h.streaks.Gray), Flapping: hasFlapping(h.rep), Age: idleRunAge(runEnd(h.rep)),
		}
		if h.rep.Trigger != model.TriggerIdle {
			step.Held.Trigger = "alarm"
		}
	}
}

// file is the state file on disk.
func (r *idleRunDriver) file() idleRunFile {
	r.t.Helper()
	boot := fmt.Sprintf("boot-%d", r.boot)
	f := state.File{BootID: boot}
	b, err := os.ReadFile(filepath.Join(r.cfg.StateDir, state.FileName))
	present := err == nil
	if present {
		err = json.Unmarshal(b, &f)
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		r.t.Fatal(err)
	}
	return idleRunFile{
		Present: present, ThisBoot: f.BootID == boot, Streak: r.streakOf(f.Gray),
		Updated: idleRunAge(f.GrayUpdatedAt), LastIdle: idleRunAge(f.LastIdleEnd),
	}
}

// idleRunAge is the ticks since at, up to the age that is too old to matter,
// which also stands for "never".
func idleRunAge(at time.Time) int64 {
	if at.IsZero() {
		return idleRunOld
	}
	return min(int64(time.Since(at)/idleRunTick), idleRunOld)
}
