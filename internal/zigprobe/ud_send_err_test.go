package zigprobe

import (
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/mutual"
)

// The loop counts a probe by the error Send returns: ErrUnavailable leaves it
// out, ErrNoRoute is a loss it records as a connection failure, and anything
// else is a plain loss. So each failure must match the sentinels listed and
// no other. The codes are the HOSTPING_ERR_* values of include/hostping.h.
func TestUDSendErrDecidesHowTheProbeCounts(t *testing.T) {
	const (
		rcGeneric  = 1
		rcNoDevice = 2
		rcVerbs    = 3
		rcTimeout  = 4
		rcConnect  = 5
		rcPort     = 7
	)
	cases := []struct {
		name        string
		rc          int
		msg         string
		unavailable bool
		noRoute     bool
		text        string
	}{
		{"port, link layers differ", rcPort, "Port: link layers differ (RoCE and InfiniBand)", true, false,
			"mutual probe endpoint unavailable: probe failed: Port: link layers differ (RoCE and InfiniBand)"},
		{"port, no GID", rcPort, "Gid", true, false,
			"mutual probe endpoint unavailable: no active rocev2 gid: Gid"},
		{"port, unknown name", rcPort, "Renamed: some detail", true, false,
			"mutual probe endpoint unavailable: probe failed: Renamed: some detail"},
		// The code decides here, not the name.
		{"port, connect name", rcPort, "Connect", true, false,
			"mutual probe endpoint unavailable: probe failed: Connect"},

		{"connect, no address handle", rcConnect, "Connect", false, true,
			"no route to mutual probe peer: Connect"},
		{"connect, no address handle with detail", rcConnect, "Connect: some detail", false, true,
			"no route to mutual probe peer: Connect: some detail"},

		// The same code without the Connect name is a send that failed.
		{"connect, post failed", rcConnect, "Post", false, false, "probe failed: Post"},
		{"connect, unknown name", rcConnect, "Renamed: some detail", false, false, "probe failed: Renamed: some detail"},
		{"verbs, connect name", rcVerbs, "Connect", false, false, "probe failed: Connect"},
		{"timeout", rcTimeout, "Timeout", false, false, "probe failed: Timeout"},
		{"generic", rcGeneric, "endpoint index out of range", false, false, "probe failed: endpoint index out of range"},
		{"no device", rcNoDevice, "NoDevice: source endpoint not open", false, false,
			model.ErrNoDevice.Error() + ": NoDevice: source endpoint not open"},
		{"unknown code", 99, "Port", false, false, "probe failed: Port"},
		{"no text", rcGeneric, "", false, false, "probe failed: probe failed"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			err := udSendErr(c.rc, c.msg)
			if err == nil {
				t.Fatalf("udSendErr(%d, %q) = nil, want an error", c.rc, c.msg)
			}
			if got := errors.Is(err, mutual.ErrUnavailable); got != c.unavailable {
				t.Errorf("udSendErr(%d, %q) = %v: is ErrUnavailable %v, want %v", c.rc, c.msg, err, got, c.unavailable)
			}
			if got := errors.Is(err, mutual.ErrNoRoute); got != c.noRoute {
				t.Errorf("udSendErr(%d, %q) = %v: is ErrNoRoute %v, want %v", c.rc, c.msg, err, got, c.noRoute)
			}
			if got := err.Error(); got != c.text {
				t.Errorf("udSendErr(%d, %q) reads %q, want %q", c.rc, c.msg, got, c.text)
			}
		})
	}
}
