package zigprobe

/*
#cgo CFLAGS: -I${SRCDIR}/../../include
#cgo linux LDFLAGS: ${SRCDIR}/../../zig/zig-out/lib/libhostping_probe.a -libverbs -lpthread -ldl -lm -lc
#cgo darwin LDFLAGS: ${SRCDIR}/../../zig/zig-out/lib/libhostping_probe.a
#include "hostping.h"

// Fails the link with a probe library of another struct layout.
__attribute__((used)) static void (*const require_abi)(void) = hostping_abi_2;
*/
import "C"
import (
	"context"
	"fmt"
	"time"
	"unsafe"

	"github.com/yuuki/hostping/internal/model"
)

// Prober calls the Zig C ABI on hardware (ibverbs). It has no simulated
// mode: the --sim world is probed with sim.Prober, which never enters Zig.
type Prober struct {
	// Iters is the loopback probe's WRITE pairs; 0 means 512.
	Iters     uint32
	TimeoutMS uint32
	// MutualIters is the round trips of one mutual burst; 0 means 64.
	MutualIters uint32
	// MemWarmup is --mem-warmup: how long a host-memory loopback probe
	// writes its buffers before the timed iterations. 0 is off; GPU
	// endpoints ignore it.
	MemWarmup time.Duration
	// MutualMsg is the mutual probe's UD SEND payload in bytes; 0 means 1 B,
	// the ToN'24 size. The Zig probe's buffers hold at most 4096 B, and a UD
	// message cannot exceed the port MTU.
	MutualMsg uint32
	// MutualTimeoutMS is how long one mutual probe waits for its reply before
	// it counts as a timeout; 0 means 500 ms, ToN'24 §IV-A-2. It is separate
	// from TimeoutMS, which bounds a whole loopback probe.
	MutualTimeoutMS uint32
	// MutualTransport picks the probe: rc (the zero value's default) or ud.
	MutualTransport model.MutualTransport
}

func (p Prober) mutualTransport() C.int32_t {
	if p.MutualTransport == model.MutualTransportUD {
		return C.HOSTPING_MUTUAL_UD
	}
	return C.HOSTPING_MUTUAL_RC
}

func (p Prober) mutualTimeoutMS() uint32 {
	if p.MutualTimeoutMS == 0 {
		return 500
	}
	return p.MutualTimeoutMS
}

func (p Prober) mutualMsg() uint32 {
	if p.MutualMsg == 0 {
		return 1
	}
	return p.MutualMsg
}

func (p Prober) iters() uint32 {
	if p.Iters == 0 {
		return 512
	}
	return p.Iters
}

func (p Prober) mutualIters() uint32 {
	if p.MutualIters == 0 {
		return 64
	}
	return p.MutualIters
}

func (p Prober) timeoutMS() uint32 {
	if p.TimeoutMS == 0 {
		return 5000
	}
	return p.TimeoutMS
}

// effectiveTimeoutMS is the timeout_ms handed to the C call. The C ABI has no
// cancellation hook, so a blocking probe can only be bounded up front: when ctx
// carries a deadline nearer than the configured timeout, the smaller value is
// used so the call cannot outlive the deadline. An already-cancelled or expired
// ctx yields an error instead of a probe. Zero means "library default" on the
// Zig side, so the clamp keeps a 1 ms floor.
func effectiveTimeoutMS(ctx context.Context, base uint32) (uint32, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	dl, ok := ctx.Deadline()
	if !ok {
		return base, nil
	}
	left := time.Until(dl)
	if left <= 0 {
		return 0, context.DeadlineExceeded
	}
	ms := (left.Nanoseconds() + int64(time.Millisecond) - 1) / int64(time.Millisecond) // round up, never to 0
	if ms >= int64(base) {
		return base, nil
	}
	return uint32(ms), nil
}

func cstr(dst *[64]C.char, s string) {
	for i := range dst {
		dst[i] = 0
	}
	n := len(s)
	if n > 63 {
		n = 63
	}
	for i := 0; i < n; i++ {
		dst[i] = C.char(s[i])
	}
}

func (p Prober) Loopback(ctx context.Context, rnic model.RNIC, ep model.Endpoint, small, large uint32) (model.PathMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.timeoutMS())
	if err != nil {
		return model.PathMeasurement{}, err
	}
	return callLoopback(rnic, ep, p.loopbackReq(rnic, ep, small, large, timeout))
}

// callLoopback hands req to the C ABI and reads its result as the
// measurement of rnic -> ep.
func callLoopback(rnic model.RNIC, ep model.Endpoint, req C.hostping_loopback_req) (model.PathMeasurement, error) {
	var res C.hostping_loopback_res
	rc := C.hostping_loopback(&req, &res)
	return loopbackOutcome(rnic, ep, int(rc), &res)
}

// loopbackOutcome reads what hostping_loopback returned.
func loopbackOutcome(rnic model.RNIC, ep model.Endpoint, rc int, res *C.hostping_loopback_res) (model.PathMeasurement, error) {
	if rc != 0 {
		err := mapProbeErr(rc, C.GoString(&res.err[0]))
		if res.port_fault != 0 {
			// The InfiniBand port answered no WRITE in any addressing mode:
			// the engine stops probing this RNIC for the rest of the run.
			err = model.PortLoopbackError(err)
		}
		return model.PathMeasurement{}, err
	}
	return loopbackResult(rnic, ep, res), nil
}

func loopbackResult(rnic model.RNIC, ep model.Endpoint, res *C.hostping_loopback_res) model.PathMeasurement {
	return model.PathMeasurement{
		RNIC:          rnic.ID,
		Endpoint:      ep.ID,
		SmallLatNsP50: uint64(res.small_lat_ns_p50),
		SmallLatNsP99: uint64(res.small_lat_ns_p99),
		LargeLatNsP50: uint64(res.large_lat_ns_p50),
		BandwidthBPS:  uint64(res.bandwidth_bps),
		Verbs: model.VerbNs{
			GPUAlloc:  uint64(res.gpu_alloc_ns),
			MRReg:     uint64(res.mr_reg_ns),
			QPSetup:   uint64(res.qp_setup_ns),
			MemWarmup: uint64(res.mem_warmup_ns),
		},
		Addressing: model.PortAddressing{
			Mode: addrMode(int(res.addr_mode)),
			Port: int(res.port_num),
			LID:  int(res.lid),
		},
	}
}

func (p Prober) loopbackReq(rnic model.RNIC, ep model.Endpoint, small, large, timeout uint32) C.hostping_loopback_req {
	var req C.hostping_loopback_req
	cstr(&req.device, rnic.Device)
	cstr(&req.endpoint, ep.ID)
	if ep.Kind == model.EndpointGPU {
		req.gpu_index = C.int32_t(ep.Index)
		cstr(&req.gpu_bdf, ep.PCIeBDF)
		// NSDI'23 §4.1.1: source and destination both live in the GPU, so no
		// host DRAM is on the measured path and there is nothing to mbind.
		req.numa_node = -1
	} else {
		req.gpu_index = -1
		req.numa_node = C.int32_t(ep.NUMA)
		if p.MemWarmup > 0 {
			req.mem_warmup_ns = C.uint64_t(p.MemWarmup.Nanoseconds())
		}
	}
	req.small_size = C.uint32_t(small)
	req.large_size = C.uint32_t(large)
	req.iters = C.uint32_t(p.iters())
	req.timeout_ms = C.uint32_t(timeout)
	return req
}

func (p Prober) Mutual(ctx context.Context, src, dst model.RNIC) (model.MutualMeasurement, error) {
	timeout, err := effectiveTimeoutMS(ctx, p.mutualTimeoutMS())
	if err != nil {
		return model.MutualMeasurement{}, err
	}
	return callMutual(src, dst, p.mutualReq(src, dst, timeout))
}

// callMutual hands req to the C ABI and reads its result as the measurement
// of src -> dst.
func callMutual(src, dst model.RNIC, req C.hostping_mutual_req) (model.MutualMeasurement, error) {
	var res C.hostping_mutual_res
	rc := C.hostping_mutual(&req, &res)
	return mutualOutcome(src, dst, int(rc), &res)
}

// mutualOutcome reads what hostping_mutual returned.
func mutualOutcome(src, dst model.RNIC, rc int, res *C.hostping_mutual_res) (model.MutualMeasurement, error) {
	if rc != 0 {
		// Only a connectivity-class failure is a real "these two RNICs cannot
		// reach each other" measurement. Setup failures (missing device, no
		// GID, allocation) become errors so the engine can skip the pair.
		if connectivityRC(rc) && res.connected == 0 {
			return model.MutualMeasurement{
				Src: src.ID, Dst: dst.ID, Connected: false, LossRatio: 1,
				Reliable: res.reliable != 0, Error: C.GoString(&res.err[0]),
			}, nil
		}
		return model.MutualMeasurement{}, mapProbeErr(rc, C.GoString(&res.err[0]))
	}
	return model.MutualMeasurement{
		Src:       src.ID,
		Dst:       dst.ID,
		Connected: res.connected != 0,
		RTTnsP50:  uint64(res.rtt_ns_p50),
		RTTnsP99:  uint64(res.rtt_ns_p99),
		LossRatio: float64(res.loss_ratio),
		Sent:      uint32(res.sent),
		Recv:      uint32(res.recvd),
		Reliable:  res.reliable != 0,
		Error:     C.GoString(&res.err[0]),
	}, nil
}

func (p Prober) mutualReq(src, dst model.RNIC, timeout uint32) C.hostping_mutual_req {
	var req C.hostping_mutual_req
	cstr(&req.src_device, src.Device)
	cstr(&req.dst_device, dst.Device)
	req.msg_size = C.uint32_t(p.mutualMsg())
	req.iters = C.uint32_t(p.mutualIters())
	req.timeout_ms = C.uint32_t(timeout)
	req.transport = p.mutualTransport()
	return req
}

// addrMode names a HOSTPING_ADDR_* value; "" for HOSTPING_ADDR_NONE.
func addrMode(v int) string {
	switch v {
	case int(C.HOSTPING_ADDR_ROCEV2_GID):
		return model.AddrRoCEv2GID
	case int(C.HOSTPING_ADDR_IB_LID):
		return model.AddrIBLID
	case int(C.HOSTPING_ADDR_IB_LID_GRH):
		return model.AddrIBLIDGRH
	}
	return ""
}

// ReleaseGPU implements engine.GPUReleaser: it hands back the CUDA/HIP
// runtime primary contexts the run's GPU loopbacks created, which the runtime
// would otherwise keep for the life of the process.
func (p Prober) ReleaseGPU() {
	C.hostping_gpu_release()
}

// Version is the build version stamped into the linked Zig probe library
// (-Dversion in zig/build.zig), "devel" when it was built without one.
func Version() string { return C.GoString(C.hostping_version()) }

// loopbackReqABISize is the C ABI size of hostping_loopback_req.
// Kept out of *_test.go because Go does not allow cgo in test files.
func loopbackReqABISize() int {
	return int(unsafe.Sizeof(C.hostping_loopback_req{}))
}

// loopbackResABISize is the C ABI size of hostping_loopback_res.
func loopbackResABISize() int {
	return int(unsafe.Sizeof(C.hostping_loopback_res{}))
}

// loopbackReqFields is what Loopback would hand to the C ABI for one path:
// iters and mem_warmup_ns. Kept out of *_test.go for the same reason as
// loopbackReqABISize.
func loopbackReqFields(p Prober, rnic model.RNIC, ep model.Endpoint) (iters uint32, memWarmupNs uint64) {
	req := p.loopbackReq(rnic, ep, 1, 4096, p.timeoutMS())
	return uint32(req.iters), uint64(req.mem_warmup_ns)
}

// mutualReqIters is the iters Mutual would hand to the C ABI.
func mutualReqIters(p Prober, src, dst model.RNIC) uint32 {
	req := p.mutualReq(src, dst, p.mutualTimeoutMS())
	return uint32(req.iters)
}

// mutualReqMsgSize is the msg_size Mutual would hand to the C ABI. Kept out of
// *_test.go for the same reason as loopbackReqABISize.
func mutualReqMsgSize(p Prober, src, dst model.RNIC) uint32 {
	req := p.mutualReq(src, dst, p.mutualTimeoutMS())
	return uint32(req.msg_size)
}

// mutualReqTimeoutMS is the per-probe timeout_ms Mutual would hand to the C
// ABI without a context deadline.
func mutualReqTimeoutMS(p Prober, src, dst model.RNIC) uint32 {
	req := p.mutualReq(src, dst, p.mutualTimeoutMS())
	return uint32(req.timeout_ms)
}

// mutualReqTransport is the transport Mutual would hand to the C ABI, as
// the header's constant name.
func mutualReqTransport(p Prober, src, dst model.RNIC) string {
	req := p.mutualReq(src, dst, p.mutualTimeoutMS())
	switch req.transport {
	case C.HOSTPING_MUTUAL_RC:
		return "HOSTPING_MUTUAL_RC"
	case C.HOSTPING_MUTUAL_UD:
		return "HOSTPING_MUTUAL_UD"
	}
	return fmt.Sprintf("unknown(%d)", int(req.transport))
}

// mutualReqABISize is the C ABI size of hostping_mutual_req.
func mutualReqABISize() int {
	return int(unsafe.Sizeof(C.hostping_mutual_req{}))
}

// cLoopbackRes and cMutualRes are the result fields a test gives the C structs
// of fakeLoopback and fakeMutual: these stand in for the library's answer, so
// that the conversion to Go is tested without RDMA hardware. Kept out of
// *_test.go for the same reason as loopbackReqABISize.
type cLoopbackRes struct {
	rc                                      int
	err                                     string
	smallP50, smallP99, largeP50, bandwidth uint64
	gpuAlloc, mrReg, qpSetup, memWarmup     uint64
	addrMode                                string // a model.Addr* value
	port, lid                               uint32
	portFault                               bool
}

type cMutualRes struct {
	rc                  int
	err                 string
	p50, p99            uint64
	lossRatio           float64
	sent, recvd         uint32
	connected, reliable bool
}

func fakeLoopback(rnic model.RNIC, ep model.Endpoint, r cLoopbackRes) (model.PathMeasurement, error) {
	var res C.hostping_loopback_res
	res.rc = C.int32_t(r.rc)
	cerr(&res.err, r.err)
	res.small_lat_ns_p50 = C.uint64_t(r.smallP50)
	res.small_lat_ns_p99 = C.uint64_t(r.smallP99)
	res.large_lat_ns_p50 = C.uint64_t(r.largeP50)
	res.bandwidth_bps = C.uint64_t(r.bandwidth)
	res.gpu_alloc_ns = C.uint64_t(r.gpuAlloc)
	res.mr_reg_ns = C.uint64_t(r.mrReg)
	res.qp_setup_ns = C.uint64_t(r.qpSetup)
	res.mem_warmup_ns = C.uint64_t(r.memWarmup)
	switch r.addrMode {
	case model.AddrRoCEv2GID:
		res.addr_mode = C.HOSTPING_ADDR_ROCEV2_GID
	case model.AddrIBLID:
		res.addr_mode = C.HOSTPING_ADDR_IB_LID
	case model.AddrIBLIDGRH:
		res.addr_mode = C.HOSTPING_ADDR_IB_LID_GRH
	}
	res.port_num = C.uint32_t(r.port)
	res.lid = C.uint32_t(r.lid)
	if r.portFault {
		res.port_fault = 1
	}
	return loopbackOutcome(rnic, ep, r.rc, &res)
}

func fakeMutual(src, dst model.RNIC, r cMutualRes) (model.MutualMeasurement, error) {
	var res C.hostping_mutual_res
	res.rc = C.int32_t(r.rc)
	cerr(&res.err, r.err)
	res.rtt_ns_p50 = C.uint64_t(r.p50)
	res.rtt_ns_p99 = C.uint64_t(r.p99)
	res.sent = C.uint32_t(r.sent)
	res.recvd = C.uint32_t(r.recvd)
	res.loss_ratio = C.double(r.lossRatio)
	if r.connected {
		res.connected = 1
	}
	if r.reliable {
		res.reliable = 1
	}
	return mutualOutcome(src, dst, r.rc, &res)
}

// cerr writes s, which must leave room for the final NUL, to an err field.
func cerr(dst *[C.HOSTPING_ERR_LEN]C.char, s string) {
	for i := range len(s) {
		dst[i] = C.char(s[i])
	}
}

// Live hardware sampling is monitor.SysfsSampler: nothing this package reads
// needs libibverbs, so nothing but the probes themselves crosses the C ABI.
