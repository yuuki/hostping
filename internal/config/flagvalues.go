package config

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/yuuki/hostping/internal/baseline"
)

// uint32Value is the probe-sized counterpart of flag's Uint64Var: the probe ABI
// takes uint32 iteration counts and message sizes, so an out-of-range value is
// a flag error, not a silent truncation.
type uint32Value uint32

func (v *uint32Value) String() string {
	if v == nil {
		return "0"
	}
	return strconv.FormatUint(uint64(*v), 10)
}

func (v *uint32Value) Set(s string) error {
	n, err := strconv.ParseUint(s, 10, 32)
	if err != nil {
		return err
	}
	*v = uint32Value(n)
	return nil
}

// MaxLargeMsgBytes bounds --large-msg. Every loopback probe allocates and
// registers two buffers of this size (host DRAM, or GPU memory for a GDR
// endpoint) per path, so an unbounded value turns a typo into a large pinned
// allocation on every run. 16 MiB is 64x the default, far more than a 400 Gb/s
// transfer needs to dominate Tproc + Lat_host in Eq.1 - Eq.2.
const MaxLargeMsgBytes = 16 << 20

// MaxIters bounds --iters: the Zig loopback probe times at most this many
// WRITE pairs (zig/src/verbs_linux.zig sizes its sample arrays for 512 and
// clamps anything larger), so a value above it would be silently cut down.
const MaxIters = 512

// MaxMutualMsgBytes bounds --mutual-msg: the Zig mutual probe sizes its
// registered buffers for at most 4 KiB (zig/src/verbs.zig), the largest RoCE
// MTU a single UD message can fill.
const MaxMutualMsgBytes = 4096

// boundedUint32 is a uint32Value that also rejects values outside [min, max],
// for probe sizes whose buffers have a fixed or sane upper limit.
type boundedUint32 struct {
	p        *uint32
	min, max uint32
}

func (v *boundedUint32) String() string {
	if v == nil || v.p == nil {
		return "0"
	}
	return strconv.FormatUint(uint64(*v.p), 10)
}

func (v *boundedUint32) Set(s string) error {
	n, err := strconv.ParseUint(s, 10, 32)
	if err != nil {
		return err
	}
	if n < uint64(v.min) || n > uint64(v.max) {
		return fmt.Errorf("%d out of range [%d, %d]", n, v.min, v.max)
	}
	*v.p = uint32(n)
	return nil
}

// MaxMemWarmup bounds --mem-warmup: the warm-up runs once per host-memory
// path of every run, so a typo must not turn into seconds of CPU and memory
// traffic per path. The Zig probe applies the same cap.
const MaxMemWarmup = time.Second

// MaxIdleGateTimeout bounds --idle-gate-timeout. The gate runs inside the
// poll loop, which completes no poll while it waits, so a gate must answer
// well within the /healthz stall limit (telemetry.LivenessFloor, 30 s).
const MaxIdleGateTimeout = 20 * time.Second

// MaxLatencyFloor bounds --latency-floor. A small-message p50 is a few µs,
// so a floor this high already turns the sibling latency verdict off.
const MaxLatencyFloor = 10 * time.Microsecond

// MaxUPIBytesPerFlit bounds --upi-bytes-per-flit: one count never carries more
// than a 64-byte cache line.
const MaxUPIBytesPerFlit = 64

// MaxPCIeInterval bounds --pcie-interval: a link's errors are judged per
// window of at least a minute and reported after three of them, so a longer
// interval than this would leave a verdict half an hour behind the counters.
const MaxPCIeInterval = 10 * time.Minute

// MaxPCIeBER bounds --pcie-ber, six orders of magnitude above the 10^-12 the
// default stands for: at 10^-6 a Gen4 x16 link is allowed over fifteen
// million link errors a minute, which is no threshold at all.
const MaxPCIeBER = 1e-6

// MaxPCIeProbeInterval bounds --pcie-probe-interval.
const MaxPCIeProbeInterval = 24 * time.Hour

// MinDriftTh and MaxDriftTh bound --drift-th. Below 1% the run-to-run
// spread of a healthy path decides; a path half as fast as its own
// reference is far past its distance baseline already.
const (
	MinDriftTh = 0.01
	MaxDriftTh = 0.5
)

// boundedFloat is a float64 flag that rejects values outside [min, max].
type boundedFloat struct {
	p        *float64
	min, max float64
}

func (v *boundedFloat) String() string {
	if v == nil || v.p == nil {
		return "0"
	}
	return strconv.FormatFloat(*v.p, 'g', -1, 64)
}

func (v *boundedFloat) Set(s string) error {
	f, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return err
	}
	if !(f >= v.min && f <= v.max) {
		return fmt.Errorf("%v out of range [%v, %v]", f, v.min, v.max)
	}
	*v.p = f
	return nil
}

// boundedDuration is a time.Duration flag that rejects values outside
// [0, max].
type boundedDuration struct {
	p   *time.Duration
	max time.Duration
}

func (v *boundedDuration) String() string {
	if v == nil || v.p == nil {
		return "0s"
	}
	return v.p.String()
}

func (v *boundedDuration) Set(s string) error {
	d, err := time.ParseDuration(s)
	if err != nil {
		return err
	}
	if d < 0 || d > v.max {
		return fmt.Errorf("%v out of range [0s, %v]", d, v.max)
	}
	*v.p = d
	return nil
}

// enumValue is a flag whose value is one of a fixed set of words, case
// included (--mutual-scope, --mutual-transport, --report-format). what names
// the flag in the error a value outside the set produces, e.g. "mutual
// scope" for `unknown mutual scope "x" (want rail or host)`.
type enumValue[T ~string] struct {
	p       *T
	allowed []T
	what    string
}

func (v *enumValue[T]) String() string {
	if v == nil || v.p == nil {
		return ""
	}
	return string(*v.p)
}

func (v *enumValue[T]) Set(s string) error {
	if !slices.Contains(v.allowed, T(s)) {
		return fmt.Errorf("unknown %s %q (want %s)", v.what, s, oneOf(v.allowed))
	}
	*v.p = T(s)
	return nil
}

// oneOf lists the allowed words as prose: "rail or host", "json, pretty or
// none".
func oneOf[T ~string](allowed []T) string {
	words := make([]string, len(allowed))
	for i, a := range allowed {
		words[i] = string(a)
	}
	if len(words) < 2 {
		return strings.Join(words, "")
	}
	return strings.Join(words[:len(words)-1], ", ") + " or " + words[len(words)-1]
}

// rnicList is the repeatable --exclude-rnic flag; a value may also list
// several devices separated by commas.
type rnicList []string

func (l *rnicList) String() string {
	if l == nil {
		return ""
	}
	return strings.Join(*l, ",")
}

func (l *rnicList) Set(v string) error {
	for _, e := range strings.Split(v, ",") {
		e = strings.TrimSpace(e)
		if e == "" {
			return fmt.Errorf("empty RNIC name in %q", v)
		}
		*l = append(*l, e)
	}
	return nil
}

type baselineSpecs []string

func (s *baselineSpecs) String() string {
	return strings.Join(*s, "; ")
}

func (s *baselineSpecs) Set(v string) error {
	if _, err := baseline.ParseSpecs(v); err != nil {
		return err
	}
	*s = append(*s, v)
	return nil
}
