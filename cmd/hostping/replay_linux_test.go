//go:build linux && cgo

package main

import (
	"bytes"
	"encoding/json"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/yuuki/hostping/internal/monitor"
)

func TestReplayHelper(t *testing.T) {
	const good, denied = "0000:01:00.0", "0000:02:00.0"
	if os.Getenv("HOSTPING_TEST_NVML") == "1" {
		if err := replayHelper([]string{denied, good}); err != nil {
			t.Fatal(err)
		}
		return
	}

	// The dynamic loader reads LD_LIBRARY_PATH at process startup.
	for _, missing := range []bool{false, true} {
		dir := t.TempDir()
		args := []string{"-shared", "-fPIC", "-o", filepath.Join(dir, "libnvidia-ml.so.1"), "testdata/nvml.c"}
		if missing {
			args = append(args, "-DOMIT_REPLAYS")
		}
		if out, err := exec.CommandContext(t.Context(), "cc", args...).CombinedOutput(); err != nil {
			t.Fatalf("build test NVML: %v: %s", err, out)
		}
		cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestReplayHelper$")
		cmd.Env = append(os.Environ(), "HOSTPING_TEST_NVML=1", "LD_LIBRARY_PATH="+dir)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("helper: %v: %s", err, out)
		}
		var rows map[string]monitor.ReplayReading
		if err := json.NewDecoder(bytes.NewReader(out)).Decode(&rows); err != nil {
			t.Fatalf("decode: %v: %s", err, out)
		}
		if missing {
			for _, bdf := range []string{good, denied} {
				if r := rows[bdf]; r.Count != nil || r.Problem != "ERROR_FUNCTION_NOT_FOUND" {
					t.Fatalf("missing replay symbol: %+v", r)
				}
			}
			continue
		}
		if r := rows[denied]; r.Count != nil || r.Problem != "No permission" {
			t.Fatalf("denied: %+v", r)
		}
		if r := rows[good]; r.UUID != "GPU-test" || r.Count == nil || *r.Count != math.MaxUint32 || r.Problem != "" {
			t.Fatalf("valid: %+v", r)
		}
	}
}
