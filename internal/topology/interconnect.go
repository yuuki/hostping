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

// Removing a GPU renumbers KFD nodes and their io_links. Only join the
// two reads if the kernel reports the same generation around both.
func xgmiPeers(sysroot string, gpus []model.Endpoint) []model.GPUPeer {
	dir := filepath.Join(sysroot, "class/kfd/kfd/topology")
	return kfdSnapshot(filepath.Join(dir, "generation_id"), func() []model.GPUPeer {
		return scanXGMI(sysroot, filepath.Join(dir, "nodes"), gpus)
	})
}

func kfdSnapshot(generation string, scan func() []model.GPUPeer) []model.GPUPeer {
	before, ok := sysfs.ReadUint64OK(generation)
	if !ok {
		return nil
	}
	peers := scan()
	if after, ok := sysfs.ReadUint64OK(generation); !ok || after != before {
		return nil
	}
	return peers
}

// KFD node numbers and GPU indices are independent. Resolve each GPU's
// render node back to its PCI function.
func scanXGMI(sysroot, dir string, gpus []model.Endpoint) []model.GPUPeer {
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
		if id := node[gpu.PCIeBDF]; id != "" && wholeGPU(sysroot, gpu.PCIeBDF) {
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

// Only XCP partition 0 uses the GPU's PCI device. Other partitions
// have platform devices, so a unique BDF alone cannot establish that
// the KFD node represents the entire GPU. Drivers without partition
// support omit this file. An unreadable or unknown mode is inconclusive.
func wholeGPU(sysroot, bdf string) bool {
	mode, err := os.ReadFile(filepath.Join(sysroot, "bus/pci/devices", bdf, "current_compute_partition"))
	if err != nil {
		return os.IsNotExist(err)
	}
	return strings.TrimSpace(string(mode)) == "SPX"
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
