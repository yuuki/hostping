package topology

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/sysfs"
)

// DiscoverInterconnects supplements the live topology command's output.
// Only the CLI needs this inventory. In particular the daemon need not
// fork nvidia-smi for it, and replaying a file must not query this host.
func (g *Graph) DiscoverInterconnects(sysroot string, readNVIDIA func([]model.Endpoint) ([]model.GPUPeer, map[string]bool)) {
	g.CXLMemory = discoverCXL(sysroot)
	var amd, nvidia []model.Endpoint
	for i, e := range g.Endpoints {
		g.Endpoints[i].C2CEnabled = nil
		if e.Kind != model.EndpointGPU {
			continue
		}
		switch strings.TrimSpace(sysfs.ReadString(filepath.Join(sysroot, "bus/pci/devices", e.PCIeBDF, "vendor"))) {
		case "0x10de":
			nvidia = append(nvidia, e)
		case "0x1002":
			amd = append(amd, e)
		}
	}
	g.GPUPeers = nil
	if len(nvidia) > 0 {
		peers, modes := readNVIDIA(nvidia)
		g.GPUPeers = peers
		for i, e := range g.Endpoints {
			if mode, ok := modes[e.PCIeBDF]; ok && e.Kind == model.EndpointGPU {
				g.Endpoints[i].C2CEnabled = &mode
			}
		}
	}
	if len(amd) >= 2 {
		g.GPUPeers = append(g.GPUPeers, xgmiPeers(sysroot, amd)...)
	}
}

// KFD node numbers and GPU indices are independent. Resolve each GPU's
// render node back to its PCI function. Do not merge multiple partitions
// of a GPU into one peer with the union of their links.
func xgmiPeers(sysroot string, gpus []model.Endpoint) []model.GPUPeer {
	dir := filepath.Join(sysroot, "class/kfd/kfd/topology/nodes")
	entries, _ := os.ReadDir(dir)
	node := map[string]string{} // BDF → KFD node
	for _, e := range entries {
		path := filepath.Join(dir, e.Name())
		if sysfs.ReadInt(filepath.Join(path, "gpu_id"), 0) <= 0 {
			continue
		}
		minor := kfdProperties(filepath.Join(path, "properties"))["drm_render_minor"]
		if minor == "" {
			continue
		}
		bdf := pciBDF(filepath.Join(sysroot, "class/drm", "renderD"+minor, "device"))
		if _, exists := node[bdf]; exists {
			node[bdf] = ""
		} else {
			node[bdf] = e.Name()
		}
	}

	links := map[string]map[string]bool{}
	for _, gpu := range gpus {
		if id := node[gpu.PCIeBDF]; id != "" {
			links[id] = xgmiTargets(dir, id)
		}
	}
	var out []model.GPUPeer
	for i, a := range gpus {
		for _, b := range gpus[i+1:] {
			x, y := node[a.PCIeBDF], node[b.PCIeBDF]
			if links[x][y] && links[y][x] {
				out = append(out, model.GPUPeer{Source: a.ID, Target: b.ID, Kind: model.PeerXGMI})
			}
		}
	}
	return out
}

func xgmiTargets(dir, id string) map[string]bool {
	// Linux uapi/linux/kfd_sysfs.h: HSA_IOLINK_TYPE_XGMI and
	// HSA_IOLINK_FLAGS_ENABLED. Only use io_links, not indirect p2p_links.
	const xgmi = "11"
	dir = filepath.Join(dir, id, "io_links")
	entries, _ := os.ReadDir(dir)
	out := map[string]bool{}
	for _, e := range entries {
		p := kfdProperties(filepath.Join(dir, e.Name(), "properties"))
		flags, _ := strconv.ParseUint(p["flags"], 10, 32)
		if p["node_from"] == id && p["node_to"] != "" && p["type"] == xgmi && flags&1 != 0 {
			out[p["node_to"]] = true
		}
	}
	return out
}

func kfdProperties(path string) map[string]string {
	out := map[string]string{}
	for line := range strings.SplitSeq(sysfs.ReadString(path), "\n") {
		fields := strings.Fields(line)
		if len(fields) != 2 {
			continue
		}
		if _, err := strconv.ParseUint(fields[1], 10, 32); err == nil {
			out[fields[0]] = fields[1]
		}
	}
	return out
}
