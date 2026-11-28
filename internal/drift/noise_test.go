package drift

import (
	"math"
	"strings"
	"testing"
	"time"

	"github.com/yuuki/hostping/internal/model"
)

// gauss is a deterministic source of standard normal values (SplitMix64 and
// the Box-Muller transform), so that the tests below read the same series
// on every run and every Go release.
type gauss struct{ state uint64 }

func (g *gauss) uniform() float64 {
	g.state += 0x9e3779b97f4a7c15
	z := g.state
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	z ^= z >> 31
	return (float64(z>>11) + 0.5) / (1 << 53)
}

func (g *gauss) normal() float64 {
	return math.Sqrt(-2*math.Log(g.uniform())) * math.Cos(2*math.Pi*g.uniform())
}

// noisyPaths runs paths independent paths for days days, one reading a day:
// level(day) times a normal scatter of sigma. It returns, per path, the day
// (from 0) it was first drifted on, -1 for never, how often its verdict
// changed, and its bandwidth finding after the last day, if any.
func noisyPaths(paths, days int, sigma float64, level func(day int) float64) (first, flips []int, last []*model.DriftFinding) {
	for p := 0; p < paths; p++ {
		g := &gauss{state: uint64(p + 1)}
		tr := New(testTh, []PathIdent{gpuPath}, nil, File{})
		now := start
		firstDay, n, was := -1, 0, false
		var res Result
		for d := 0; d < days; d++ {
			bw := baseBW * level(d) * (1 + sigma*g.normal())
			res = tr.Observe(now, []Sample{{RNIC: "rnic0", Endpoint: "gpu0", Reading: Reading{BandwidthBPS: bw, LatP50Ns: baseP50, LatP99Ns: baseP99}}}, Software{})
			now = now.Add(24 * time.Hour)
			st := res.Paths[0].Status
			if st == model.DriftUnknown {
				continue
			}
			is := st == model.DriftDrifted
			if is && firstDay < 0 {
				firstDay = d
			}
			if is != was {
				n++
			}
			was = is
		}
		var f *model.DriftFinding
		for i := range res.Summary.Findings {
			if res.Summary.Findings[i].Signal == model.DriftBandwidth {
				f = &res.Summary.Findings[i]
			}
		}
		first, flips, last = append(first, firstDay), append(flips, n), append(last, f)
	}
	return first, flips, last
}

func count(xs []int, ok func(int) bool) int {
	n := 0
	for _, x := range xs {
		if ok(x) {
			n++
		}
	}
	return n
}

// Noise alone is not drift. A path whose daily medians scatter by up to 2%
// around one level is not reported in a year, and at 5% the bar that
// follows the scatter keeps it to a few paths in a hundred.
func TestNoiseAloneIsNotDrift(t *testing.T) {
	const paths = 150
	for _, c := range []struct {
		sigma float64
		most  int // most paths that may ever be drifted
	}{{0.005, 0}, {0.01, 0}, {0.02, 0}, {0.05, 6}} {
		first, flips, _ := noisyPaths(paths, 365, c.sigma, flat)
		ever := count(first, func(d int) bool { return d >= 0 })
		if ever > c.most {
			t.Errorf("scatter %.1f%%: %d of %d paths drifted in a year, want at most %d", c.sigma*100, ever, paths, c.most)
		}
		if n := count(flips, func(n int) bool { return n > 2 }); n > 1 {
			t.Errorf("scatter %.1f%%: %d paths changed their verdict more than twice", c.sigma*100, n)
		}
	}
}

// A decay of 0.3% a day is found through a day-to-day scatter of 1%, about
// three weeks after it began, and read as gradual, whether the window still
// holds the days before it began or not.
func TestGradualDriftInNoise(t *testing.T) {
	decay := func(d int) float64 {
		if d < 20 {
			return 1
		}
		return 1 - 0.003*float64(d-20)
	}
	for _, days := range []int{45, 60} {
		first, flips, last := noisyPaths(200, days, 0.01, decay)
		// 25 days in, a few paths are not found yet.
		if n := count(first, func(d int) bool { return d >= 20+10 && d < 20+32 }); n < 185 {
			t.Errorf("after %d days: %d of 200 paths were first drifted 10 to 32 days into the decay, want nearly all", days, n)
		}
		if n := count(flips, func(n int) bool { return n > 1 }); n > 10 {
			t.Errorf("after %d days: %d paths changed their verdict more than once on the way down", days, n)
		}
		gradual := 0
		for _, f := range last {
			if f != nil && f.Shape == model.DriftShapeGradual {
				gradual++
			}
		}
		if gradual < 180 {
			t.Errorf("after %d days: %d of 200 findings are gradual, want nearly all", days, gradual)
		}
	}
}

// A drop of 8% from one day to the next is found within a week through a
// scatter of 1%, read as a step and dated to the day.
func TestStepInNoise(t *testing.T) {
	step := func(d int) float64 {
		if d < 40 {
			return 1
		}
		return 0.92
	}
	first, _, last := noisyPaths(200, 55, 0.01, step)
	if n := count(first, func(d int) bool { return d >= 40+3 && d <= 40+7 }); n < 198 {
		t.Errorf("%d of 200 paths were first drifted 3 to 7 days after the step, want nearly all", n)
	}
	onTheDay := 0
	for _, f := range last {
		if f != nil && f.Shape == model.DriftShapeStep && f.StepOn == dateOf(dayOf(start)+40) {
			onTheDay++
		}
	}
	if onTheDay < 195 {
		t.Errorf("%d of 200 findings are a step dated to the day, want nearly all", onTheDay)
	}
	// Two months later the step has left the window: sustained.
	_, _, last = noisyPaths(200, 100, 0.01, step)
	sustained := 0
	for _, f := range last {
		if f != nil && f.Shape == model.DriftShapeSustained {
			sustained++
		}
	}
	if sustained < 190 {
		t.Errorf("%d of 200 findings are sustained once the step is older than the window, want nearly all", sustained)
	}
}

// simulated is what one path did over a simulation.
type simulated struct {
	// drifted says, per day, whether the path was judged drifted.
	drifted []bool
	// withdrawn counts the log lines that take a verdict back.
	withdrawn int
}

// simulate runs one path for days days, one reading a day.
func simulate(days int, read func(day int) Reading) simulated {
	tr := New(testTh, []PathIdent{gpuPath}, nil, File{})
	now := start
	var out simulated
	for d := 0; d < days; d++ {
		res := tr.Observe(now, []Sample{{RNIC: "rnic0", Endpoint: "gpu0", Reading: read(d)}}, Software{})
		now = now.Add(24 * time.Hour)
		out.drifted = append(out.drifted, res.Paths[0].Status == model.DriftDrifted)
		for _, l := range res.Logs {
			if strings.Contains(l, "recovered") || strings.Contains(l, "no longer counted") {
				out.withdrawn++
			}
		}
	}
	return out
}

// The two things the verdict has to do at once, on synthetic paths with
// fixed seeds.
//
// A healthy path whose readings only scatter is reported now and then: its
// reference week happened to be good, or the estimate of its scatter came
// out low. Such a verdict must end within days. A threshold that is frozen
// when the signal drifts, and can only rise by scatter seen on the better
// side of the reference, keeps it for months: the reference that produced
// it is the one thing that never changes.
//
// A path that is degraded on most days and fine on the others must stay
// reported, however much it moves between its two levels.
//
// The bounds of the first part are what the first form of the rule, which
// took the scatter as it came and let a verdict go on the median alone,
// reached on the same seeds (in comments), with a little room. That rule
// failed the second part.
func TestNoiseVerdictsEndAndDegradationStays(t *testing.T) {
	const paths, year = 500, 365
	for _, c := range []struct {
		name string
		read func(g *gauss) Reading
		// The most paths ever reported, drifted path-days, and days of the
		// longest verdict.
		ever, days, longest int
	}{
		// First form: 4 paths, 23 path-days, longest 8. With the threshold
		// frozen at entry: 4, 79, 45.
		{"all three signals scatter by 2%", func(g *gauss) Reading {
			return Reading{BandwidthBPS: baseBW * (1 + 0.02*g.normal()), LatP50Ns: baseP50 * (1 + 0.02*g.normal()), LatP99Ns: baseP99 * (1 + 0.02*g.normal())}
		}, 5, 25, 10},
		// First form: 4 paths, 68 path-days, longest 35. Frozen: 8, 160, 39.
		{"bandwidth and p50 scatter by 1%, p99 by 5%", func(g *gauss) Reading {
			return Reading{BandwidthBPS: baseBW * (1 + 0.01*g.normal()), LatP50Ns: baseP50 * (1 + 0.01*g.normal()), LatP99Ns: baseP99 * (1 + 0.05*g.normal())}
		}, 5, 70, 35},
		// First form: 4 paths, 16 path-days, longest 6. Frozen: 6, 413, 155,
		// and one path still drifted when the year ends.
		{"p99 scatters log-normally by 5%", func(g *gauss) Reading {
			return Reading{BandwidthBPS: baseBW, LatP50Ns: baseP50, LatP99Ns: baseP99 * math.Exp(0.05*g.normal())}
		}, 5, 30, 10},
	} {
		ever, days, longest, atEnd := 0, 0, 0, 0
		for p := 0; p < paths; p++ {
			g := &gauss{state: uint64(p + 1)}
			out := simulate(year, func(int) Reading { return c.read(g) })
			run, any := 0, false
			for _, on := range out.drifted {
				if !on {
					run = 0
					continue
				}
				run++
				days++
				any = true
				longest = max(longest, run)
			}
			if any {
				ever++
			}
			if run > 0 {
				atEnd++
			}
		}
		t.Logf("%s: %d of %d healthy paths reported in a year, %d drifted path-days, longest verdict %d days, %d drifted at the end", c.name, ever, paths, days, longest, atEnd)
		if ever > c.ever || days > c.days || longest > c.longest || atEnd != 0 {
			t.Errorf("%s: %d paths reported, %d drifted path-days, longest verdict %d days, %d still drifted at the end: want at most %d, %d and %d, and none at the end",
				c.name, ever, days, longest, atEnd, c.ever, c.days, c.longest)
		}
	}

	// A device that reads 15% low on two days out of three, from day 30 on.
	// It is reported within days and stays reported, and no verdict is
	// taken back.
	g := &gauss{state: 7}
	out := simulate(150, func(d int) Reading {
		level := 1.0
		if d >= 30 && d%3 != 0 {
			level = 0.85
		}
		return Reading{BandwidthBPS: baseBW * level * (1 + 0.005*g.normal()), LatP50Ns: baseP50, LatP99Ns: baseP99}
	})
	first := -1
	for d, on := range out.drifted {
		if on && first < 0 {
			first = d
		}
		if first >= 0 && !on {
			t.Fatalf("15%% low on two days in three: not drifted on day %d, drifted since day %d", d, first)
		}
	}
	if first < 33 || first > 40 || out.withdrawn != 0 {
		t.Errorf("15%% low on two days in three: first drifted on day %d with %d verdicts taken back, want within days of the onset on day 30 and none taken back", first, out.withdrawn)
	}

	// The same on random days, over many paths: a path that reads 15% low
	// on more than half of its days is reported on nearly all of them and
	// is not taken back again and again. (The first form of the rule: 31%
	// of the days and 5.2 verdicts taken back per path at 55%.)
	const many, days = 100, 150
	for _, c := range []struct {
		share      float64 // share of days that read low
		minDrifted float64 // least share of the days 60..149 judged drifted
		maxLines   float64 // most verdicts taken back per path
	}{
		{0.55, 0.85, 2.0},
		{0.65, 0.93, 1.0},
		{0.75, 0.98, 0.4},
		{1.00, 1.00, 0},
	} {
		drifted, total, lines := 0, 0, 0
		for p := 0; p < many; p++ {
			g := &gauss{state: uint64(p + 1)}
			out := simulate(days, func(d int) Reading {
				level := 1.0
				if d >= 30 && g.uniform() < c.share {
					level = 0.85
				}
				return Reading{BandwidthBPS: baseBW * level * (1 + 0.005*g.normal()), LatP50Ns: baseP50, LatP99Ns: baseP99}
			})
			for _, on := range out.drifted[60:] {
				total++
				if on {
					drifted++
				}
			}
			lines += out.withdrawn
		}
		share, perPath := float64(drifted)/float64(total), float64(lines)/many
		t.Logf("15%% low on %.0f%% of days: drifted on %.0f%% of the days after the first month, %.2f verdicts taken back per path", c.share*100, share*100, perPath)
		if share < c.minDrifted || perPath > c.maxLines {
			t.Errorf("low on %.0f%% of days: drifted on %.0f%% of the days after the first month, %.2f verdicts taken back per path; want at least %.0f%% and at most %.1f",
				c.share*100, share*100, perPath, c.minDrifted*100, c.maxLines)
		}
	}
}
