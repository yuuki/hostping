package drift

import (
	"fmt"
	"strings"

	"github.com/yuuki/hostping/internal/model"
)

func formatRecovery(p PathIdent, s signal, c comparison, v Verdict) string {
	how := "recovered"
	if c.Change >= v.Threshold/2 {
		// The path has not moved back: the threshold has moved up.
		how = fmt.Sprintf("is no longer counted as drifted, with the threshold now at %.1f%% (--drift-th was raised, or the path has shown that it scatters)", c.Threshold*100)
	}
	return fmt.Sprintf("%s->%s %s %s: %s against its reference %s (%+.1f%%), drifted since %s",
		p.RNIC, p.Endpoint, s.name, how, formatValue(s, c.current), formatValue(s, c.reference), signed(s, c.Change)*100, dateOf(v.Since))
}

// signed is change as a change of the reading itself: negative for a
// bandwidth that fell, positive for a latency that rose.
func signed(s signal, change float64) float64 {
	if s.higherIsWorse {
		return change
	}
	return -change
}

// formatValue spells a reading of s with its unit.
func formatValue(s signal, v float64) string {
	if s.name == model.DriftBandwidth {
		return fmt.Sprintf("%.2f Gb/s", v/1e9)
	}
	return fmt.Sprintf("%.0f ns", v)
}

// FormatFinding is the one-line form of f for the log.
func FormatFinding(f model.DriftFinding) string {
	s := signals[0]
	for _, c := range signals {
		if c.name == f.Signal {
			s = c
		}
	}
	var b strings.Builder
	fmt.Fprintf(&b, "%s->%s %s %s against its reference %s (%+.1f%%, threshold %.1f%%; reference %s..%s, recent %s..%s, %d of %d recent days worse by the threshold), shape %s",
		f.RNIC, f.Endpoint, f.Signal, formatValue(s, f.Recent), formatValue(s, f.Reference), signed(s, f.Change)*100, f.Threshold*100,
		f.ReferenceFrom, f.ReferenceTo, f.RecentFrom, f.RecentTo, f.WorseDays, f.RecentDays, f.Shape)
	if f.StepOn != "" {
		fmt.Fprintf(&b, " on %s", f.StepOn)
	}
	fmt.Fprintf(&b, ", temperature %s", f.Temperature.Status)
	if f.Temperature.Reason != "" {
		fmt.Fprintf(&b, " (%s)", f.Temperature.Reason)
	}
	for _, d := range f.Temperature.Devices {
		fmt.Fprintf(&b, " %s %.0f->%.0f C", d.Device, d.ReferenceC, d.RecentC)
	}
	return b.String()
}

// formatChanges spells software changes for the log, after a finding.
func formatChanges(cs []model.DriftSoftwareChange) string {
	var b strings.Builder
	for _, c := range cs {
		fmt.Fprintf(&b, "; %s %s %s -> %s", c.On, c.Component, c.From, c.To)
		if c.Devices > 0 {
			fmt.Fprintf(&b, " (%d RNICs)", c.Devices)
		}
	}
	return b.String()
}
