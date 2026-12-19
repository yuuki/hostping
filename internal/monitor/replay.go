package monitor

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"sync"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/pci"
)

// ReplayCommand selects the internal NVML child of the live Linux daemon.
const ReplayCommand = "__hostping_nvml_replay"

// ReplayReading is one result from the child, keyed by canonical BDF.
// A missing count must survive decoding as unknown.
type ReplayReading struct {
	UUID    string
	Count   *int
	Problem string
}

// ReplayWatch is independent of AER windows and the probe scheduler.
type ReplayWatch struct {
	links    map[string]string
	bdfs     []string
	previous map[string]ReplayReading
	problems map[string]string
	logf     func(string, ...any)
	run      runner
	done     chan struct{}
	// Protect publication against a new poll overtaking the NVML read.
	mu      sync.Mutex
	active  bool
	discard bool
	worker  sync.WaitGroup
}

func NewReplayWatch(endpoints []model.Endpoint, logf func(string, ...any)) *ReplayWatch {
	w := &ReplayWatch{links: map[string]string{}, problems: map[string]string{}, logf: logf, run: runBounded}
	for _, e := range endpoints {
		if e.Kind != model.EndpointGPU {
			continue
		}
		bdf := pci.CanonicalBDF(e.PCIeBDF)
		if bdf == "" {
			logf("hostping: replay: %s: invalid GPU PCI address", e.ID)
			continue
		}
		if _, exists := w.links[bdf]; exists {
			logf("hostping: replay: %s: ambiguous GPU PCI address, skipping", bdf)
			w.links[bdf] = ""
			continue
		}
		w.links[bdf] = model.PCIeLinkID(e.ID)
	}
	for bdf, link := range w.links {
		if link != "" {
			w.bdfs = append(w.bdfs, bdf)
		}
	}
	slices.Sort(w.bdfs)
	return w
}

// Schedule starts at most one read without delaying a gate or probe. If
// another sample falls due before it finishes, discard the late result
// and break the baseline so the next delta cannot span a missed sample.
func (w *ReplayWatch) Schedule(ctx context.Context, record func(context.Context, string, *int)) {
	if len(w.bdfs) == 0 {
		return
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.active {
		w.discard = true
		w.publish(ctx, record, nil, fmt.Errorf("previous read exceeded the sample interval"))
		return
	}
	w.active = true
	w.worker.Go(func() {
		data, err := w.read(ctx)
		w.mu.Lock()
		defer w.mu.Unlock()
		if !w.discard && ctx.Err() == nil {
			w.publish(ctx, record, data, err)
		}
		w.active, w.discard = false, false
	})
}

// Wait drains the last scheduled publication before telemetry shuts down.
func (w *ReplayWatch) Wait() { w.worker.Wait() }

// publish calls record once per mapped GPU. A nil delta means unknown.
func (w *ReplayWatch) publish(ctx context.Context, record func(context.Context, string, *int), data []byte, err error) {
	var rows map[string]ReplayReading
	if err == nil {
		err = json.Unmarshal(data, &rows)
	}
	ids := map[string]int{}
	for _, bdf := range w.bdfs {
		ids[rows[bdf].UUID]++
	}
	next := map[string]ReplayReading{}
	for _, bdf := range w.bdfs {
		r, prev := rows[bdf], w.previous[bdf]
		var delta *int
		problem := r.Problem
		switch {
		case err != nil:
			problem = fmt.Sprintf("NVML helper failed: %v", err)
		case problem != "":
		case r.Count == nil || *r.Count < 0 || int64(*r.Count) > math.MaxUint32 || r.UUID == "":
			problem = "missing or invalid NVML reading"
		case ids[r.UUID] != 1:
			problem = "ambiguous GPU UUID"
		default:
			next[bdf] = r
			if prev.Count != nil && r.UUID == prev.UUID && *r.Count >= *prev.Count {
				n := *r.Count - *prev.Count
				delta = &n
			}
		}
		if w.problems[bdf] != problem {
			w.problems[bdf] = problem
			if problem == "" {
				problem = "reading resumed, taking baseline"
			}
			w.logf("hostping: replay: %s: %s", bdf, problem)
		}
		record(ctx, w.links[bdf], delta)
	}
	w.previous = next
}

// A driver blocked in uninterruptible sleep can delay even SIGKILL. Bound
// the poll independently of Wait and never stack up children in that case.
// Only the worker touches w.done. Late results are discarded.
func (w *ReplayWatch) read(ctx context.Context) ([]byte, error) {
	if w.done != nil {
		select {
		case <-w.done:
		default:
			return nil, fmt.Errorf("previous NVML helper still exiting")
		}
	}
	ctx, cancel := context.WithTimeout(ctx, execTimeout)
	defer cancel()
	done := make(chan struct{})
	w.done = done
	var data []byte
	var err error
	go func() {
		defer close(done)
		data, err = w.run(ctx, "/proc/self/exe", append([]string{ReplayCommand}, w.bdfs...)...)
	}()
	select {
	case <-done:
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return data, err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
