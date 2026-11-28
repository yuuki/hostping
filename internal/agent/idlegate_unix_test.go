//go:build unix

package agent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/telemetry"
)

// A gate killed by a signal answered nothing: it is an error, not a denial,
// even though its wait status is non-zero.
func TestRunIdleGateSignaled(t *testing.T) {
	out := runIdleGate(context.Background(), writeGate(t, "kill -TERM $$\nsleep 30"), 5*time.Second)
	if out.reason != telemetry.GateError {
		t.Fatalf("signaled gate: %+v, want error", out)
	}
}

// processGone reports whether pid has exited within wait. A zombie has
// exited: the killed child of a gate is reparented to PID 1 (or a
// subreaper), which may reap it only later, the more so on a loaded machine.
func processGone(pid int, wait time.Duration) bool {
	deadline := time.Now().Add(wait)
	for {
		if err := syscall.Kill(pid, 0); errors.Is(err, syscall.ESRCH) || isZombie(pid) {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// isZombie reports whether /proc says pid has exited and waits to be
// reaped. Without /proc (not Linux) it reports false, and processGone waits
// for the reap.
func isZombie(pid int) bool {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return false
	}
	// The state follows the command name, which is in parentheses and may
	// itself contain ") ".
	i := bytes.LastIndexByte(b, ')')
	return i >= 0 && i+2 < len(b) && b[i+2] == 'Z'
}
