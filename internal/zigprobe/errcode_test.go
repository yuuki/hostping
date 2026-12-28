package zigprobe

import (
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

// The code alone decides the sentinel, the connectivity class and so the skip
// reason; the text only follows it.
func TestProbeFailureIsClassifiedByCode(t *testing.T) {
	sentinels := []error{model.ErrNoGDR, model.ErrNoDevice, model.ErrNoGID, model.ErrNoLID, model.ErrPortNotActive, model.ErrProbe}
	cases := []struct {
		rc           int
		msg          string
		want         error
		connectivity bool
		text         string
	}{
		{rcGeneric, "unknown mutual transport", model.ErrProbe, false, "probe failed: unknown mutual transport"},
		{rcNoDevice, "NoDevice", model.ErrNoDevice, false, "no rdma device: NoDevice"},
		{rcVerbs, "Pd", model.ErrProbe, false, "probe failed: Pd"},
		{rcTimeout, "Timeout", model.ErrProbe, true, "probe failed: Timeout"},
		{rcConnect, "Rtr: errno=113", model.ErrProbe, true, "probe failed: Rtr: errno=113"},
		{rcNoGDR, "NoGDR: no cuda", model.ErrNoGDR, false, "gpu endpoint requires GPUDirect RDMA: NoGDR: no cuda"},
		{rcPort, "Gid", model.ErrNoGID, false, "no active rocev2 gid: Gid"},
		{rcNoLID, "NoLid: infiniband port 1 has lid 0", model.ErrNoLID, false, "infiniband port has no lid: NoLid: infiniband port 1 has lid 0"},
		{rcPortNotActive, "PortDown: infiniband port 1 not active", model.ErrPortNotActive, false, "infiniband port not active: PortDown: infiniband port 1 not active"},
		{rcPortUnusable, "Port: link layers differ (RoCE and InfiniBand)", model.ErrProbe, false, "probe failed: Port: link layers differ (RoCE and InfiniBand)"},
		// A failed read is no evidence that a GID or a port is missing.
		{rcDeviceQuery, "Device: errno=5", model.ErrProbe, false, "probe failed: Device: errno=5"},
		{rcDeviceQuery, "QueryPort: errno=5; ibv_query_port port 1", model.ErrProbe, false, "probe failed: QueryPort: errno=5; ibv_query_port port 1"},
		{rcDeviceQuery, "QueryGid: errno=5; ibv_query_gid port 1 index 3", model.ErrProbe, false, "probe failed: QueryGid: errno=5; ibv_query_gid port 1 index 3"},
		{rcNoRoute, "Connect", model.ErrProbe, true, "probe failed: Connect"},
		// A code this side does not know.
		{99, "Gid", model.ErrProbe, false, "probe failed: Gid"},
		// A name does not override the code.
		{rcVerbs, "NoLid: some detail", model.ErrProbe, false, "probe failed: NoLid: some detail"},
		{rcNoLID, "Renamed", model.ErrNoLID, false, "infiniband port has no lid: Renamed"},
		{rcVerbs, "", model.ErrProbe, false, "probe failed: probe failed"},
	}
	for _, c := range cases {
		err := mapProbeErr(c.rc, c.msg)
		for _, s := range sentinels {
			if got, want := errors.Is(err, s), errors.Is(c.want, s); got != want {
				t.Errorf("mapProbeErr(%d, %q) = %v: is %q %v, want %v", c.rc, c.msg, err, s, got, want)
			}
		}
		if got := err.Error(); got != c.text {
			t.Errorf("mapProbeErr(%d, %q) reads %q, want %q", c.rc, c.msg, got, c.text)
		}
		if got := connectivityRC(c.rc); got != c.connectivity {
			t.Errorf("connectivityRC(%d) = %v, want %v", c.rc, got, c.connectivity)
		}
	}
}
