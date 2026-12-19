package drift

import (
	"math"
	"sort"
)

// median is the middle value of vs, the mean of the two middle values for an
// even count, and 0 for none. vs is not modified.
func median(vs []float64) float64 {
	if len(vs) == 0 {
		return 0
	}
	s := append([]float64(nil), vs...)
	sort.Float64s(s)
	mid := len(s) / 2
	if len(s)%2 == 1 {
		return s[mid]
	}
	// Halved before adding: the sum of two values near the largest float64
	// would overflow.
	return s[mid-1]/2 + s[mid]/2
}

// sorted is vs in ascending order. vs is not modified.
func sorted(vs []float64) []float64 {
	s := append([]float64(nil), vs...)
	sort.Float64s(s)
	return s
}

// quantile is the q-quantile (0 to 1) of vs by linear interpolation between
// the two nearest order statistics, and 0 for none. vs is not modified.
func quantile(vs []float64, q float64) float64 {
	return quantileOf(sorted(vs), q)
}

// quantileOf is quantile for values that are in ascending order already.
//
// Between two equal neighbours the result is their value exactly. The step
// from s[lo] is 0 then, also where the compiler fuses a multiply and an add
// into one instruction (arm64 does). s[lo]*(1-frac) + s[hi]*frac can miss
// that value by a unit in the last place, with or without fusion. The
// conversion of pos rounds it, so frac is the same on every architecture.
func quantileOf(s []float64, q float64) float64 {
	if len(s) == 0 {
		return 0
	}
	pos := float64(q * float64(len(s)-1))
	lo := int(math.Floor(pos))
	hi := int(math.Ceil(pos))
	frac := pos - float64(lo)
	return s[lo] + (s[hi]-s[lo])*frac
}

// scatter is how much of the movement of a path's daily values counts as
// noise, as a standard deviation. xs is the values of the window in time
// order and ref the reference, both turned so that higher is worse.
//
// Noise goes both ways. A path that scatters reads better than usual about
// as often as it reads worse, so its day-to-day scatter (dayScatter) shows
// at both ends of its window. A path that is degraded on some days and fine
// on others moves as much from day to day, but between two levels: that
// movement is the degradation, and it must not raise the threshold the
// degradation has to reach. So the day-to-day scatter counts only as far as
// the path's own days bear it out, with slack times what they show.
//
// They bear it out in two ways, and the larger counts. By days that read
// better than the reference (upsideOfReference), which shows a path that
// swings around its reference between two levels. And by the spread of the
// days at either end of the window among themselves (tailSpread), which
// does not depend on the reference: a path that only scatters has its days
// spread out at both ends, and a path with a healthy and a degraded level
// has days that sit close together at one end at least.
func scatter(xs []float64, ref, slack float64) float64 {
	s := sorted(xs)
	return math.Min(dayScatter(xs), slack*math.Max(upsideOfReference(s, ref), tailSpread(s)))
}

// upsideOfReference is how far the daily values s reach on the better side
// of ref, as the standard deviation of a normal scatter around ref that
// would reach as far: the distance from ref to the upsideQuantile of s (its
// best days), over the distance of that quantile from the mean of a normal
// distribution. It is 0 when the best days are no better than ref, and for
// fewer than minScatterDays values. s is in ascending order, and s and ref
// are turned so that higher is worse.
func upsideOfReference(s []float64, ref float64) float64 {
	if len(s) < minScatterDays {
		return 0
	}
	return math.Max(0, ref-quantileOf(s, upsideQuantile)) / -normQuantile(upsideQuantile)
}

// tailSpread is how far apart the days at one end of s lie among
// themselves, as the standard deviation of a normal scatter with that
// spread, for the end where they lie closer: the distance from the
// upsideQuantile of s (its best days) to its good days, and the same from
// the worst days, each over the distance between those two quantiles of a
// normal distribution. It is 0 for fewer than minScatterDays values. s is in
// ascending order.
//
// The good days are the goodQuantile of s, and at least its refDays-th
// best value. While a path's reference days are still in its window, that
// many of its days are known to be healthy, and a quantile between fewer
// values than that is too rough to hold a threshold up: a young window
// would report noise.
func tailSpread(s []float64) float64 {
	n := len(s)
	if n < minScatterDays {
		return 0
	}
	lo := upsideQuantile
	hi := math.Max(goodQuantile, float64(refDays-1)/float64(n-1))
	width := normQuantile(hi) - normQuantile(lo)
	better := quantileOf(s, hi) - quantileOf(s, lo)
	worse := quantileOf(s, 1-lo) - quantileOf(s, 1-hi)
	return math.Min(better, worse) / width
}

// normQuantile is the p-quantile of the standard normal distribution, for p
// strictly between 0 and 1: Acklam's rational approximation, whose relative
// error is below 1.2e-9. It gives the constants of the estimates above their
// meaning: -normQuantile(0.10) is how far the best tenth of a normal scatter
// lies below its mean, in standard deviations.
func normQuantile(p float64) float64 {
	const low = 0.02425
	a := [...]float64{-3.969683028665376e+01, 2.209460984245205e+02, -2.759285104469687e+02, 1.383577518672690e+02, -3.066479806614716e+01, 2.506628277459239e+00}
	b := [...]float64{-5.447609879822406e+01, 1.615858368580409e+02, -1.556989798598866e+02, 6.680131188771972e+01, -1.328068155288572e+01}
	c := [...]float64{-7.784894002430293e-03, -3.223964580411365e-01, -2.400758277161838e+00, -2.549732539343734e+00, 4.374664141464968e+00, 2.938163982698783e+00}
	d := [...]float64{7.784695709041462e-03, 3.224671290700398e-01, 2.445134137142996e+00, 3.754408661907416e+00}
	tail := func(q float64) float64 {
		return (((((c[0]*q+c[1])*q+c[2])*q+c[3])*q+c[4])*q + c[5]) / ((((d[0]*q+d[1])*q+d[2])*q+d[3])*q + 1)
	}
	switch {
	case p < low:
		return tail(math.Sqrt(-2 * math.Log(p)))
	case p > 1-low:
		return -tail(math.Sqrt(-2 * math.Log(1-p)))
	}
	q := p - 0.5
	r := q * q
	return (((((a[0]*r+a[1])*r+a[2])*r+a[3])*r+a[4])*r + a[5]) * q / (((((b[0]*r+b[1])*r+b[2])*r+b[3])*r+b[4])*r + 1)
}

// dayScatter is a robust standard deviation of the day-to-day noise of xs,
// a series in time order: the mean absolute difference of consecutive
// values, without the largest fifth of them, over the trimSigmas standard
// deviations that mean has for independent normal noise. It is 0 for fewer
// than minScatterDays values.
//
// Differences of neighbours see neither a slow trend, whose share of one
// difference is small, nor a step, which is one difference among many and
// is trimmed. So the series may hold the very drift it is the yardstick
// for. The trimmed mean is used, and not the median, because it varies less
// from one window to the next: a threshold built on an estimate that comes
// out too small now and then is what reports noise as drift.
func dayScatter(xs []float64) float64 {
	if len(xs) < minScatterDays {
		return 0
	}
	diffs := make([]float64, len(xs)-1)
	for i := range diffs {
		diffs[i] = math.Abs(xs[i+1] - xs[i])
	}
	sort.Float64s(diffs)
	kept := diffs[:len(diffs)-len(diffs)/trimShare]
	sum := 0.0
	for _, d := range kept {
		sum += d
	}
	return sum / float64(len(kept)) / trimSigmas
}

// bestStep fits a single step to xs: the split that leaves the least total
// absolute deviation from the medians of its two sides, each at least
// stepSpan values long. at is the index of the first value after the split,
// rise how far the later median lies above the earlier one (negative when
// the series fell) and cost the deviation that is left. A series too short
// for two sides has no step: ok is false.
//
// The sides are whole, not a few values around the split, so that the
// medians are steady against day-to-day scatter. The fit decides where the
// step is: every split near a real step gives about the same two medians,
// but only the right one leaves no value on the wrong side.
func bestStep(xs []float64) (at int, rise, cost float64, ok bool) {
	for k := stepSpan; k+stepSpan <= len(xs); k++ {
		before, after := median(xs[:k]), median(xs[k:])
		c := absDev(xs[:k], before) + absDev(xs[k:], after)
		if !ok || c < cost {
			at, rise, cost, ok = k, after-before, c, true
		}
	}
	return at, rise, cost, ok
}

// lineCost is the total absolute deviation of xs, read at the times ts, from
// the straight line through them that the Theil-Sen estimator fits: the
// median of the slopes between every two points, and the median intercept
// that slope leaves. Like the medians of bestStep it gives way to no single
// value.
func lineCost(ts, xs []float64) float64 {
	var slopes []float64
	for i := range xs {
		for j := i + 1; j < len(xs); j++ {
			if ts[j] != ts[i] {
				slopes = append(slopes, (xs[j]-xs[i])/(ts[j]-ts[i]))
			}
		}
	}
	slope := median(slopes)
	rest := make([]float64, len(xs))
	for i := range xs {
		rest[i] = xs[i] - slope*ts[i]
	}
	return absDev(rest, median(rest))
}

// absDev is the total absolute deviation of xs from m.
func absDev(xs []float64, m float64) float64 {
	sum := 0.0
	for _, x := range xs {
		sum += math.Abs(x - m)
	}
	return sum
}

// mannKendallZ is the Mann-Kendall trend statistic of xs in time order, as a
// standard normal deviate: positive for a rising series, negative for a
// falling one, and 0 when there is no trend to speak of (fewer than three
// values, or all equal). Ties are corrected for in the variance.
func mannKendallZ(xs []float64) float64 {
	n := len(xs)
	if n < 3 {
		return 0
	}
	s := 0
	for i := 0; i < n; i++ {
		for j := i + 1; j < n; j++ {
			switch {
			case xs[j] > xs[i]:
				s++
			case xs[j] < xs[i]:
				s--
			}
		}
	}
	sorted := append([]float64(nil), xs...)
	sort.Float64s(sorted)
	variance := float64(n * (n - 1) * (2*n + 5))
	for i := 0; i < n; {
		j := i
		for j < n && sorted[j] == sorted[i] {
			j++
		}
		if t := j - i; t > 1 {
			variance -= float64(t * (t - 1) * (2*t + 5))
		}
		i = j
	}
	variance /= 18
	if variance <= 0 || s == 0 {
		return 0
	}
	// The continuity correction moves S one step towards 0.
	if s > 0 {
		return float64(s-1) / math.Sqrt(variance)
	}
	return float64(s+1) / math.Sqrt(variance)
}
