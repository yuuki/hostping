package zigprobe

import (
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

func TestPortErrNamesTheSkipReason(t *testing.T) {
	cases := []struct {
		msg  string
		want error
		text string
	}{
		{"Gid", model.ErrNoGID, "no active rocev2 gid: Gid"},
		{"NoLid: infiniband port 1 has lid 0", model.ErrNoLID, "infiniband port has no lid: NoLid: infiniband port 1 has lid 0"},
		{"PortDown: infiniband port 1 not active", model.ErrPortNotActive, "infiniband port not active: PortDown: infiniband port 1 not active"},
		{"Port: link layers differ (RoCE and InfiniBand)", model.ErrProbe, "probe failed: Port: link layers differ (RoCE and InfiniBand)"},
		// A name this side does not know is no evidence about the GID table:
		// Device is what a probe library before the fix sent with this code.
		{"Device", model.ErrProbe, "probe failed: Device"},
		{"Renamed: some detail", model.ErrProbe, "probe failed: Renamed: some detail"},
		{"GidTable", model.ErrProbe, "probe failed: GidTable"},
	}
	for _, c := range cases {
		err := portErr(c.msg)
		if !errors.Is(err, c.want) {
			t.Errorf("portErr(%q) = %v, want %v", c.msg, err, c.want)
		}
		if !errors.Is(c.want, model.ErrNoGID) && errors.Is(err, model.ErrNoGID) {
			t.Errorf("portErr(%q) = %v, must not claim a missing GID", c.msg, err)
		}
		if got := err.Error(); got != c.text {
			t.Errorf("portErr(%q) reads %q, want %q", c.msg, got, c.text)
		}
	}
}

// A port or a GID that could not be read is a probe error that names the
// failed call, never a missing GID or an InfiniBand port reason.
func TestFailedPortScanReadIsAProbeError(t *testing.T) {
	for _, msg := range []string{
		"QueryPort: errno=5; ibv_query_port port 1",
		"QueryGid: errno=5; ibv_query_gid port 1 index 3",
	} {
		err := mapProbeErr(3, msg)
		if want := "probe failed: " + msg; !errors.Is(err, model.ErrProbe) || err.Error() != want {
			t.Errorf("mapProbeErr(3, %q) = %v, want %s", msg, err, want)
		}
		for _, other := range []error{model.ErrNoGID, model.ErrNoLID, model.ErrPortNotActive} {
			if errors.Is(err, other) {
				t.Errorf("mapProbeErr(3, %q) = %v, must not be %v", msg, err, other)
			}
		}
	}
}

// A failed ibv_query_device is a generic probe error, whichever code the
// probe library sends it with: HOSTPING_ERR_VERBS (3), or HOSTPING_ERR_PORT
// (7) from a library before the fix.
func TestDeviceQueryFailureIsAProbeError(t *testing.T) {
	for _, rc := range []int{3, 7} {
		for _, msg := range []string{"Device", "Device: errno=5"} {
			err := mapProbeErr(rc, msg)
			if want := "probe failed: " + msg; !errors.Is(err, model.ErrProbe) || errors.Is(err, model.ErrNoGID) || err.Error() != want {
				t.Errorf("mapProbeErr(%d, %q) = %v, want %s", rc, msg, err, want)
			}
		}
	}
}
