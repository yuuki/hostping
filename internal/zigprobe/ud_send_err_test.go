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
// no other.
func TestUDSendErrDecidesHowTheProbeCounts(t *testing.T) {
	cases := []struct {
		name        string
		rc          int
		msg         string
		unavailable bool
		noRoute     bool
		text        string
	}{
		{"port, no GID", rcPort, "Gid", true, false,
			"mutual probe endpoint unavailable: no active rocev2 gid: Gid"},
		{"port, no LID", rcNoLID, "NoLid: some detail", true, false,
			"mutual probe endpoint unavailable: infiniband port has no lid: NoLid: some detail"},
		{"port, not active", rcPortNotActive, "PortDown: some detail", true, false,
			"mutual probe endpoint unavailable: infiniband port not active: PortDown: some detail"},
		{"port, link layers differ", rcPortUnusable, "Port: link layers differ (RoCE and InfiniBand)", true, false,
			"mutual probe endpoint unavailable: probe failed: Port: link layers differ (RoCE and InfiniBand)"},
		{"device query", rcDeviceQuery, "Device: errno=5", true, false,
			"mutual probe endpoint unavailable: probe failed: Device: errno=5"},
		{"no route", rcNoRoute, "Connect", false, true, "no route to mutual probe peer: Connect"},
		// The code decides, not the name.
		{"no route, unknown name", rcNoRoute, "Renamed: some detail", false, true,
			"no route to mutual probe peer: Renamed: some detail"},
		{"port, connect name", rcPortUnusable, "Connect", true, false,
			"mutual probe endpoint unavailable: probe failed: Connect"},
		{"connect, connect name", rcConnect, "Connect", false, false, "probe failed: Connect"},

		// A send that failed.
		{"connect, post failed", rcConnect, "Post", false, false, "probe failed: Post"},
		{"verbs", rcVerbs, "Qp", false, false, "probe failed: Qp"},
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
