package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	quintconnect "github.com/senna-lang/quint-connect-go"
	"github.com/senna-lang/quint-connect-go/mbt"

	"github.com/yuuki/hostping/internal/config"
	"github.com/yuuki/hostping/internal/engine"
	"github.com/yuuki/hostping/internal/mbttest"
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/monitor"
	"github.com/yuuki/hostping/internal/sim"
	"github.com/yuuki/hostping/internal/state"
	"github.com/yuuki/hostping/internal/topology"
)

// Model-based test of the streaks across idle-mode runs, discards and restarts:
// executions of the Quint model specs/idle_run.qnt are replayed against the
// daemon's tick, its state file and its monitor, and their state is compared with
// the model's after every step. See specs/README.md.
//
// The daemon runs on the simulated host and the fake clock of testing/synctest.
// The execution chooses what a poll finds, what a run reads of one memory link,
// and when the daemon stops, is killed, and starts again.

var idleRunSuite = mbttest.Suite{
	Model:     "../../specs/idle_run.qnt",
	Dir:       "testdata/idle_run",
	Observe:   []string{"up", "streak", "held", "file", "written"},
	Instances: []mbttest.Instance{{Name: "replayed", Situations: idleRunSituations}},
	Replay: func(t *testing.T, _ mbttest.Instance, opts mbt.Options) map[string]int {
		t.Helper()
		seen := map[string]int{}
		dir := t.TempDir()
		synctest.Test(t, func(t *testing.T) {
			n := 0
			mbt.Run(t, func() quintconnect.Driver {
				n++
				return newIdleRunDriver(t, filepath.Join(dir, fmt.Sprint(n)), seen)
			}, opts)
		})
		return seen
	},
}

// TestIdleRunTraces replays the committed executions of the model.
func TestIdleRunTraces(t *testing.T) { idleRunSuite.TestTraces(t) }

// TestIdleRunModel samples fresh executions (make test-mbt).
func TestIdleRunModel(t *testing.T) { idleRunSuite.TestModel(t) }

// TestUpdateIdleRunTraces chooses the committed executions anew (make
// update-mbt-traces).
func TestUpdateIdleRunTraces(t *testing.T) { idleRunSuite.Update(t) }

// The constants of the instance "replayed".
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
	case *p.reading == "RunFails":
		return failingProber{}.Loopback(ctx, n, ep, small, large)
	case *p.reading == "Untested" && (n.ID == "rnic0" || ep.RootPort == "rp.0" || ep.ID == "mem0"):
		// No path that crosses one of the links is measured.
		return model.PathMeasurement{}, model.ErrNoDevice
	}
	polluted := *p.reading == "Gray"
	return pollutedProber{Prober: p.Prober, polluted: &polluted}.Loopback(ctx, n, ep, small, large)
}

type idleRunDriver struct {
	t    *testing.T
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
	return &idleRunDriver{t: t, cfg: cfg, seen: seen}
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

// Step implements quintconnect.Driver.
func (r *idleRunDriver) Step(action string, picks map[string]quintconnect.Value) error {
	r.written = nil
	switch action {
	case "init":
		return r.start()
	case "daemonTick", "idleTick", "likelyTick":
		return r.tick(picks)
	case "stopDaemon":
		if r.d.pending.held {
			r.seen["stopped with a report held"]++
		}
		r.d.ps.shutdown(r.d.eng, &r.d.pending)
		r.d = nil
	case "crashDaemon":
		if r.d.pending.held {
			r.seen["killed with a report held"]++
		}
		r.d = nil
	case "startDaemon":
		if reboot, ok := picks["reboot"].AsBool(); !ok {
			return fmt.Errorf("%s: incomplete picks %v", action, picks)
		} else if reboot {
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
	case "stayDown":
		time.Sleep(idleRunTick)
	default:
		return fmt.Errorf("unknown action %q", action)
	}
	return nil
}

func (r *idleRunDriver) tick(picks map[string]quintconnect.Value) error {
	poll, err := mbttest.Tag(picks, "poll")
	if err != nil {
		return err
	}
	if r.reading, err = mbttest.Tag(picks, "reading"); err != nil {
		return err
	}
	var ok bool
	if r.alarm, ok = picks["alarm"].AsBool(); !ok {
		return fmt.Errorf("incomplete picks %v", picks)
	}
	r.fail = poll == "PollFails"
	for i := range r.gpus {
		r.gpus[i].Idle, r.gpus[i].Unknown = poll == "HostIdle", poll == "HostUnknown"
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
	r.note(poll, before, grayBefore)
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
		if !idle && r.d.eng.Gray[idleRunLinks[0]] == grayBefore && r.reading != "Gray" {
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
		case "HostBusy":
			r.seen["gray run discarded on a busy host"]++
		case "HostUnknown":
			r.seen["gray run discarded on an unclassified host"]++
		}
	}
	if h.held && h.rep.Trigger == model.TriggerMutualTimeout {
		r.seen["alarm run held"]++
	}
	if r.reading == "RunFails" && poll == "HostIdle" && r.alarm && !h.held {
		r.seen["failed run"]++
	}
}

// Observe implements quintconnect.Driver.
func (r *idleRunDriver) Observe() (map[string]quintconnect.Value, error) {
	trigger, heldBefore, heldAge := "Idle", int64(0), int64(0)
	var h idleHold
	var streak int64
	if r.d != nil {
		h = r.d.pending
		var err error
		if streak, err = idleRunStreak(r.d.eng.Gray); err != nil {
			return nil, err
		}
		if h.held {
			if h.rep.Trigger != model.TriggerIdle {
				trigger = "Alarm"
			}
			if heldBefore, err = idleRunStreak(h.streaks.Gray); err != nil {
				return nil, err
			}
			heldAge = idleRunAge(runEnd(h.rep))
		}
	}
	var written []quintconnect.Value
	for _, rep := range r.written {
		written = append(written, quintconnect.Record(map[string]quintconnect.Value{
			"idle": quintconnect.Bool(rep.Mode == model.ModeIdle), "flapping": quintconnect.Bool(rep.flapping()),
		}))
	}
	file, err := r.file()
	if err != nil {
		return nil, err
	}
	return map[string]quintconnect.Value{
		"up": quintconnect.Bool(r.d != nil), "streak": quintconnect.Int64(streak),
		"held": quintconnect.Record(map[string]quintconnect.Value{
			"held": quintconnect.Bool(h.held), "trigger": mbttest.Variant(trigger), "before": quintconnect.Int64(heldBefore),
			"flapping": quintconnect.Bool(h.held && hasFlapping(h.rep)), "age": quintconnect.Int64(heldAge),
		}),
		"file": file, "written": quintconnect.List(written...),
	}, nil
}

// file is the state file on disk.
func (r *idleRunDriver) file() (quintconnect.Value, error) {
	f := state.File{BootID: fmt.Sprintf("boot-%d", r.boot)}
	b, err := os.ReadFile(filepath.Join(r.cfg.StateDir, state.FileName))
	exists := err == nil
	if exists {
		err = json.Unmarshal(b, &f)
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return quintconnect.Value{}, err
	}
	streak, err := idleRunStreak(f.Gray)
	if err != nil {
		return quintconnect.Value{}, err
	}
	return quintconnect.Record(map[string]quintconnect.Value{
		"exists": quintconnect.Bool(exists), "thisBoot": quintconnect.Bool(f.BootID == fmt.Sprintf("boot-%d", r.boot)),
		"streak":  quintconnect.Int64(streak),
		"updated": quintconnect.Int64(idleRunAge(f.GrayUpdatedAt)), "lastIdle": quintconnect.Int64(idleRunAge(f.LastIdleEnd)),
	}), nil
}

// idleRunAge is the ticks since at, up to the age that is too old to matter,
// which also stands for "never".
func idleRunAge(at time.Time) int64 {
	if at.IsZero() {
		return idleRunOld
	}
	return min(int64(time.Since(at)/idleRunTick), idleRunOld)
}
