package monitor

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"slices"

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

// Sample calls record once per mapped GPU. A nil delta means unknown.
func (w *ReplayWatch) Sample(ctx context.Context, record func(context.Context, string, *int)) {
	if w == nil || len(w.bdfs) == 0 {
		return
	}
	data, err := w.read(ctx)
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
// Only the poll loop touches w.done. Late results are discarded.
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
		return data, err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
