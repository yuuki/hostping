package zigprobe

import (
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

var (
	resRNIC = model.RNIC{ID: "rnic0"}
	resPeer = model.RNIC{ID: "rnic1"}
	resGPU  = model.Endpoint{ID: "gpu0", Kind: model.EndpointGPU}
)

// Every field of a successful loopback result lands in its own field of the
// measurement.
func TestLoopbackResult(t *testing.T) {
	for _, mode := range []string{"", model.AddrRoCEv2GID, model.AddrIBLID, model.AddrIBLIDGRH} {
		got, err := fakeLoopback(resRNIC, resGPU, cLoopbackRes{
			smallP50: 1, smallP99: 2, largeP50: 3, bandwidth: 4,
			gpuAlloc: 5, mrReg: 6, qpSetup: 7, memWarmup: 8,
			addrMode: mode, port: 9, lid: 10,
		})
		want := model.PathMeasurement{
			RNIC: "rnic0", Endpoint: "gpu0",
			SmallLatNsP50: 1, SmallLatNsP99: 2, LargeLatNsP50: 3, BandwidthBPS: 4,
			Verbs:      model.VerbNs{GPUAlloc: 5, MRReg: 6, QPSetup: 7, MemWarmup: 8},
			Addressing: model.PortAddressing{Mode: mode, Port: 9, LID: 10},
		}
		if err != nil || got != want {
			t.Errorf("mode %q: got %+v err=%v, want %+v", mode, got, err, want)
		}
	}
}

// A failed loopback is an error and no reading, whatever the result holds. The
// port fault alone marks an error as the port's.
func TestLoopbackFailure(t *testing.T) {
	plain := "probe failed: Wc: transport retry counter exceeded (12)"
	for _, portFault := range []bool{false, true} {
		got, err := fakeLoopback(resRNIC, resGPU, cLoopbackRes{
			rc: rcConnect, err: "Wc: transport retry counter exceeded (12)", smallP50: 1, bandwidth: 2, portFault: portFault,
		})
		want := errors.New(plain)
		if portFault {
			want = model.PortLoopbackError(want)
		}
		if got != (model.PathMeasurement{}) || !errors.Is(err, model.ErrProbe) || err.Error() != want.Error() {
			t.Errorf("port_fault=%v: got %+v err=%v, want %v", portFault, got, err, want)
		}
		if isPort := errors.Is(err, model.ErrPortLoopback); isPort != portFault {
			t.Errorf("port_fault=%v: ErrPortLoopback=%v", portFault, isPort)
		}
	}
}

// Every field of a mutual result lands in its own field of the measurement. A
// burst that ended early is a measurement with a reason.
func TestMutualResult(t *testing.T) {
	got, err := fakeMutual(resRNIC, resPeer, cMutualRes{
		err: "Wc: src send: flushed (5)", p50: 1, p99: 2, sent: 4, recvd: 3, lossRatio: 0.25, connected: true, reliable: true,
	})
	want := model.MutualMeasurement{
		Src: "rnic0", Dst: "rnic1", Connected: true, RTTnsP50: 1, RTTnsP99: 2,
		Sent: 4, Recv: 3, LossRatio: 0.25, Reliable: true, Error: "Wc: src send: flushed (5)",
	}
	if err != nil || got != want {
		t.Errorf("got %+v err=%v, want %+v", got, err, want)
	}
}

// A connectivity-class failure is a measurement, not an error: the pair must
// stay in the report so the analyzer can diagnose it. A failure of this host
// says nothing about the pair and is an error.
func TestMutualFailure(t *testing.T) {
	for _, tc := range []struct {
		rc       int
		measured bool
		err      error
	}{
		{rcConnect, true, nil},
		{rcTimeout, true, nil},
		{rcNoRoute, true, nil},
		{rcGeneric, false, model.ErrProbe},
		{rcVerbs, false, model.ErrProbe},
		{rcDeviceQuery, false, model.ErrProbe},
		{rcNoDevice, false, model.ErrNoDevice},
		{rcPort, false, model.ErrNoGID},
	} {
		got, err := fakeMutual(resRNIC, resPeer, cMutualRes{rc: tc.rc, err: "why", reliable: tc.measured})
		want := model.MutualMeasurement{}
		if tc.measured {
			want = model.MutualMeasurement{Src: "rnic0", Dst: "rnic1", LossRatio: 1, Reliable: true, Error: "why"}
		}
		if got != want || !errors.Is(err, tc.err) {
			t.Errorf("rc=%d: got %+v err=%v, want %+v err=%v", tc.rc, got, err, want, tc.err)
		}
	}
	// Reliable is the library's word, not implied by the failure.
	got, err := fakeMutual(resRNIC, resPeer, cMutualRes{rc: rcConnect})
	if want := (model.MutualMeasurement{Src: "rnic0", Dst: "rnic1", LossRatio: 1}); err != nil || got != want {
		t.Errorf("not reliable: got %+v err=%v, want %+v", got, err, want)
	}
	// A pair that did connect is not a "not connected" measurement.
	got, err = fakeMutual(resRNIC, resPeer, cMutualRes{rc: rcTimeout, connected: true})
	if got != (model.MutualMeasurement{}) || !errors.Is(err, model.ErrProbe) {
		t.Errorf("connected with a failure code: got %+v err=%v, want ErrProbe", got, err)
	}
}
