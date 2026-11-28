package drift

import (
	"math"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

// A path that scatters to both sides of its level needs a larger change than
// --drift-th: three times its day-to-day scatter. The threshold in force is
// part of the path's state, so that a change above --drift-th that is not
// reported can be explained.
func TestScatterRaisesTheThreshold(t *testing.T) {
	// At its level, 6% above it, at its level, 6% below it, and again: a
	// day-to-day difference of 6% around a reference at the level.
	swing := func(i int) float64 { return 1 + 0.06*float64([]int{0, 1, 0, -1}[i%4]) }
	s := newSeries(t)
	s.days(60, swing)
	if s.last.Status != model.DriftStable || s.flips != 0 {
		t.Fatalf("status %s after %d flips, want stable throughout", s.last.Status, s.flips)
	}
	// The mean absolute difference, 6%, over 0.790 is a scatter of 7.6%.
	want := 3 * (0.06 / 0.790)
	if th := threshold(t, s.last, model.DriftBandwidth); th < want*0.999 || th > want*1.001 {
		t.Fatalf("threshold %v, want three times the day-to-day scatter, %v", th, want)
	}
	// The lower level alone, for good: 6% below the reference, and inside
	// what the path has shown of itself.
	s.days(7, func(int) float64 { return 0.94 })
	if s.last.Status != model.DriftStable {
		t.Fatalf("at its lower level for a week: %s, want stable", s.last.Status)
	}
	if c := change(t, s.last, model.DriftBandwidth); c < 0.059 || c > 0.061 {
		t.Fatalf("change %v, want the 6%% still reported", c)
	}
}

// A reference week that happened to be quiet does not make later scatter a
// drift. A path that then reads 6% low and 6% high in turn shows its scatter
// on the better side of the reference as well, and the 6% of its lower level
// are inside it. The first days after the reference cannot tell that yet:
// two days low and one high may be reported, and the report is taken back
// with the next day. Once the window is the path's scatter, it is not
// reported again.
func TestScatterAfterAQuietReference(t *testing.T) {
	// From day 8 on the path reads 6% low and 6% high in turn, low on four
	// days of every seven: the recent median is 6% below the reference.
	swing := func(i int) float64 {
		if i%7%2 == 0 {
			return 0.94
		}
		return 1.06
	}
	s := newSeries(t)
	s.days(7, flat)
	s.days(7, swing)
	if s.last.Status != model.DriftStable || s.flips > 2 {
		t.Fatalf("a week into the swing: %s after %d flips, want any early report taken back", s.last.Status, s.flips)
	}
	s.flips, s.logs = 0, nil
	s.days(90, swing)
	if c := change(t, s.last, model.DriftBandwidth); c < 0.059 || c > 0.061 {
		t.Fatalf("change %v, want the 6%% of the lower level", c)
	}
	if s.last.Status != model.DriftStable || s.flips != 0 || len(s.logs) != 0 {
		t.Fatalf("status %s after %d flips, want stable throughout: the path scatters by more than it moved (%q)", s.last.Status, s.flips, s.logs)
	}
	if th := threshold(t, s.last, model.DriftBandwidth); th < 0.30 {
		t.Fatalf("threshold %v, want it far above the 6%% the path reads low", th)
	}
	// The same level without the scatter is a drift, from the first verdict
	// on.
	q := newSeries(t)
	q.days(7, flat)
	q.days(90, func(int) float64 { return 0.94 })
	if q.last.Status != model.DriftDrifted || q.flips != 0 {
		t.Fatalf("6%% down on a quiet path: %s after %d flips", q.last.Status, q.flips)
	}
}

// A device that is degraded on some days and fine on others moves a lot from
// day to day, but only ever to the worse side of its reference. That
// movement is the degradation. It must not count as scatter, raise the
// threshold and report the path as recovered while it reads as low as when
// it was reported.
func TestIntermittentDegradationIsNotScatter(t *testing.T) {
	g := &gauss{state: 7}
	s := newSeries(t)
	first := -1
	for d := 0; d < 150; d++ {
		level := 1.0
		if d >= 30 && d%3 != 0 {
			level = 0.85 // low on two days out of three
		}
		got := s.day(baseBW*level*(1+0.005*g.normal()), baseP50, baseP99)
		if got.Status == model.DriftDrifted && first < 0 {
			first = d
		}
		if first >= 0 && got.Status != model.DriftDrifted {
			t.Fatalf("day %d: %s at a change of %.1f%%, drifted since day %d: %q", d, got.Status, change(t, got, model.DriftBandwidth)*100, first, s.logs)
		}
	}
	if first < 33 || first > 40 {
		t.Fatalf("first drifted on day %d, want within days of the onset on day 30", first)
	}
	if s.logged("recovered") || s.logged("no longer counted") {
		t.Fatalf("the verdict was withdrawn: %q", s.logs)
	}
	// The threshold is computed from the window every day, and stays where
	// it was when the path was reported: the healthy days scatter by 0.5%,
	// and three times three times that is all the movement counts for.
	f := s.finding(model.DriftBandwidth)
	if f.Threshold < 0.05 || f.Threshold > 0.06 || f.Change < 0.14 || f.WorseDays < 4 || f.RecentDays != 7 {
		t.Fatalf("finding = %+v, want a threshold of 5 to 6%%, a change of 15%% and most recent days worse", f)
	}
	if th := threshold(t, s.last, model.DriftBandwidth); th != f.Threshold {
		t.Fatalf("threshold in the path's state = %v, want the finding's %v", th, f.Threshold)
	}
}

// Low days among the seven reference days are not scatter either. Two of
// them leave the reference where the other five put it and the threshold at
// --drift-th, so a lasting loss beyond it is reported.
func TestLowReferenceDaysDoNotRaiseTheThreshold(t *testing.T) {
	for _, dip := range []float64{0.97, 0.95, 0.90, 0.85} {
		g := &gauss{state: 3}
		s := newSeries(t)
		for d := 0; d < 7; d++ {
			level := 1.0
			if d == 2 || d == 5 {
				level = dip
			}
			s.day(baseBW*level*(1+0.002*g.normal()), baseP50, baseP99)
		}
		s.days(60, func(int) float64 { return 1 + 0.002*g.normal() })
		if th := threshold(t, s.last, model.DriftBandwidth); th != 0.05 {
			t.Errorf("two reference days at %.0f%%: threshold %v two months later, want 0.05", dip*100, th)
		}
		if ref := s.tr.File().Paths[gpuPath.Key].Ref.BandwidthBPS; ref < baseBW*0.995 || ref > baseBW*1.005 {
			t.Errorf("two reference days at %.0f%%: reference %v, want the level of the other five", dip*100, ref)
		}
		s.days(40, func(int) float64 { return 0.92 * (1 + 0.002*g.normal()) })
		if s.last.Status != model.DriftDrifted {
			t.Errorf("two reference days at %.0f%%: a lasting loss of 8%% is %s with threshold %v, want drifted", dip*100, s.last.Status, threshold(t, s.last, model.DriftBandwidth))
		}
	}
}

// While the low reference days are still in a young window they hold the
// first verdict up for some days, not for good: the window cannot tell them
// from scatter until it has grown past them.
func TestLowReferenceDaysInTheWindow(t *testing.T) {
	s := newSeries(t)
	s.days(7, func(i int) float64 {
		if i == 2 || i == 5 {
			return 0.90
		}
		return 1
	})
	first := 0
	for d := 8; d <= 21; d++ {
		if got := s.day(baseBW*0.92, baseP50, baseP99); got.Status == model.DriftDrifted && first == 0 {
			first = d
		}
	}
	if first < 11 || first > 17 {
		t.Fatalf("8%% down right after a reference week with two low days: first drifted on day %d, want within a week of the first verdict on day 11", first)
	}
	if s.last.Status != model.DriftDrifted || threshold(t, s.last, model.DriftBandwidth) != 0.05 {
		t.Fatalf("on day 21: %s with threshold %v, want drifted at --drift-th", s.last.Status, threshold(t, s.last, model.DriftBandwidth))
	}
}

// A path that read at a lower level on a minority of its reference days and
// reads there on every day now is reported. The lower level is not scatter:
// treating it as such is what hid a device that throttles on some days. See
// docs/design.md for what that costs on platforms with two healthy levels.
func TestLowerLevelOfTheReferenceIsNotScatter(t *testing.T) {
	s := newSeries(t)
	s.days(7, func(i int) float64 { return 1 - 0.08*float64(i%2) }) // 4 days fast, 3 slow
	s.days(5, func(int) float64 { return 0.92 })
	if s.last.Status != model.DriftDrifted {
		t.Fatalf("status %s on day 12, want drifted within a day of the first verdict", s.last.Status)
	}
	s.flips = 0
	s.days(30, func(int) float64 { return 0.92 })
	if s.last.Status != model.DriftDrifted || s.flips != 0 {
		t.Fatalf("status %s after %d flips, want drifted throughout", s.last.Status, s.flips)
	}
	if f := s.finding(model.DriftBandwidth); f.Threshold != 0.05 || f.Change < 0.079 || f.Change > 0.081 {
		t.Fatalf("finding = %+v, want 8%% against a threshold of 5%%", f)
	}
}

// Scatter that the path only shows once it is drifted raises its threshold
// when it shows on the better side of the reference too, and only then.
func TestThresholdOfADriftedSignal(t *testing.T) {
	// Drifted at 8% down, quiet. Then the path starts to swing by 10%
	// around its reference: the days it reads low are within its scatter.
	s := newSeries(t)
	s.days(7, flat)
	s.days(10, func(int) float64 { return 0.92 })
	if s.last.Status != model.DriftDrifted {
		t.Fatalf("8%% down: %s", s.last.Status)
	}
	s.days(40, func(i int) float64 { return 1 + 0.10*float64(1-2*(i%2)) })
	if s.last.Status != model.DriftStable {
		t.Fatalf("swinging 10%% around the reference: %s, want the verdict withdrawn", s.last.Status)
	}
	// Drifted at 8% down, then 20% down on every other day: more movement,
	// all of it below the reference. The threshold stays.
	q := newSeries(t)
	q.days(7, flat)
	q.days(10, func(int) float64 { return 0.92 })
	q.days(60, func(i int) float64 { return 1 - 0.20*float64(i%2) })
	if q.last.Status != model.DriftDrifted || q.flips != 0 || threshold(t, q.last, model.DriftBandwidth) != 0.05 {
		t.Fatalf("20%% down on every other day: %s after %d flips with threshold %v", q.last.Status, q.flips, threshold(t, q.last, model.DriftBandwidth))
	}
}

// repeat is the values of pattern, over and over, n of them.
func repeat(n int, pattern ...float64) []float64 {
	xs := make([]float64, n)
	for i := range xs {
		xs[i] = pattern[i%len(pattern)]
	}
	return xs
}

func near(got, want float64) bool { return math.Abs(got-want) <= 0.0005*math.Abs(want) }

// What the scatter of a window is made of, on the values themselves. Higher
// is worse here, as scatter is given its values.
func TestScatterEstimates(t *testing.T) {
	// A full window that reads 1 better and 1 worse than its reference in
	// turn. Its day-to-day differences are all 2: a scatter of 2/0.790.
	swing := repeat(30, -1, 1)
	if got, want := dayScatter(swing), 2/0.790; !near(got, want) {
		t.Errorf("day-to-day scatter of a swing of 2: %v, want %v", got, want)
	}
	// Its days sit at two levels, close together at either end, so only the
	// days that read better than the reference bear the scatter out: half
	// of them lie 1 on the better side, and a normal scatter whose best
	// tenth reaches that far has a standard deviation of 1/1.2816. With a
	// slack of 3 that is less than the day-to-day scatter, and with 4 more.
	if got, want := scatter(swing, 0, 3), 3*(1/1.2816); !near(got, want) {
		t.Errorf("scatter of a swing around the reference, slack 3: %v, want %v", got, want)
	}
	if got, want := scatter(swing, 0, 4), dayScatter(swing); got != want {
		t.Errorf("scatter of a swing around the reference, slack 4: %v, want its day-to-day scatter %v", got, want)
	}
	// Days that are at the reference or 5 worse, in turn, move as much from
	// day to day, and nothing bears it out: no day is better than the
	// reference, and the days at either end sit together.
	oneSided := repeat(30, 0, 5)
	if got := dayScatter(oneSided); got < 6 {
		t.Errorf("day-to-day scatter of days at the reference or 5 worse: %v, want it large: that is why it must not count alone", got)
	}
	for _, slack := range []float64{3, 4} {
		if got := scatter(oneSided, 0, slack); got != 0 {
			t.Errorf("scatter of days that are at the reference or worse, slack %v: %v, want 0", slack, got)
		}
	}
	// The same days against a reference that lies between their two levels
	// are a swing around it.
	if got, want := scatter(oneSided, 2.5, 3), 3*(2.5/1.2816); !near(got, want) {
		t.Errorf("scatter of days on both sides of the reference: %v, want %v", got, want)
	}
	// Noisy days that all read worse than the reference show nothing on its
	// better side. They are spread out among themselves at both ends, and
	// that bears their scatter out without the reference.
	noisy := []float64{0.2, -1.3, 0.9, -0.4, 1.6, -0.8, 0.1, -1.9, 0.6, -0.2, 1.1, -0.6, 0.4, -1.1, 1.3, -0.1, 0.7, -1.5, 0.3, -0.7, 1.0, -0.3, 0.5, -0.9, 1.4, 0.0, -1.2, 0.8, -0.5, 1.2}
	if up := upsideOfReference(sorted(noisy), -3); up != 0 {
		t.Errorf("upside against a reference better than every day: %v, want 0", up)
	}
	if got := scatter(noisy, -3, 3); got != dayScatter(noisy) || got == 0 {
		t.Errorf("scatter of noisy days below their reference: %v, want their day-to-day scatter %v", got, dayScatter(noisy))
	}
	// Fewer than 8 values are no window.
	if got := scatter(swing[:7], 0, 4); got != 0 {
		t.Errorf("scatter of 7 values: %v, want 0", got)
	}
	if got := scatter(swing[:8], 0, 4); got == 0 {
		t.Errorf("scatter of 8 values: %v", got)
	}
}

// The spread of the days at one end of the window among themselves, for the
// end where they lie closer.
func TestTailSpread(t *testing.T) {
	ladder := func(n int) []float64 {
		xs := make([]float64, n)
		for i := range xs {
			xs[i] = float64((i * 7) % n) // 0..n-1 in another order
		}
		return xs
	}
	// A full window, 0..30: the best tenth lies at 3 and the best quarter at
	// 7.5, 4.5 apart, and the worst days mirror them. Between those two
	// quantiles of a normal distribution lie 1.2816-0.6745 = 0.6071
	// standard deviations.
	if got, want := tailSpread(sorted(ladder(31))), 4.5/0.6071; !near(got, want) {
		t.Errorf("0..30: %v, want %v", got, want)
	}
	// A young window, 0..10: the good days are its 7th best value, 6, which
	// is its 0.6 quantile and lies 5 from the best tenth at 1. Between the
	// 0.1 and the 0.6 quantile of a normal distribution lie 1.2816+0.2533
	// standard deviations.
	if got, want := tailSpread(sorted(ladder(11))), 5/1.5349; !near(got, want) {
		t.Errorf("0..10: %v, want %v", got, want)
	}
	if got := tailSpread(sorted(ladder(7))); got != 0 {
		t.Errorf("7 values: %v, want 0", got)
	}

	// Days at a healthy level (0) and a degraded one (15), in any share of
	// a full window, sit together at one end at least.
	for healthy := 0; healthy <= 30; healthy++ {
		xs := make([]float64, 30)
		for i := healthy; i < 30; i++ {
			xs[i] = 15
		}
		if got := tailSpread(sorted(xs)); got != 0 {
			t.Errorf("%d healthy days of 30: %v, want 0", healthy, got)
		}
	}
	// So does a young window with its 7 reference days healthy, whatever
	// came after them.
	for n := 8; n <= 30; n++ {
		xs := make([]float64, n)
		for i := 7; i < n; i++ {
			xs[i] = 15
		}
		if got := tailSpread(sorted(xs)); got != 0 {
			t.Errorf("7 healthy days of %d: %v, want 0", n, got)
		}
	}
	// With fewer healthy days than that, a young window is not told apart
	// from scatter until it has grown: the 7th best value is a degraded one.
	if got, want := tailSpread([]float64{0, 0, 0, 0, 0, 0, 15, 15, 15, 15}), 15/1.7123; !near(got, want) {
		t.Errorf("6 healthy days of 10: %v, want %v", got, want)
	}
	// Degraded days of varying depth do not hide healthy days that sit
	// together: the better end is the closer one.
	varying := []float64{0, 12, 18, 0, 10, 20, 0, 14, 16, 0, 11, 19, 0, 13, 17, 0, 15, 12, 0, 18, 10, 0, 20, 14, 0, 16, 11, 0, 19, 13}
	if got := tailSpread(sorted(varying)); got != 0 {
		t.Errorf("10 healthy days and 20 degraded ones of varying depth: %v, want 0", got)
	}
}

// The quantiles of the normal distribution that the estimates are built on.
func TestNormQuantile(t *testing.T) {
	for _, c := range []struct{ p, want float64 }{
		{0.5, 0},
		{0.10, -1.2815515655446004}, {0.25, -0.6744897501960817}, {0.40, -0.2533471031357997},
		{0.60, 0.2533471031357997}, {0.75, 0.6744897501960817}, {0.90, 1.2815515655446004},
		{0.975, 1.959963984540054}, {0.99, 2.3263478740408408},
		// The tails use another formula, from 0.02425 outwards.
		{0.001, -3.090232306167813}, {0.999, 3.090232306167813},
		{0.02, -2.053748910631823}, {0.03, -1.880793608151251},
	} {
		if got := normQuantile(c.p); math.Abs(got-c.want) > 1e-8 {
			t.Errorf("normQuantile(%v) = %v, want %v", c.p, got, c.want)
		}
	}
}

// How far the day-to-day scatter may exceed what the days show: 4 times for
// a signal that is not drifted, 3 times for one that is.
func TestThresholdSlack(t *testing.T) {
	// The p50 reads 10 ns better and 30 ns worse than its reference of
	// 1000 ns in turn. The days sit at two levels, so what bears the
	// scatter out is the days on the better side of the reference: half of
	// them lie 10 ns there, a scatter of 10/1.2816 ns. The day-to-day
	// differences, 40 ns, are far more.
	h := &PathHistory{Ref: &Reference{From: 1, To: 7, Reading: Reading{BandwidthBPS: baseBW, LatP50Ns: 1000, LatP99Ns: baseP99}}}
	for i := 0; i < 30; i++ {
		p50 := 990.0
		if i%2 == 1 {
			p50 = 1030
		}
		h.Days = append(h.Days, Day{Day: 8 + i, N: 1, Reading: Reading{BandwidthBPS: baseBW, LatP50Ns: p50, LatP99Ns: baseP99}})
	}
	p50 := signals[1]
	shown := 10 / 1.2816 / 1000
	if got, want := h.threshold(p50, 0.05, false), 3*4*shown; !near(got, want) {
		t.Errorf("threshold of a signal that is not drifted: %v, want 3 times 4 times what the days show, %v", got, want)
	}
	if got, want := h.threshold(p50, 0.05, true), 3*3*shown; !near(got, want) {
		t.Errorf("threshold of a drifted signal: %v, want 3 times 3 times what the days show, %v", got, want)
	}
	// --drift-th is the least it can be.
	if got := h.threshold(p50, 0.10, true); got != 0.10 {
		t.Errorf("threshold with --drift-th 0.10: %v", got)
	}
	// The bandwidth of these days does not move at all.
	if got := h.threshold(signals[0], 0.05, false); got != 0.05 {
		t.Errorf("threshold of a signal that does not move: %v, want --drift-th", got)
	}
}

// One bad day in a quiet window is not scatter: the fifth of the largest
// differences is left out.
func TestDayScatterLeavesOutTheLargestFifth(t *testing.T) {
	xs := make([]float64, 31)
	for i := range xs {
		xs[i] = 100
	}
	xs[10], xs[20], xs[25] = 50, 50, 50 // three bad days: six differences of 50 among 30
	if got := dayScatter(xs); got != 0 {
		t.Errorf("three bad days in 31: %v, want 0", got)
	}
	xs[5] = 50 // a fourth: eight differences, two more than the fifth left out
	if got, want := dayScatter(xs), (2*50.0/24)/0.790; got < want*0.999 || got > want*1.001 {
		t.Errorf("four bad days in 31: %v, want %v", got, want)
	}
}
