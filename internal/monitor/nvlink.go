package monitor

import (
	"context"
	"strconv"
	"strings"

	"github.com/yuuki/hostping/internal/model"
)

// NVIDIAInterconnects reads the logical NVLink connections and C2C modes
// (keyed by PCI address) of the live topology. The matrix cannot distinguish
// a direct connection from one through NVSwitch.
func NVIDIAInterconnects(gpus []model.Endpoint) ([]model.GPUPeer, map[string]bool) {
	return nvidiaInterconnects(context.Background(), runBounded, gpus)
}

func nvidiaInterconnects(ctx context.Context, run runner, gpus []model.Endpoint) ([]model.GPUPeer, map[string]bool) {
	index, modes := nvidiaIndex(ctx, run, true)
	if len(gpus) < 2 {
		return nil, modes
	}
	if index == nil {
		// Older drivers reject the entire query for an unknown field.
		index, _ = nvidiaIndex(ctx, run, false)
	}
	if len(index) < 2 {
		return nil, modes
	}
	labels := map[string]string{}
	for i, bdf := range index {
		labels[bdf] = "GPU" + i
	}
	matrix, err := run(ctx, "nvidia-smi", "topo", "-m")
	if err != nil {
		return nil, modes
	}
	return parseNVLinks(string(matrix), labels, gpus), modes
}

// Both dmon and topo name GPUs by driver index, not PCI discovery order.
// Only the topology command requests C2C mode. Keep an unsupported mode
// distinct from a known Disabled, and reject an ambiguous mapping.
func nvidiaIndex(ctx context.Context, run runner, withC2C bool) (map[string]string, map[string]bool) {
	query := "--query-gpu=index,pci.bus_id"
	if withC2C {
		query += ",c2c.mode"
	}
	raw, err := run(ctx, "nvidia-smi", query, "--format=csv,noheader")
	if err != nil {
		return nil, nil
	}
	index := map[string]string{}
	seen := map[string]bool{}
	modes := map[string]bool{}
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
		bdf := normalizeBDF(addr)
		if bdf == "" {
			continue
		}
		if seen[bdf] || index[i] != "" {
			// The query worked, so retrying without c2c.mode cannot
			// resolve the ambiguity.
			return map[string]string{}, nil
		}
		seen[bdf], index[i] = true, bdf
		if withC2C {
			switch strings.TrimSpace(mode) {
			case "Enabled":
				modes[bdf] = true
			case "Disabled":
				modes[bdf] = false
			}
		}
	}
	return index, modes
}

// The header can include NICs, CPUs and affinity fields. Locate GPU
// columns by label, check each row's diagonal, and require the same NV#
// in both directions. A missing or shifted cell must not invent a peer.
func parseNVLinks(matrix string, labels map[string]string, gpus []model.Endpoint) []model.GPUPeer {
	cols := map[string]int{}
	rows := map[string][]string{}
	for line := range strings.SplitSeq(matrix, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 || !strings.HasPrefix(f[0], "GPU") {
			continue
		}
		if len(cols) == 0 {
			for i, name := range f {
				index, ok := strings.CutPrefix(name, "GPU")
				if !ok || index == "" {
					continue
				}
				if _, err := strconv.ParseUint(index, 10, 32); err != nil {
					continue
				}
				if cols[name] != 0 {
					return nil
				}
				cols[name] = i + 1 // first field of a row is its label
			}
			continue
		}
		name := f[0]
		if col := cols[name]; col != 0 {
			if rows[name] != nil || col >= len(f) || f[col] != "X" {
				return nil
			}
			rows[name] = f
		}
	}
	cell := func(from, to string) string {
		if col := cols[to]; col > 0 && col < len(rows[from]) {
			return rows[from][col]
		}
		return ""
	}
	var out []model.GPUPeer
	for i, a := range gpus {
		for _, b := range gpus[i+1:] {
			x, y := labels[a.PCIeBDF], labels[b.PCIeBDF]
			value := cell(x, y)
			count, ok := strings.CutPrefix(value, "NV")
			if !ok || value != cell(y, x) {
				continue
			}
			n, err := strconv.ParseUint(count, 10, 16)
			if err == nil && n > 0 {
				out = append(out, model.GPUPeer{Source: a.ID, Target: b.ID, Kind: model.PeerNVLink, NVLinks: int(n)})
			}
		}
	}
	return out
}
