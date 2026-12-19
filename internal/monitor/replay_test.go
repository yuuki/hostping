package monitor

import (
	"context"
	"slices"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

func TestReplaySamples(t *testing.T) {
	w := NewReplayWatch([]model.Endpoint{
		{ID: "gpu3", Kind: model.EndpointGPU, PCIeBDF: "00000001:3A:00.0"},
		{ID: "gpu4", Kind: model.EndpointGPU, PCIeBDF: "0000:39:00.0"},
		{ID: "gpu5", Kind: model.EndpointGPU, PCIeBDF: "00000000:39:00.0"},
		{ID: "gpu6", Kind: model.EndpointGPU, PCIeBDF: "bad"},
	}, t.Logf)
	const unknown = -1
	for _, tc := range []struct {
		row  string
		want int
	}{
		{`{"UUID":"A","Count":50}`, unknown},
		{`{"UUID":"A","Count":50}`, 0},
		{`{"UUID":"A","Count":56}`, 6},
		{`{"UUID":"A","Count":1}`, unknown},
		{`{"UUID":"A","Count":3}`, 2},
		{`{"Problem":"ERROR_NO_PERMISSION"}`, unknown},
		{`{"UUID":"A","Count":7}`, unknown},
		{`{"UUID":"B","Count":12}`, unknown},
		{`{"UUID":"B","Count":14}`, 2},
		{"timeout", unknown},
		{`{"UUID":"B","Count":18}`, unknown},
		{`{"UUID":"B"}`, unknown},
		{`{"UUID":"B","Count":4294967296}`, unknown},
		{`{"UUID":"B","Count":4294967295}`, unknown},
		{`{"UUID":"B","Count":0}`, unknown},
		{`{"UUID":"B","Count":1}`, 1},
	} {
		w.run = func(_ context.Context, name string, args ...string) ([]byte, error) {
			if name != "/proc/self/exe" || !slices.Equal(args, []string{ReplayCommand, "0001:3a:00.0"}) {
				t.Errorf("unexpected helper %q %q", name, args)
			}
			if tc.row == "timeout" {
				return nil, context.DeadlineExceeded
			}
			return []byte(`{"0001:3a:00.0":` + tc.row + `}`), nil
		}
		calls := 0
		w.Schedule(t.Context(), func(_ context.Context, link string, d *int) {
			calls++
			got := unknown
			if d != nil {
				got = *d
			}
			if link != "pcie.gpu3" || got != tc.want {
				t.Errorf("%s: %s delta %d, want %d", tc.row, link, got, tc.want)
			}
		})
		w.Wait()
		if calls != 1 {
			t.Fatalf("got %d records, want one", calls)
		}
	}
}

func TestReplayAmbiguousUUID(t *testing.T) {
	w := NewReplayWatch([]model.Endpoint{
		{ID: "gpu0", Kind: model.EndpointGPU, PCIeBDF: "0000:00:00.0"},
		{ID: "gpu1", Kind: model.EndpointGPU, PCIeBDF: "0000:01:00.0"},
	}, t.Logf)
	w.run = func(context.Context, string, ...string) ([]byte, error) {
		return []byte(`{"0000:00:00.0":{"UUID":"A","Count":9},"0000:01:00.0":{"UUID":"A","Count":8}}`), nil
	}
	w.Schedule(t.Context(), func(_ context.Context, _ string, d *int) {
		if d != nil {
			t.Error("ambiguous delta")
		}
	})
	w.Wait()
	if len(w.previous) != 0 {
		t.Fatal("kept an ambiguous baseline")
	}
}

func TestReplayLateChild(t *testing.T) {
	w := NewReplayWatch([]model.Endpoint{{ID: "gpu0", Kind: model.EndpointGPU, PCIeBDF: "0000:00:00.0"}}, t.Logf)
	release := make(chan struct{})
	defer close(release)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	w.run = func(context.Context, string, ...string) ([]byte, error) {
		cancel()
		<-release
		return nil, nil
	}
	if _, err := w.read(ctx); err == nil {
		t.Fatal("accepted canceled sample")
	}
	if _, err := w.read(t.Context()); err == nil || err.Error() != "previous NVML helper still exiting" {
		t.Fatalf("started another helper: %v", err)
	}
}

func TestReplayOverlapBreaksBaseline(t *testing.T) {
	w := NewReplayWatch([]model.Endpoint{{ID: "gpu0", Kind: model.EndpointGPU, PCIeBDF: "0000:00:00.0"}}, t.Logf)
	var got []int
	record := func(_ context.Context, _ string, d *int) {
		if d == nil {
			got = append(got, -1)
		} else {
			got = append(got, *d)
		}
	}
	sample := func(n string) {
		w.run = func(context.Context, string, ...string) ([]byte, error) {
			return []byte(`{"0000:00:00.0":{"UUID":"A","Count":` + n + `}}`), nil
		}
		w.Schedule(t.Context(), record)
		w.Wait()
	}
	sample("1")
	release := make(chan struct{})
	started := make(chan struct{})
	w.run = func(context.Context, string, ...string) ([]byte, error) {
		close(started)
		<-release
		return []byte(`{"0000:00:00.0":{"UUID":"A","Count":5}}`), nil
	}
	w.Schedule(t.Context(), record)
	<-started
	w.Schedule(t.Context(), record)
	close(release)
	w.Wait()
	sample("7")
	sample("9")
	if !slices.Equal(got, []int{-1, -1, -1, 2}) {
		t.Fatalf("unexpected replay deltas %v", got)
	}
}
