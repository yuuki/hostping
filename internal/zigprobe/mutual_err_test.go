package zigprobe

import (
	"context"
	"errors"
	"runtime"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/mutual"
)

// A missing RDMA device is a setup failure, not evidence that the RoCE path
// between two RNICs is down. It must surface as ErrNoDevice so the engine can
// skip the pair instead of diagnosing rnic_connectivity_failure.
func TestMutualMissingDeviceIsNoDevice(t *testing.T) {
	p := Prober{Iters: 1, TimeoutMS: 200}
	m, err := p.Mutual(context.Background(),
		model.RNIC{ID: "rnic0", Device: "hostping_absent0"},
		model.RNIC{ID: "rnic1", Device: "hostping_absent1"})
	if err == nil {
		t.Fatalf("missing device must be an error, got measurement %+v", m)
	}
	if !errors.Is(err, model.ErrNoDevice) {
		t.Fatalf("want ErrNoDevice, got %v", err)
	}
}

// No route to the peer (HOSTPING_ERR_NO_ROUTE) is a measured "not connected"
// pair from the live probe, not a setup error. A device paired with itself
// fails that way before any device is opened, so this needs no RNIC.
func TestMutualNoRouteIsAMeasurement(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the live mutual probe is Linux only")
	}
	for _, transport := range []model.MutualTransport{model.MutualTransportRC, model.MutualTransportUD} {
		p := Prober{Iters: 1, TimeoutMS: 200, MutualTransport: transport}
		m, err := p.Mutual(context.Background(),
			model.RNIC{ID: "rnic0", Device: "hostping_absent0"},
			model.RNIC{ID: "rnic1", Device: "hostping_absent0"})
		if err != nil || m.Connected || m.LossRatio != 1 || !m.Reliable || m.Error != "Connect" {
			t.Errorf("%s: want a not-connected measurement, got m=%+v err=%v", transport, m, err)
		}
	}
}

// The mutual buffers are 4 KiB. A larger payload is a bad argument, reported
// before any device is opened, never a measured "not connected" pair. The
// 1-byte default and the 4 KiB maximum pass the check and fail on the device.
func TestMutualMsgSizeBound(t *testing.T) {
	a, b := model.RNIC{ID: "rnic0", Device: "hostping_absent0"}, model.RNIC{ID: "rnic1", Device: "hostping_absent1"}
	for _, size := range []uint32{0, 1, 4096} {
		m, err := Prober{Iters: 4, TimeoutMS: 200, MutualMsg: size}.Mutual(context.Background(), a, b)
		if !errors.Is(err, model.ErrNoDevice) {
			t.Errorf("MutualMsg=%d: m=%+v err=%v, want ErrNoDevice", size, m, err)
		}
	}
	m, err := Prober{Iters: 4, TimeoutMS: 200, MutualMsg: 4097}.Mutual(context.Background(), a, b)
	if !errors.Is(err, model.ErrProbe) || !strings.Contains(err.Error(), "msg_size exceeds") {
		t.Fatalf("MutualMsg=4097 must be ErrProbe, got m=%+v err=%v", m, err)
	}
}

// The mutual probe waits --mutual-timeout for each reply (ToN'24: 500 ms),
// not the loopback --timeout.
func TestMutualTimeoutIsSeparate(t *testing.T) {
	a, b := model.RNIC{ID: "rnic0", Device: "dev0"}, model.RNIC{ID: "rnic1", Device: "dev1"}
	if got := mutualReqTimeoutMS(Prober{TimeoutMS: 5000}, a, b); got != 500 {
		t.Fatalf("default mutual timeout: want 500, got %d", got)
	}
	if got := mutualReqTimeoutMS(Prober{TimeoutMS: 5000, MutualTimeoutMS: 250}, a, b); got != 250 {
		t.Fatalf("want 250, got %d", got)
	}
}

// The default request takes the RC path, which is what ran before the UD probe
// existed; ud must be asked for.
func TestMutualTransportDefaultsToRC(t *testing.T) {
	a, b := model.RNIC{ID: "rnic0", Device: "dev0"}, model.RNIC{ID: "rnic1", Device: "dev1"}
	if got := mutualReqTransport(Prober{}, a, b); got != "HOSTPING_MUTUAL_RC" {
		t.Fatalf("default transport: %s", got)
	}
	if got := mutualReqTransport(Prober{MutualTransport: model.MutualTransportRC}, a, b); got != "HOSTPING_MUTUAL_RC" {
		t.Fatalf("rc: %s", got)
	}
	if got := mutualReqTransport(Prober{MutualTransport: model.MutualTransportUD}, a, b); got != "HOSTPING_MUTUAL_UD" {
		t.Fatalf("ud: %s", got)
	}
}

// An endpoint that cannot be opened is setup, not a path failure: with nothing
// opened the transport is an error, and the reason names the missing device.
func TestOpenUDMissingDevice(t *testing.T) {
	_, errs, err := OpenUD([]model.RNIC{{ID: "rnic0", Device: "hostping_absent0"}, {ID: "rnic1", Device: "hostping_absent1"}}, 1)
	if err == nil {
		t.Fatal("no endpoint opened: want an error")
	}
	if len(errs) != 2 || !errors.Is(errs[0], model.ErrNoDevice) {
		t.Fatalf("want ErrNoDevice per endpoint, got %v", errs)
	}
}

// A probe to or from an endpoint that is not open measures nothing, so the
// loop leaves it out instead of counting a timeout.
func TestUDSendUnopenedIsUnavailable(t *testing.T) {
	for _, openErr := range []error{model.ErrNoDevice, mapProbeErr(rcDeviceQuery, "Device"), mapProbeErr(rcDeviceQuery, "QueryPort: errno=5; ibv_query_port port 1"), mapProbeErr(rcPort, "Gid")} {
		tr := closedUDTransport([]model.RNIC{{ID: "rnic0", Device: "dev0"}, {ID: "rnic1", Device: "dev1"}}, openErr)
		if _, err := tr.Send(0, 1, 1); !errors.Is(err, mutual.ErrUnavailable) {
			t.Errorf("open error %v: want ErrUnavailable, got %v", openErr, err)
		}
		tr.Close()
	}
}
