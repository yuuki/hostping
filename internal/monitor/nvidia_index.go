package monitor

import (
	"strconv"
	"strings"
)

const indexQuery = "--query-gpu=index,pci.bus_id"

// parseNvidiaIndex returns unambiguous driver index → PCI address pairs
// and the optional C2C modes by PCI address. Discovery requires explicit
// domains. dmon keeps accepting short addresses on domain zero.
func parseNvidiaIndex(raw []byte, requireDomain bool) (map[string]string, map[string]bool) {
	type row struct{ index, bdf, mode string }
	rows := make(map[row]bool)
	byIndex, byBDF := map[string]int{}, map[string]int{}
	for line := range strings.SplitSeq(string(raw), "\n") {
		i, rest, ok := strings.Cut(line, ",")
		if !ok {
			continue
		}
		i = strings.TrimSpace(i)
		if _, err := strconv.ParseUint(i, 10, 32); err != nil {
			continue
		}
		addr, mode, _ := strings.Cut(rest, ",")
		if requireDomain && strings.Count(addr, ":") != 2 {
			continue
		}
		bdf := normalizeBDF(addr)
		r := row{i, bdf, strings.TrimSpace(mode)}
		if bdf == "" || rows[r] {
			continue
		}
		rows[r] = true
		byIndex[i]++
		byBDF[bdf]++
	}

	// Repeated identical rows are harmless. A conflict disqualifies
	// only the indices and addresses involved, regardless of row order.
	index := map[string]string{}
	modes := map[string]bool{}
	for r := range rows {
		if byIndex[r.index] != 1 || byBDF[r.bdf] != 1 {
			continue
		}
		index[r.index] = r.bdf
		switch r.mode {
		case "Enabled":
			modes[r.bdf] = true
		case "Disabled":
			modes[r.bdf] = false
		}
	}
	return index, modes
}
