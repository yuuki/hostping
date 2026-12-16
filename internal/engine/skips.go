package engine

import (
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/yuuki/hostping/internal/model"
)

// computeModeSkip is the reason not to probe ep at all, or nil. Only a GPU
// whose compute mode was read and is not Default is held back: hostping's
// context on an EXCLUSIVE_PROCESS GPU would contend with the job that owns it
// (or lock it out, if hostping got there first), and a PROHIBITED GPU refuses
// every context. A mode that could not be read (no nvidia-smi, a non-NVIDIA
// GPU, an unrecognised value) is no reason to skip, so the GPU is probed
// exactly as before compute modes were read.
func computeModeSkip(ep model.Endpoint, modes map[string]string) error {
	if ep.Kind != model.EndpointGPU {
		return nil
	}
	mode := modes[ep.ID]
	if !model.ComputeModeBlocksProbe(mode) {
		return nil
	}
	return fmt.Errorf("%w: %s", model.ErrComputeMode, mode)
}

func skippableProbe(err error) bool {
	return errors.Is(err, model.ErrNoGDR) ||
		errors.Is(err, model.ErrNoDevice) ||
		errors.Is(err, model.ErrNoGID) ||
		errors.Is(err, model.ErrNoLID) ||
		errors.Is(err, model.ErrPortNotActive) ||
		errors.Is(err, model.ErrProbe)
}

// portFailFast reports whether err, the failure of a loopback from an RNIC
// none of whose probes has answered in this run, means the RNIC's remaining
// probes in this run would fail the same way. That holds for an InfiniBand
// port whose WRITEs came back with a port-level transport error in every
// addressing mode tried (model.ErrPortLoopback): each further probe would
// wait out the full hardware retry budget once per mode, only to be skipped.
// Local errors, GDR and compute-mode skips and setup failures say nothing
// about the other endpoints and keep being probed one by one, as do RoCE
// ports. The decision lasts one run, so a port that recovers is probed again
// on the next.
func portFailFast(n model.RNIC, err error) bool {
	return n.LinkLayer == model.LinkLayerInfiniBand && errors.Is(err, model.ErrPortLoopback)
}

// notProbedError is the skip reason of an endpoint left unprobed because an
// earlier loopback from the same RNIC failed at the port (portFailFast). It
// names that first failure and still wraps its sentinels.
func notProbedError(first error) error {
	return fmt.Errorf("not probed: an earlier loopback on this RNIC failed: %w", first)
}

type probeSkip struct {
	rnic string
	ep   string
	kind model.EndpointKind
	err  error
}

// skipGroup is every probe that failed the same way on the same endpoint kind.
// The reason is the probe's own error text, which carries the detail string
// ("NoGDR: no cuda") naming the cause.
type skipGroup struct {
	kind   model.EndpointKind
	err    error
	eps    []string // distinct endpoints, in probe order
	probes int
	ex     string // first rnic->endpoint pair, for the all-failed error
}

func groupSkips(skips []probeSkip) []skipGroup {
	var groups []skipGroup
	index := map[string]int{}
	for _, s := range skips {
		key := string(s.kind) + "\x00" + s.err.Error()
		i, ok := index[key]
		if !ok {
			i = len(groups)
			index[key] = i
			groups = append(groups, skipGroup{kind: s.kind, err: s.err, ex: s.rnic + "->" + s.ep})
		}
		groups[i].probes++
		if !slices.Contains(groups[i].eps, s.ep) {
			groups[i].eps = append(groups[i].eps, s.ep)
		}
	}
	return groups
}

func skippedEndpoints(groups []skipGroup) []model.EndpointSkip {
	if len(groups) == 0 {
		return nil
	}
	out := make([]model.EndpointSkip, 0, len(groups))
	for _, g := range groups {
		out = append(out, model.EndpointSkip{
			Kind:      g.kind,
			Reason:    g.err.Error(),
			Endpoints: slices.Clone(g.eps),
			Probes:    g.probes,
		})
	}
	return out
}

// reportSkips logs one aggregated line, but only when the set of (kind, reason)
// pairs differs from the last run's — including when it empties again. The
// daemon runs the engine on every trigger, so a standing condition (a host
// without a CUDA runtime) would otherwise repeat the same line forever. Counts
// are deliberately not part of that key: busy mode probes only affinitive
// paths, so they move between runs without the operator-visible state changing.
// Per-run counts stay in the report and in hostping.endpoint.skipped.
func (e *Engine) reportSkips(groups []skipGroup) {
	if !e.changed(logSkips, skipSignature(groups)) {
		return
	}
	if len(groups) == 0 {
		e.logf("hostping: endpoints skipped none (every endpoint registered again)")
		return
	}
	parts := make([]string, 0, len(groups))
	for _, g := range groups {
		parts = append(parts, fmt.Sprintf("kind=%s count=%d probes=%d reason=%q endpoints=%s",
			g.kind, len(g.eps), g.probes, g.err.Error(), strings.Join(g.eps, ",")))
	}
	e.logf("hostping: endpoints skipped %s", strings.Join(parts, "; "))
}

func skipSignature(groups []skipGroup) string {
	if len(groups) == 0 {
		return ""
	}
	keys := make([]string, 0, len(groups))
	for _, g := range groups {
		keys = append(keys, string(g.kind)+"\x00"+g.err.Error())
	}
	sort.Strings(keys)
	return strings.Join(keys, "\x01")
}

func noLoopbackError(skips []probeSkip) error {
	groups := groupSkips(skips)
	if len(groups) == 0 {
		return fmt.Errorf("no loopback measurements")
	}
	sort.SliceStable(groups, func(i, j int) bool {
		if groups[i].kind == groups[j].kind {
			return false
		}
		return groups[i].kind == model.EndpointMemory
	})
	joined := make([]error, 0, len(groups))
	for _, g := range groups {
		joined = append(joined, fmt.Errorf("%s %s x%d: %w", g.kind, g.ex, g.probes, g.err))
	}
	return fmt.Errorf("no loopback measurements: %w", errors.Join(joined...))
}
