package analyzer

import (
	"fmt"
	"strings"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/pci"
)

// assumedLineRateBPS stands in for an unknown RNIC line rate, matching the
// 200G default baseline.Defaults uses.
const assumedLineRateBPS = 200_000_000_000

// defaultPCIeWidth is what an unreadable current_link_width is judged at: a
// full-width slot, so an unknown width never invents a down-train.
const defaultPCIeWidth = 16

// healthyPCIeSpeed reports whether a negotiated PCIe link can still carry the
// RNIC line rate. Both halves of the link matter: a Gen4 x4 link is slower than
// a Gen2 x16 one, so speed and width become one effective bandwidth and are
// compared against the line rate. MaxSpeed/MaxWidth deliberately do not decide
// the verdict: sysfs reports the device's capability, not the slot's, so a Gen5
// x16 card in a Gen4 or physically x8 slot negotiates below its maximum without
// being faulty. Whether the link trained below its maximum is judged
// separately, by rnicPCIeTraining and diagnosePCIeDownTrain.
func healthyPCIeSpeed(c model.PCIeConfig, lineRate uint64) bool {
	gts := pci.GTs(c.Speed)
	if gts == 0 {
		return true // "Unknown" or unparsable: no evidence either way
	}
	width := c.Width
	if width <= 0 {
		width = defaultPCIeWidth
	}
	need := lineRate
	if need == 0 {
		need = assumedLineRateBPS
	}
	return pci.EffectiveBPS(gts, width) >= need
}

// pcieTraining is how a negotiated link compares with the maxima config space
// reports for it.
type pcieTraining int

const (
	// pcieTrainingUnknown: no half is below a known maximum, and at least one
	// half has no readable negotiated value or maximum.
	pcieTrainingUnknown pcieTraining = iota
	// pcieAtMax: both halves are readable and at their known maxima.
	pcieAtMax
	// pcieDownTrained: speed or width is below a known maximum.
	pcieDownTrained
)

// rnicPCIeTraining compares each half of an RNIC's negotiated link with the
// lower of the device and upstream port maxima, using whichever of the two is
// readable. It runs only where every affinitive path of the RNIC is already
// abnormal (or, busy, uncertain), so a link below the device's own maximum is
// taken as down-trained even when the port maximum is unread; the config-space
// rule in diagnosePCIeDownTrain, which has no symptom to lean on, needs both.
// "At max" is safe with one maximum only: a link never trains above either end.
func rnicPCIeTraining(c model.PCIeConfig) pcieTraining {
	speed, speedMax := pci.GTs(c.Speed), knownMin(pci.GTs(c.MaxSpeed), pci.GTs(c.PortMaxSpeed))
	width, widthMax := c.Width, knownMin(c.MaxWidth, c.PortMaxWidth)
	if (speed > 0 && speedMax > 0 && speed < speedMax) || (width > 0 && widthMax > 0 && width < widthMax) {
		return pcieDownTrained
	}
	if speed > 0 && speedMax > 0 && width > 0 && widthMax > 0 {
		return pcieAtMax
	}
	return pcieTrainingUnknown
}

// knownMin is the smaller of a and b, ignoring an unread (zero) value.
func knownMin[T int | float64](a, b T) T {
	switch {
	case a <= 0:
		return max(b, 0)
	case b <= 0:
		return a
	default:
		return min(a, b)
	}
}

// rnicPCIeDegraded is the PCIe evidence behind a high rnic_pcie_failure from
// the bandwidth rules: the link trained below its known maximum and what it
// negotiated no longer carries the line rate. A link at its maximum that is
// narrower than the line rate is a slot that is too small by design, reported
// once as the advisory rnic_pcie_undersized; a link whose maxima are unread
// shows no down-train, so the bandwidth cap alone stays medium.
func rnicPCIeDegraded(c model.PCIeConfig, lineRate uint64) bool {
	return c.Speed != "" && !healthyPCIeSpeed(c, lineRate) && rnicPCIeTraining(c) == pcieDownTrained
}

// noPCIeEvidence says why config space does not back a PCIe verdict: the
// negotiated link was unread, it still carries the line rate, it is at its
// maximum, or its maxima are unread.
func noPCIeEvidence(c model.PCIeConfig, lineRate uint64) string {
	if pci.GTs(c.Speed) == 0 {
		return "negotiated PCIe link unknown"
	}
	if !healthyPCIeSpeed(c, lineRate) {
		switch rnicPCIeTraining(c) {
		case pcieAtMax:
			return fmt.Sprintf("PCIe %s is at its maximum, below the line rate by design, not down-trained", pcieEvidence(c))
		case pcieTrainingUnknown:
			return fmt.Sprintf("PCIe %s cannot carry the line rate, but its maximum is unread, so no down-train is shown", pcieEvidence(c))
		}
	}
	return fmt.Sprintf("PCIe config space shows no degradation (%s)", pcieEvidence(c))
}

// pcieEvidence renders the negotiated link plus the device and upstream port
// maxima when known.
func pcieEvidence(c model.PCIeConfig) string {
	s := fmt.Sprintf("%s x%d", c.Speed, c.Width)
	var max []string
	if m := linkMax(c.MaxSpeed, c.MaxWidth); m != "" {
		max = append(max, "max "+m)
	}
	if m := linkMax(c.PortMaxSpeed, c.PortMaxWidth); m != "" {
		max = append(max, "port max "+m)
	}
	if len(max) > 0 {
		s += " (" + strings.Join(max, ", ") + ")"
	}
	return s
}

func linkMax(speed string, width int) string {
	switch {
	case speed != "" && width > 0:
		return fmt.Sprintf("%s x%d", speed, width)
	case width > 0:
		return fmt.Sprintf("x%d", width)
	default:
		return speed
	}
}
