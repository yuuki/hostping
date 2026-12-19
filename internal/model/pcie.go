package model

import (
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"
)

// PCIeLinkState is what the passive AER counters of a PCIe link amount to
// (the hardware monitor's passive reading, internal/monitor/pcie.go). The
// zero value is no finding.
type PCIeLinkState string

const (
	// PCIeLinkSuspect: the link's last PCIeRecentWindows judged windows
	// together counted more link errors than its bit-error budget allows
	// them, by more than chance explains, and a burst or two account for
	// that. It is a hint: it can start a targeted probe
	// (--pcie-probe-interval) and names no cause.
	PCIeLinkSuspect PCIeLinkState = "suspect"
	// PCIeLinkSustained: the link keeps counting more link errors than its
	// budget allows. Its last PCIeRecentWindows judged windows together
	// counted more than the budget allows them, by more than chance
	// explains; PCIeSustainWindows of them in a row were over the budget,
	// or the link was over it that many separate times; and the same holds
	// with the two worst bursts left out. It is a verdict,
	// pcie_link_errors. Like a suspect it stands until the errors of the
	// windows looked back over are within what the budget allows them.
	PCIeLinkSustained PCIeLinkState = "sustained"
	// PCIeLinkUncorrectable: an end of the link recorded an uncorrectable
	// link error (Data Link Protocol Error, Surprise Down) in one of the
	// last PCIeSustainWindows windows. It is a verdict, pcie_link_errors.
	PCIeLinkUncorrectable PCIeLinkState = "uncorrectable"
)

// Proven reports whether the state is a verdict on its own, as opposed to
// the hint PCIeLinkSuspect.
func (s PCIeLinkState) Proven() bool {
	return s == PCIeLinkSustained || s == PCIeLinkUncorrectable
}

// PCIeSustainWindows is how many judged windows in a row over its bit-error
// budget, or how many separate times over it, a link's errors take to be
// sustained: one burst, however large, touches two windows in a row at
// most. It is also how many windows an uncorrectable link error stands for.
const PCIeSustainWindows = 3

// PCIeRecentWindows is how many judged windows a link's errors are looked
// back over: a link that errs in bursts is over its budget in some of them
// only, and the errors of one window say little about a rate near the
// budget. A suspect or sustained finding stands while those windows together
// hold more errors than the budget allows them.
const PCIeRecentWindows = 30

// PCIeLinkFinding is the passive evidence the hardware monitor holds against
// one PCIe link: what the AER counters of its two ends counted in the last
// measured window and in the judged windows before it, against what the
// link's bit-error budget allows. No probe is behind it.
type PCIeLinkFinding struct {
	// Link is the topology link ID (pcie.<rnic>, pcie.<gpu>, rp.<bdf>,
	// sw.<bdf>).
	Link  string        `json:"link"`
	State PCIeLinkState `json:"state"`
	// LastEvent identifies the window that most recently counted an
	// uncorrectable error. Repeated samples of a finding share this stamp.
	LastEvent time.Time `json:"-"`
	// ErrorsPerMinute is the last window's rate at the end selected for
	// this finding. Nil means no end was measured for the full window.
	ErrorsPerMinute *float64 `json:"errors_per_minute,omitempty"`
	// BudgetPerMinute is the link errors per minute one direction of the
	// link may show at --pcie-ber, for the fastest speed and width it was
	// trained to in the window. It is absent when the rate has no budget:
	// the negotiated link could not be read, or it runs faster than
	// 32 GT/s.
	BudgetPerMinute float64 `json:"budget_per_minute,omitempty"`
	// RecentWindows is how many judged windows the finding looks back over,
	// the last one included: at most PCIeRecentWindows, fewer while the
	// link has not been judged for that long. RecentErrorsPerMinute is the
	// errors per minute across all of them and RecentBudgetPerMinute what
	// the budget allows them per minute: the budget of each window, rounded
	// up, weighted by its length. A suspect or sustained finding stands
	// exactly while the first is above the second.
	//
	// OverBudgetWindows is how many of the windows were over the budget,
	// OverBudgetRuns how many separate times that was (windows in a row
	// count as one) and OverBudgetLongestRun the most windows in a row.
	//
	// A rate with no budget is not judged: no window is looked back over,
	// the counts are 0 and the two rates are absent. The first rate is also
	// absent when the windows counted no error.
	RecentWindows         int     `json:"recent_windows"`
	OverBudgetWindows     int     `json:"over_budget_windows"`
	OverBudgetRuns        int     `json:"over_budget_runs"`
	OverBudgetLongestRun  int     `json:"over_budget_longest_run"`
	RecentErrorsPerMinute float64 `json:"recent_errors_per_minute,omitempty"`
	RecentBudgetPerMinute float64 `json:"recent_budget_per_minute,omitempty"`
	// WindowSeconds is the length of the last measured window.
	WindowSeconds float64 `json:"window_seconds"`
	// Ends lists the functions measured over the window, port first.
	// An incompletely measured function contributes only confirmed
	// uncorrectable deltas.
	Ends []PCIeLinkEnd `json:"ends"`
}

// Evidence renders the finding's numbers for a cause or a log line: the rate
// of the last window against the budget, the rate across the windows looked
// back over against what the budget allows them, and what each end counted
// in the last window. A finding outlives the window that made it, so the
// evidence always says what it stands on: a suspect or sustained finding
// stands while the windows' rate is over what the budget allows them, and
// the two print the way they compare.
func (f PCIeLinkFinding) Evidence() string {
	var b strings.Builder
	if f.ErrorsPerMinute == nil {
		b.WriteString("correctable link-error rate unknown in the last window")
	} else if f.BudgetPerMinute > 0 {
		rate, budget := formatAgainst(*f.ErrorsPerMinute, math.Ceil(f.BudgetPerMinute))
		fmt.Fprintf(&b, "%s link errors/min against a budget of %s/min in the last window", rate, budget)
		switch {
		case f.RecentBudgetPerMinute <= 0 || f.RecentErrorsPerMinute <= f.RecentBudgetPerMinute:
			// The windows are within what the budget allows them: nothing
			// of the rate stands.
		case f.RecentWindows == 1:
			b.WriteString(", the one window judged so far")
		default:
			rate, allowed := formatAgainst(f.RecentErrorsPerMinute, f.RecentBudgetPerMinute)
			fmt.Fprintf(&b, "; %s/min across the last %d windows against the %s/min the budget allows them, over it in %d of them (%s, at most %d in a row)",
				rate, f.RecentWindows, allowed, f.OverBudgetWindows, times(f.OverBudgetRuns), f.OverBudgetLongestRun)
		}
	} else {
		fmt.Fprintf(&b, "%.0f link errors/min with no budget to judge them against", *f.ErrorsPerMinute)
	}
	if f.State == PCIeLinkUncorrectable && !f.countedUncorrectable() {
		fmt.Fprintf(&b, "; an uncorrectable link error was counted within the last %d windows", PCIeSustainWindows)
	}
	for _, e := range f.Ends {
		rows := formatRows(e.Correctable)
		if u := formatRows(e.Uncorrectable); u != "" {
			rows = strings.TrimSpace(rows + " uncorrectable " + u)
		}
		if rows == "" {
			continue
		}
		end := e.BDF
		if e.Port {
			end += " (port)"
		}
		fmt.Fprintf(&b, "; %s: %s", end, rows)
	}
	fmt.Fprintf(&b, "; last window %.0fs", f.WindowSeconds)
	return b.String()
}

// times spells a count of separate times.
func times(n int) string {
	if n == 1 {
		return "1 time"
	}
	return fmt.Sprintf("%d separate times", n)
}

// formatAgainst prints a rate and the limit it was judged against so that
// the two read the way they compared: a rate over the limit never prints as
// the limit or less, and one within it never as more. It takes the fewest
// decimals, the same for both, that keep that.
func formatAgainst(rate, limit float64) (string, string) {
	for decimals := 0; decimals <= 6; decimals++ {
		r := strconv.FormatFloat(rate, 'f', decimals, 64)
		l := strconv.FormatFloat(limit, 'f', decimals, 64)
		rv, errR := strconv.ParseFloat(r, 64)
		lv, errL := strconv.ParseFloat(l, 64)
		if errR == nil && errL == nil && (rv > lv) == (rate > limit) {
			return r, l
		}
	}
	// The shortest forms that read back as the same numbers.
	return strconv.FormatFloat(rate, 'f', -1, 64), strconv.FormatFloat(limit, 'f', -1, 64)
}

// countedUncorrectable reports whether an end counted an uncorrectable link
// error in the last window.
func (f PCIeLinkFinding) countedUncorrectable() bool {
	for _, e := range f.Ends {
		if len(e.Uncorrectable) > 0 {
			return true
		}
	}
	return false
}

// formatRows lists the rows of m as name=count, by name.
func formatRows(m map[string]uint64) string {
	names := make([]string, 0, len(m))
	for name := range m {
		names = append(names, name)
	}
	slices.Sort(names)
	for i, name := range names {
		names[i] = fmt.Sprintf("%s=%d", name, m[name])
	}
	return strings.Join(names, " ")
}

// PCIeLinkEnd is the link errors one PCI function counted over a window, by
// kernel row name (pci.AERRxErr, ...). Rows that did not move are left out.
type PCIeLinkEnd struct {
	BDF string `json:"bdf"`
	// Port marks the port above the link (a root port or a switch
	// downstream port); the other end is the device, or the upstream port
	// of a switch.
	Port          bool              `json:"port,omitempty"`
	Correctable   map[string]uint64 `json:"correctable,omitempty"`
	Uncorrectable map[string]uint64 `json:"uncorrectable,omitempty"`
}

// PCIeLinkErrors is what one passive sample added to a link's error counts:
// the row deltas of every end that was differenced on that sample, summed.
// It feeds hostping.pcie.link.errors. One error can add to more than one
// row, so the sum is what the kernel counted, not a number of errors; the
// findings count each end by its largest row.
type PCIeLinkErrors struct {
	Link string
	// PendingOnly means all deltas came from earlier, undelivered polls.
	// Count them once, but the latest sample has no valid reading.
	PendingOnly bool
	// Correctable and Uncorrectable are the link errors counted since the
	// previous sample.
	Correctable   uint64
	Uncorrectable uint64
	// BudgetPerMinute is PCIeLinkFinding.BudgetPerMinute for the link as it
	// read on this sample; 0 when the rate has no budget.
	BudgetPerMinute float64
}

// PCIePassive is the hardware monitor's passive reading of the host's PCIe
// links (--pcie-interval): no probe is sent for any of it.
type PCIePassive struct {
	// Sampled is set on the poll that took a new sample. Errors is that
	// sample's; the other fields are the state after it and repeat on the
	// polls in between.
	Sampled bool
	// Errors lists, in link order, the links with an end whose counters were
	// differenced since the last delivery. PendingOnly marks links without
	// a valid delta on the latest sample.
	Errors []PCIeLinkErrors
	// Findings are the links with a standing finding, in link order.
	Findings []PCIeLinkFinding
	// Configs is the negotiated and capable link of every RNIC and GPU, by
	// RNIC or endpoint ID, whose negotiated speed and width read the same on
	// the last two samples. A link read once, or caught while it retrains,
	// is absent.
	Configs map[string]PCIeConfig
}
