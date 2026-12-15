package monitor

import (
	"math"
	"math/rand"
	"regexp"
	"strconv"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/pci"
)

// Bit errors arrive at random, so what a link counts in a minute is a Poisson
// number around its rate, and a link that runs near its budget is over it in
// many single windows. These tests drive the judgement with such counts, from
// fixed seeds, and pin how it behaves around the budget: the numbers
// docs/design.md quotes are the ones logged here.

// poissonCount draws a Poisson count of mean lambda (Knuth's method).
func poissonCount(rng *rand.Rand, lambda float64) uint64 {
	if lambda <= 0 {
		return 0
	}
	limit := math.Exp(-lambda)
	k, p := uint64(0), 1.0
	for {
		p *= rng.Float64()
		if p <= limit {
			return k
		}
		k++
	}
}

// noiseLink drives a pcieWatch through one-minute windows of one Gen4 x16
// link, one sample a window, with as little work per window as the watch
// allows: the statistical tests take hundreds of thousands of them.
type noiseLink struct {
	t      *testing.T
	w      *pcieWatch
	now    time.Time
	logs   []string
	badTLP uint64
	last   model.PCIePassive
	// quiet is the counters of an end that never errs, shared by every
	// sample: the watch keeps what it is handed and never writes to it.
	quiet pci.LinkErrors
}

func newNoiseLink(t *testing.T) *noiseLink {
	t.Helper()
	l := &noiseLink{t: t, now: time.Unix(1_700_000_000, 0), quiet: zeroErrors()}
	l.w = newPCIeWatch(1e-12, func(f string, a ...any) { l.logs = append(l.logs, f) })
	l.window(0) // the baseline
	return l
}

// window counts n Bad TLPs at the device end over one minute and takes the
// sample that closes it.
func (l *noiseLink) window(n uint64) {
	l.badTLP += n
	l.now = l.now.Add(time.Minute)
	dev := pci.LinkErrors{
		Correctable:   map[string]uint64{pci.AERRxErr: 0, pci.AERBadTLP: l.badTLP, pci.AERBadDLLP: 0, pci.AERRollover: 0, pci.AERTimeout: 0},
		Uncorrectable: l.quiet.Uncorrectable,
	}
	l.last = l.w.observe(l.now, []PCIeLinkSample{{Link: "pcie.rnic0", Device: "rnic0", ConfigOK: true,
		Config: model.PCIeConfig{BDF: scriptDev, Speed: gen4, Width: 16, MaxSpeed: gen4, MaxWidth: 16, PortMaxSpeed: gen4, PortMaxWidth: 16},
		Ends:   []PCIeEndSample{{BDF: scriptPort, Port: true, Errors: l.quiet}, {BDF: scriptDev, Errors: dev}}}})
}

// state is the finding state of the link, "" without one.
func (l *noiseLink) state() model.PCIeLinkState {
	if len(l.last.Findings) == 0 {
		return ""
	}
	return l.last.Findings[0].State
}

var (
	evidenceAcross = regexp.MustCompile(`; ([0-9.]+)/min across the last \d+ windows against the ([0-9.]+)/min the budget allows them`)
	evidenceFirst  = regexp.MustCompile(`^([0-9.]+) link errors/min against a budget of ([0-9.]+)/min in the last window, the one window judged so far`)
)

// standsOnItsEvidence fails the test unless the rate finding f shows a rate
// above what the budget allows the windows it looks back over: in its
// numbers, and with text also in the evidence built from them.
func standsOnItsEvidence(t *testing.T, f model.PCIeLinkFinding, text bool) {
	t.Helper()
	if f.RecentErrorsPerMinute <= f.RecentBudgetPerMinute {
		t.Fatalf("%s finding at %v errors a minute across its windows, which the budget allows %v: %+v", f.State, f.RecentErrorsPerMinute, f.RecentBudgetPerMinute, f)
	}
	if !text {
		return
	}
	ev := f.Evidence()
	m := evidenceAcross.FindStringSubmatch(ev)
	if m == nil {
		m = evidenceFirst.FindStringSubmatch(ev)
	}
	if m == nil {
		t.Fatalf("%s finding whose evidence names no rate across its windows: %q", f.State, ev)
	}
	rate, err1 := strconv.ParseFloat(m[1], 64)
	allowed, err2 := strconv.ParseFloat(m[2], 64)
	if err1 != nil || err2 != nil || rate <= allowed {
		t.Fatalf("%s finding whose evidence reads %s against %s: %q", f.State, m[1], m[2], ev)
	}
}

// A Gen4 x16 link is allowed 15.36 link errors a minute, 16 rounded up. With
// random errors at a steady rate, for 14 days each: a link at or below its
// budget is never a finding, a link well over it is a verdict almost all the
// time, and in between lies a band the budget is no sharp threshold in.
// Whenever a finding stands, its evidence shows a rate above what the budget
// allows.
func TestPCIeWatchRandomErrorsAroundTheBudget(t *testing.T) {
	const windows = 14 * 24 * 60
	for _, tc := range []struct {
		rate float64
		// atLeast and atMost bound the share of the windows the link is
		// sustained in.
		atLeast, atMost float64
		// quiet is set for the rates that must leave no finding and no log
		// line at all.
		quiet bool
	}{
		{rate: 12, quiet: true},
		{rate: 13, quiet: true},
		{rate: 14, quiet: true},
		{rate: 15, quiet: true},
		{rate: 15.36, quiet: true},
		{rate: 16, atMost: 0.05},
		{rate: 17, atLeast: 0.15, atMost: 0.60},
		{rate: 18, atLeast: 0.90, atMost: 1},
		{rate: 20, atLeast: 0.99, atMost: 1},
		{rate: 25, atLeast: 0.999, atMost: 1},
	} {
		t.Run(strconv.FormatFloat(tc.rate, 'f', -1, 64), func(t *testing.T) {
			t.Parallel()
			s := newNoiseLink(t)
			rng := rand.New(rand.NewSource(int64(tc.rate * 100)))
			var errors uint64
			sustained, suspect, verdicts := 0, 0, 0
			was := model.PCIeLinkState("")
			for i := 0; i < windows; i++ {
				n := poissonCount(rng, tc.rate)
				errors += n
				s.window(n)
				state := s.state()
				switch state {
				case model.PCIeLinkSustained:
					sustained++
					if was != model.PCIeLinkSustained {
						verdicts++
					}
				case model.PCIeLinkSuspect:
					suspect++
				}
				if state != "" {
					// The numbers on every window; the text, which is
					// built from them, when the state changes and now and
					// then in between.
					standsOnItsEvidence(t, s.last.Findings[0], state != was || i%101 == 0)
				}
				was = state
			}
			share := float64(sustained) / windows
			t.Logf("%5.2f errors a minute (%3.0f%% of the budget), measured %.2f: sustained %5.1f%% of 14 days in %d separate verdicts, suspect %4.1f%%, %d log lines",
				tc.rate, 100*tc.rate/15.36, float64(errors)/windows, 100*share, verdicts, 100*float64(suspect)/windows, len(s.logs))
			if tc.quiet && (sustained != 0 || suspect != 0 || len(s.logs) != 0) {
				t.Errorf("%v errors a minute, at or below the budget: sustained in %d windows, suspect in %d, logged %q", tc.rate, sustained, suspect, s.logs)
			}
			if share < tc.atLeast || share > tc.atMost {
				t.Errorf("%v errors a minute: sustained %.1f%% of the time, want between %.1f%% and %.1f%%", tc.rate, 100*share, 100*tc.atLeast, 100*tc.atMost)
			}
		})
	}
}

// A daemon that starts, or a link whose counters were reset, has few windows
// to look back over, and looks at them again with every window that is
// added. Three standard deviations hold there too: within the first 45
// minutes a link at its budget is accused in a fraction of a percent of the
// starts, and one a little below it almost never.
func TestPCIeWatchRandomErrorsAfterAFreshStart(t *testing.T) {
	const starts, windows = 400, 45
	for _, tc := range []struct {
		rate   float64
		atMost int
	}{{14, 1}, {15, 4}, {15.36, 4}} {
		t.Run(strconv.FormatFloat(tc.rate, 'f', -1, 64), func(t *testing.T) {
			t.Parallel()
			rng := rand.New(rand.NewSource(int64(tc.rate * 1000)))
			verdicts := 0
			for start := 0; start < starts; start++ {
				s := newNoiseLink(t)
				for i := 0; i < windows; i++ {
					s.window(poissonCount(rng, tc.rate))
					if s.state() == model.PCIeLinkSustained {
						verdicts++
						break
					}
				}
			}
			t.Logf("%v errors a minute: a verdict within %d minutes of a fresh start in %d of %d starts", tc.rate, windows, verdicts, starts)
			if verdicts > tc.atMost {
				t.Errorf("%v errors a minute: a verdict in %d of %d fresh starts, want at most %d", tc.rate, verdicts, starts, tc.atMost)
			}
		})
	}
}

// Bursts on top of random errors. A link that runs within its budget, even
// close to it, is over the budget in single windows again and again by
// chance, and those windows must not turn one burst, or two, into a link
// that "errs repeatedly". Three bursts, a minute in every three, are a
// verdict whatever the background.
func TestPCIeWatchBurstsOverRandomErrors(t *testing.T) {
	const trials, warmup = 50, 35
	for _, background := range []float64{0, 8, 12, 14} {
		t.Run(strconv.FormatFloat(background, 'f', -1, 64), func(t *testing.T) {
			t.Parallel()
			for _, tc := range []struct {
				bursts int
				size   uint64
				want   bool
			}{
				{1, 100_000, false},
				{2, 100_000, false},
				{2, 200, false},
				{3, 100_000, true},
				{3, 1200, true},
			} {
				rng := rand.New(rand.NewSource(int64(background*1000) + int64(tc.bursts)*7 + int64(tc.size)))
				verdicts := 0
				for trial := 0; trial < trials; trial++ {
					s := newNoiseLink(t)
					became := false
					// The background alone, then the bursts three windows
					// apart, then the 30 windows that look back on them.
					for i := 0; i < warmup+3*tc.bursts+model.PCIeRecentWindows; i++ {
						n := poissonCount(rng, background)
						if b := i - warmup; b >= 0 && b%3 == 0 && b/3 < tc.bursts {
							n += tc.size
						}
						s.window(n)
						if i < warmup && s.state() != "" {
							t.Fatalf("background of %v errors a minute, window %d: %+v before any burst", background, i+1, s.last.Findings)
						}
						if s.state() == model.PCIeLinkSustained {
							became = true
						}
						if s.state() != "" {
							standsOnItsEvidence(t, s.last.Findings[0], i%7 == 0)
						}
					}
					if became {
						verdicts++
					}
				}
				if tc.want && verdicts != trials {
					t.Errorf("%d bursts of %d on %v errors a minute: a verdict in %d of %d trials, want all", tc.bursts, tc.size, background, verdicts, trials)
				}
				if !tc.want && verdicts != 0 {
					t.Errorf("%d burst(s) of %d on %v errors a minute: a verdict in %d of %d trials, want none", tc.bursts, tc.size, background, verdicts, trials)
				}
			}
		})
	}
}

// Taking the maximum before accumulating the windows biases both directions
// upward, even though neither end exceeds its own allowance over time.
func TestPCIeWatchIndependentEnds(t *testing.T) {
	s := newLinkScript(t, 1e-12)
	s.sample(0)
	rng := rand.New(rand.NewSource(53))
	const windows = 14 * 24 * 60
	sustained := 0
	for range windows {
		s.port.Correctable[pci.AERBadTLP] += poissonCount(rng, 15)
		s.dev.Correctable[pci.AERBadTLP] += poissonCount(rng, 15)
		s.sample(time.Minute)
		if s.state() == model.PCIeLinkSustained {
			sustained++
		}
	}
	if sustained != 0 {
		t.Fatalf("two independent ends at 15/min: sustained for %d of %d minutes", sustained, windows)
	}
}
