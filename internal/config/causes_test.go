package config

import (
	"flag"
	"regexp"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

// causeInUsage matches a snake_case name followed by "diagnosis" in a help
// text, the way a flag's help names a cause code.
var causeInUsage = regexp.MustCompile(`\b([a-z0-9]+(?:_[a-z0-9]+)+) diagnosis`)

// TestFlagUsageNamesKnownCauses checks that a help text naming "<code>
// diagnosis" names a cause code the analyzer emits, so an operator who copies
// it into a query or an alerting rule gets a match.
func TestFlagUsageNamesKnownCauses(t *testing.T) {
	known := map[string]bool{
		model.CauseRNICPCIeFailure:          true,
		model.CauseGPUPCIeFailure:           true,
		model.CauseMemoryChannelFailure:     true,
		model.CauseUPIFailure:               true,
		model.CauseCPURootPortFailure:       true,
		model.CauseMemoryChannelFlapping:    true,
		model.CauseACSEnabled:               true,
		model.CauseATSDisabled:              true,
		model.CauseRNICSlowStart:            true,
		model.CauseRNICTxWindow:             true,
		model.CauseOverloadedUPI:            true,
		model.CauseOverloadedMemory:         true,
		model.CauseRNICConnectFailure:       true,
		model.CauseRNICIntermittent:         true,
		model.CauseToRSwitchAnomaly:         true,
		model.CauseRNICPacketDrops:          true,
		model.CauseOverloadedRNICPCIe:       true,
		model.CauseGPUMRRegistrationSlow:    true,
		model.CausePathLatencyAbnormal:      true,
		model.CauseRNICPCIeUndersized:       true,
		model.CauseRNICLossyClassDiscards:   true,
		model.CauseUnknown:                  true,
		model.CauseRNICCrossRailUnreachable: true,
		model.CauseSNCMeshFailure:           true,
	}
	_, fs := newFlagSet(t)
	fs.VisitAll(func(f *flag.Flag) {
		for _, m := range causeInUsage.FindAllStringSubmatch(f.Usage, -1) {
			if !known[m[1]] {
				t.Errorf("--%s help names %q diagnosis, which is no cause code", f.Name, m[1])
			}
		}
	})
}
