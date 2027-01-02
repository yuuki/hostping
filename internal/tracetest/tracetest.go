// Package tracetest records executions of the implementation for the formal
// models in specs/: a test drives the real code with random choices and writes
// down each step, with what it chose and what it saw. The transition function
// that the theorems of the model are about then replays the steps (make
// test-traces). Only tests import this package. See specs/README.md.
package tracetest

import (
	"bytes"
	"encoding/json"
	"flag"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"testing"
)

var update = flag.Bool("update", false, "choose the executions in specs/traces anew from the current behaviour")

const (
	steps = 40
	// minCommitted is how many executions of a model are in specs/traces at the
	// least, also when fewer reach every situation: each finds other faults.
	minCommitted = 6
	// candidates is how many are tried to choose those from.
	candidates = 500
)

// Suite is a model with the implementation that it describes.
type Suite struct {
	// Model is the name of the model, and that of its file of executions.
	Model string
	// Params are the parameters of the model.
	Params map[string]int
	// Situations have to occur: otherwise a pass could mean that nothing
	// interesting happened.
	Situations []string
	// Record runs the implementation for this many steps, which rng chooses. It
	// returns a line for each, and counts the situations that it reached.
	Record func(t *testing.T, rng *rand.Rand, steps int, seen map[string]int) []any
}

// TestCommitted compares what the implementation does now with the committed
// executions, which CI replays on the model. After a change of behaviour that is
// meant, choose them anew with -update and run make test-traces.
func (s Suite) TestCommitted(t *testing.T, dir string) {
	file := filepath.Join(dir, s.Model+".ndjson")
	if *update {
		if err := os.WriteFile(file, s.choose(t), 0o644); err != nil { //nolint:gosec // G306: a file of the repository
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]int{}
	var got bytes.Buffer
	for line := range bytes.Lines(want) {
		var header struct{ Seed *uint64 }
		if err := json.Unmarshal(line, &header); err != nil {
			t.Fatalf("%s: %v", file, err)
		}
		if header.Seed != nil {
			s.record(t, &got, *header.Seed, seen)
		}
	}
	s.require(t, seen)
	gotLines, wantLines := bytes.Split(got.Bytes(), []byte("\n")), bytes.Split(want, []byte("\n"))
	if len(gotLines) != len(wantLines) {
		t.Errorf("%s: %d lines, want %d", file, len(wantLines), len(gotLines))
	}
	for i := range min(len(gotLines), len(wantLines)) {
		if !bytes.Equal(gotLines[i], wantLines[i]) {
			t.Fatalf("%s:%d: the implementation behaves differently now\n got %s\nwant %s\n"+
				"If that is meant, choose the executions anew with -update and run make test-traces.", file, i+1, gotLines[i], wantLines[i])
		}
	}
}

// choose returns a few executions that reach every situation.
func (s Suite) choose(t *testing.T) []byte {
	t.Helper()
	var out bytes.Buffer
	reached := map[string]int{}
	for seed, n := uint64(0), 0; seed < candidates && (n < minCommitted || len(s.missing(reached)) > 0); seed++ {
		seen := map[string]int{}
		var execution bytes.Buffer
		s.record(t, &execution, seed, seen)
		if missing := s.missing(reached); n < minCommitted || slices.ContainsFunc(missing, func(situation string) bool { return seen[situation] > 0 }) {
			out.Write(execution.Bytes())
			for situation, count := range seen {
				reached[situation] += count
			}
			n++
		}
	}
	return out.Bytes()
}

// TestFresh writes new executions to HOSTPING_TRACE_DIR, for the replay that
// follows: HOSTPING_TRACES says how many, from HOSTPING_TRACE_SEED on.
func (s Suite) TestFresh(t *testing.T) {
	dir := os.Getenv("HOSTPING_TRACE_DIR")
	if dir == "" {
		t.Skip("run make test-traces")
	}
	n, err := strconv.Atoi(os.Getenv("HOSTPING_TRACES"))
	if err != nil || n <= 0 {
		t.Fatalf("HOSTPING_TRACES=%q: want a positive number", os.Getenv("HOSTPING_TRACES"))
	}
	seed, err := strconv.ParseUint(os.Getenv("HOSTPING_TRACE_SEED"), 10, 64)
	if err != nil {
		t.Fatalf("HOSTPING_TRACE_SEED: %v", err)
	}
	seen := map[string]int{}
	var out bytes.Buffer
	for i := range n {
		s.record(t, &out, seed+uint64(i), seen)
	}
	s.require(t, seen)
	if err := os.WriteFile(filepath.Join(dir, s.Model+".ndjson"), out.Bytes(), 0o600); err != nil { //nolint:gosec // G703: the directory that make test-traces names
		t.Fatal(err)
	}
}

// record appends the execution of a seed to out: a line with the model, its
// parameters and the seed, and then the steps.
func (s Suite) record(t *testing.T, out *bytes.Buffer, seed uint64, seen map[string]int) {
	t.Helper()
	header := map[string]any{"model": s.Model, "seed": seed}
	for name, value := range s.Params {
		header[name] = value
	}
	lines := s.Record(t, rand.New(rand.NewPCG(seed, 0)), steps, seen) //nolint:gosec // G404: choices of a test
	enc := json.NewEncoder(out)
	for _, line := range slices.Insert(lines, 0, any(header)) {
		if err := enc.Encode(line); err != nil {
			t.Fatal(err)
		}
	}
}

// missing are the situations that seen does not count.
func (s Suite) missing(seen map[string]int) []string {
	return slices.DeleteFunc(slices.Clone(s.Situations), func(situation string) bool { return seen[situation] > 0 })
}

// require fails the test if the executions missed a situation.
func (s Suite) require(t *testing.T, seen map[string]int) {
	t.Helper()
	for _, situation := range s.Situations {
		t.Logf("%6d  %s", seen[situation], situation)
	}
	for _, situation := range s.missing(seen) {
		t.Errorf("no execution reached: %s", situation)
	}
}

// Pick is a random element of a list.
func Pick[T any](rng *rand.Rand, from ...T) T { return from[rng.IntN(len(from))] }
