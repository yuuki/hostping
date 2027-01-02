package agent

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"testing"
	"time"
)

// Traces of the daemon loop for the formal models in lean/. A test drives the
// real tick with a sequence of actions and writes what the daemon then shows,
// one line of JSON per step. The Lean program `replay` runs the same actions
// through the transition function that the theorems are about, and compares
// every state (make test-traces, lean/README.md).
//
// testdata/traces has a few executions of each model that Lean has replayed.
// Plain go test runs their actions again and compares every line, so a change of
// the daemon's behaviour shows without Lean.

var update = flag.Bool("update", false, "choose the executions in testdata/traces anew; then run make test-traces")

const (
	traceSteps = 40
	// minCommitted is how many executions of a model are committed at the least,
	// also when fewer reach every situation: each finds other faults.
	minCommitted = 6
	// sampledForUpdate is how many executions -update chooses from.
	sampledForUpdate = 300
)

// traceDriver is the daemon of one execution.
type traceDriver[A any] interface {
	// step does one action. It fills in what the daemon made of it.
	step(action *A) error
	// observe is what the model is compared with.
	observe() (any, error)
	// next chooses an action that the environment can take.
	next(rng *rand.Rand) A
}

// traceSuite is a model whose traces are recorded.
type traceSuite[A any] struct {
	name   string
	header any
	// start sets up the daemon of an execution, over the state directory dir.
	start func(t *testing.T, dir string, seen map[string]int) traceDriver[A]
	// situations have to occur: otherwise a pass could mean that nothing
	// interesting happened.
	situations []string
	// bubble runs the executions; nil runs them as they are.
	bubble func(t *testing.T, f func(t *testing.T))
}

type traceLine[A any] struct {
	Action *A              `json:"action,omitempty"`
	State  json.RawMessage `json:"state,omitempty"`
	End    *struct{}       `json:"end,omitempty"`
}

// execution is one recorded execution.
type execution struct {
	lines []byte
	seen  map[string]int
}

// run drives one daemon. choose returns the next action, or false at the end.
func (s traceSuite[A]) run(t *testing.T, dir string, choose func(d traceDriver[A]) (A, bool)) execution {
	t.Helper()
	out := execution{seen: map[string]int{}}
	emit := func(line any) {
		raw, err := json.Marshal(line)
		if err != nil {
			t.Fatal(err)
		}
		out.lines = append(append(out.lines, raw...), '\n')
	}
	d := s.start(t, dir, out.seen)
	observe := func(action *A) {
		state, err := d.observe()
		if err != nil {
			t.Fatalf("%v, after\n%s", err, out.lines)
		}
		raw, err := json.Marshal(state)
		if err != nil {
			t.Fatal(err)
		}
		emit(traceLine[A]{Action: action, State: raw})
	}
	emit(s.header)
	observe(nil)
	for {
		action, ok := choose(d)
		if !ok {
			break
		}
		if err := d.step(&action); err != nil {
			t.Fatalf("%+v: %v, after\n%s", action, err, out.lines)
		}
		observe(&action)
	}
	emit(traceLine[A]{End: &struct{}{}})
	return out
}

// sample runs the n-th random execution of a seed.
func (s traceSuite[A]) sample(t *testing.T, dir string, seed, n uint64) execution {
	rng := rand.New(rand.NewPCG(seed, n))
	left := traceSteps
	return s.run(t, filepath.Join(dir, strconv.FormatUint(n, 10)), func(d traceDriver[A]) (A, bool) {
		left--
		if left < 0 {
			var none A
			return none, false
		}
		return d.next(rng), true
	})
}

func (s traceSuite[A]) file() string { return filepath.Join("testdata", "traces", s.name+".ndjson") }

func (s traceSuite[A]) inBubble(t *testing.T, f func(t *testing.T)) {
	t.Helper()
	if s.bubble == nil {
		f(t)
		return
	}
	s.bubble(t, f)
}

// testCommitted runs the actions of the committed executions again. Together
// they must reach every situation.
func (s traceSuite[A]) testCommitted(t *testing.T) {
	if *update {
		s.choose(t)
	}
	raw, err := os.ReadFile(s.file())
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	seen := map[string]int{}
	s.inBubble(t, func(t *testing.T) {
		lines := bytes.SplitAfter(raw, []byte("\n"))
		for n := 0; len(lines) > 1; n++ {
			end := slices.IndexFunc(lines, func(l []byte) bool { return bytes.HasPrefix(l, []byte(`{"end"`)) })
			if end < 2 {
				t.Fatalf("%s: execution %d has no end", s.file(), n+1)
			}
			var actions []A
			for _, l := range lines[2:end] {
				var line traceLine[A]
				if err := json.Unmarshal(l, &line); err != nil || line.Action == nil {
					t.Fatalf("%s: no action in %s: %v", s.file(), l, err)
				}
				actions = append(actions, *line.Action)
			}
			got := s.run(t, filepath.Join(dir, strconv.Itoa(n)), func(traceDriver[A]) (A, bool) {
				var next A
				if len(actions) == 0 {
					return next, false
				}
				next, actions = actions[0], actions[1:]
				return next, true
			})
			gotLines := bytes.SplitAfter(got.lines, []byte("\n"))
			for i, want := range lines[:end+1] {
				if !bytes.Equal(gotLines[i], want) {
					t.Errorf("%s: execution %d, step %d: the daemon no longer does what the model does\n got %swant %s"+
						"If that is meant, change the model in lean/ and its proofs, and run make update-traces.", s.file(), n+1, i-1, gotLines[i], want)
					break
				}
			}
			for situation, count := range got.seen {
				seen[situation] += count
			}
			lines = lines[end+1:]
		}
	})
	s.requireSituations(t, seen)
}

// testRandom records random executions for Lean: HOSTPING_TRACES of them, in
// HOSTPING_TRACE_DIR. HOSTPING_TRACE_SEED repeats a run.
func (s traceSuite[A]) testRandom(t *testing.T) {
	out := os.Getenv("HOSTPING_TRACE_DIR")
	if out == "" {
		t.Skip("set HOSTPING_TRACE_DIR, or run make test-traces")
	}
	count := traceNumber(t, "HOSTPING_TRACES", 1000)
	seed := traceNumber(t, "HOSTPING_TRACE_SEED", uint64(time.Now().UnixNano()))
	t.Logf("HOSTPING_TRACE_SEED=%d", seed)
	f, err := os.Create(filepath.Join(out, s.name+".ndjson"))
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	seen := map[string]int{}
	s.inBubble(t, func(t *testing.T) {
		for n := range count {
			e := s.sample(t, dir, seed, n)
			if _, err := f.Write(e.lines); err != nil {
				t.Fatal(err)
			}
			for situation, k := range e.seen {
				seen[situation] += k
			}
		}
	})
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	if count >= 1000 { // fewer can miss a rare one
		s.requireSituations(t, seen)
	}
}

// choose writes a small choice of random executions that reaches every
// situation.
func (s traceSuite[A]) choose(t *testing.T) {
	var all []execution
	dir := t.TempDir()
	s.inBubble(t, func(t *testing.T) {
		for n := range uint64(sampledForUpdate) {
			all = append(all, s.sample(t, dir, 1, n))
		}
	})
	var out []byte
	missing := slices.Clone(s.situations)
	for n := 0; len(missing) > 0 || n < minCommitted; n++ {
		// The execution that reaches the most of what is missing.
		reaches := func(e execution) int {
			k := 0
			for _, situation := range missing {
				k += min(e.seen[situation], 1)
			}
			return k
		}
		best := 0
		for i, e := range all {
			if reaches(e) > reaches(all[best]) {
				best = i
			}
		}
		if len(missing) > 0 && reaches(all[best]) == 0 {
			t.Fatalf("no execution reached: %v", missing)
		}
		missing = slices.DeleteFunc(missing, func(situation string) bool { return all[best].seen[situation] > 0 })
		out = append(out, all[best].lines...)
		all = slices.Delete(all, best, best+1)
	}
	if err := os.WriteFile(s.file(), out, 0o644); err != nil {
		t.Fatal(err)
	}
}

func (s traceSuite[A]) requireSituations(t *testing.T, seen map[string]int) {
	t.Helper()
	for _, situation := range s.situations {
		if seen[situation] == 0 {
			t.Errorf("no execution reached: %s", situation)
		}
		t.Logf("%6d  %s", seen[situation], situation)
	}
}

// traceNumber is the positive number in an environment variable, or unset
// without the variable. Anything else fails the test: it must not pass without an
// execution.
func traceNumber(t *testing.T, name string, unset uint64) uint64 {
	t.Helper()
	value, ok := os.LookupEnv(name)
	if !ok || value == "" {
		return unset
	}
	n, err := strconv.ParseUint(value, 10, 64)
	if err != nil || n == 0 {
		t.Fatalf("%s=%q: want a positive number", name, value)
	}
	return n
}

// pick is one of xs.
func pick[T any](rng *rand.Rand, xs ...T) T { return xs[rng.IntN(len(xs))] }

func coin(rng *rand.Rand) bool { return rng.IntN(2) == 0 }

// unknownName is the error for a name in a trace that the driver does not know.
func unknownName(field, name string) error { return fmt.Errorf("unknown %s %q", field, name) }
