package monitor

import (
	"context"
	"maps"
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
	raw, err := run(ctx, "nvidia-smi", indexQuery+",c2c.mode", "--format=csv,noheader")
	if err != nil && len(gpus) >= 2 {
		// Older drivers reject the entire query for an unknown field.
		raw, err = run(ctx, "nvidia-smi", indexQuery, "--format=csv,noheader")
	}
	if err != nil {
		return nil, nil
	}
	index, modes := parseNvidiaIndex(raw, true)
	if len(gpus) < 2 || len(index) < 2 {
		return nil, modes
	}
	matrix, err := run(ctx, "nvidia-smi", "topo", "-m")
	if err != nil {
		return nil, modes
	}
	labels := map[string]string{}
	for i, bdf := range index {
		labels[bdf] = "GPU" + i
	}
	peers := parseNVLinks(string(matrix), labels, gpus)
	if len(peers) == 0 {
		return nil, modes
	}
	// GPU indices can be reassigned between the two commands, even
	// when the number of GPUs stays the same. C2C is keyed by BDF
	// within one query and does not depend on the matrix.
	raw, err = run(ctx, "nvidia-smi", indexQuery, "--format=csv,noheader")
	if err != nil {
		return nil, modes
	}
	after, _ := parseNvidiaIndex(raw, true)
	if !maps.Equal(index, after) {
		return nil, modes
	}
	return peers, modes
}

// The header can include NICs, CPUs and affinity fields. Locate GPU
// columns by label, check each row's diagonal, and require the same NV#
// in both directions. A missing or shifted cell must not invent a peer.
func parseNVLinks(matrix string, labels map[string]string, gpus []model.Endpoint) []model.GPUPeer {
	cols, rows := nvlinkMatrix(matrix)
	if len(cols) != len(labels) || len(rows) != len(labels) {
		return nil
	}
	for _, label := range labels {
		if cols[label] == 0 {
			return nil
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

// nvlinkMatrix indexes GPU rows by name. Matrix order can differ from
// both the index query and the order of GPU endpoints in the graph.
func nvlinkMatrix(matrix string) (map[string]int, map[string][]string) {
	var cols map[string]int
	rows := map[string][]string{}
	for line := range strings.SplitSeq(matrix, "\n") {
		// nvidia-smi can underline the header even when writing to a pipe.
		if cols == nil {
			line = strings.TrimPrefix(strings.TrimSpace(line), "\x1b[4m")
			line = strings.TrimSuffix(line, "\x1b[0m")
		}
		f := strings.Fields(line)
		if len(f) == 0 || !strings.HasPrefix(f[0], "GPU") {
			continue
		}
		if cols == nil {
			cols = gpuColumns(f)
			if len(cols) == 0 {
				return nil, nil
			}
			continue
		}
		name := f[0]
		col := cols[name]
		if col == 0 || rows[name] != nil || col >= len(f) || f[col] != "X" {
			return nil, nil
		}
		rows[name] = f
	}
	return cols, rows
}

func gpuColumns(header []string) map[string]int {
	cols := map[string]int{}
	for i, name := range header {
		index, ok := strings.CutPrefix(name, "GPU")
		if !ok {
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
	return cols
}
