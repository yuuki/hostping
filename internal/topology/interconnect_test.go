package topology

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

func linkDevice(t *testing.T, path, target string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
}

func TestInterconnectInventory(t *testing.T) {
	root := mkRootPortTree(t, []int{0, 1})
	mkNUMANodes(t, root, []int{0, 1}, map[int]int{0: 0, 1: 1})
	mustWrite(t, root+"/devices/system/node/node2/cpulist", "\n")
	const rel = "devices/pci0000:30/0000:30:00.0/0000:31:02.0"
	mkPCI(t, root, rel, "0x050210", "0", "0x1234", "0")
	mem := filepath.Join(root, rel, "mem0")
	mustWrite(t, mem+"/ram/size", "0x1000000000\n")
	mustWrite(t, mem+"/pmem/size", "0\n")
	mustWrite(t, mem+"/numa_node", "0\n")
	devices := root + "/bus/cxl/devices/"
	linkDevice(t, devices+"mem0", mem)
	mustWrite(t, devices+"mem1/pmem/size", "unavailable")
	mustWrite(t, devices+"region0/size", "65536")
	mustWrite(t, devices+"memX/ram/size", "1024")

	g, err := DiscoverFrom(root)
	if err != nil {
		t.Fatal(err)
	}
	before, err := json.Marshal(g)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(before), "gpu_peers") || strings.Contains(string(before), "cxl_memory") {
		t.Fatal("empty inventory must be omitted")
	}
	peers := []model.GPUPeer{{Source: "gpu0", Target: "gpu1", Kind: model.PeerNVLink, NVLinks: 4}}
	g.DiscoverInterconnects(root, func(gpus []model.Endpoint) ([]model.GPUPeer, map[string]bool) {
		if len(gpus) != 2 || gpus[0].ID != "gpu0" || gpus[1].ID != "gpu1" {
			t.Fatalf("NVIDIA devices %+v", gpus)
		}
		return peers, map[string]bool{"0000:31:00.1": true, "0000:41:00.1": false}
	})
	if !slices.Equal(g.GPUPeers, peers) || len(g.CXLMemory) != 2 {
		t.Fatalf("peers %+v, CXL %+v", g.GPUPeers, g.CXLMemory)
	}
	m := g.CXLMemory[0]
	if m.Device != "mem0" || m.PCIeBDF != "0000:31:02.0" || m.RootPort != "rp.0000:30:00.0" || m.RAMBytes == nil || *m.RAMBytes != 64<<30 || m.PMEMBytes == nil || *m.PMEMBytes != 0 {
		t.Fatalf("wrong CXL attachment or partition sizes: %+v", m)
	}
	if g.CXLMemory[1] != (model.CXLMemory{Device: "mem1"}) {
		t.Fatalf("invented missing attributes %+v", g.CXLMemory[1])
	}
	if _, ok := g.Endpoint("mem2"); ok {
		t.Fatal("memory-only node became an RDMA target")
	}
	data, err := json.Marshal(g)
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{`"gpu_peers":`, `"cxl_memory":`, `"c2c_enabled":false`} {
		if !strings.Contains(string(data), key) {
			t.Fatalf("missing %s in %s", key, data)
		}
	}
	loaded, err := LoadFile(writeGraph(t, string(data)))
	if err != nil || !reflect.DeepEqual(loaded, g) {
		t.Fatalf("inventory did not round-trip: %v, %s", err, data)
	}
	for _, e := range g.Endpoints {
		if e.Kind == model.EndpointGPU && (e.C2CEnabled == nil || *e.C2CEnabled != (e.ID == "gpu0")) {
			t.Fatalf("bad C2C mode on %s", e.ID)
		}
	}
	// If the next query fails, no stale modes or peers may survive.
	g.DiscoverInterconnects(root, func([]model.Endpoint) ([]model.GPUPeer, map[string]bool) {
		return nil, nil
	})
	g.CXLMemory = nil
	if after, err := json.Marshal(g); err != nil || string(after) != string(before) {
		t.Fatalf("inventory changed probe graph: %v %s", err, after)
	}
}

func TestCXLPartitionSizes(t *testing.T) {
	root := t.TempDir()
	dev := root + "/bus/cxl/devices/mem0"
	mustWrite(t, dev+"/ram/size", "0x1\n")
	mustWrite(t, dev+"/pmem/size", "0\n")
	if got := discoverCXL(root); len(got) != 1 || got[0] != (model.CXLMemory{Device: "mem0"}) {
		t.Fatalf("uninitialized partitions: %+v", got)
	}
	mustWrite(t, dev+"/ram/size", "0\n")
	mustWrite(t, dev+"/pmem/size", "68719476736\n")
	want := []model.CXLMemory{{Device: "mem0", RAMBytes: new(uint64(0)), PMEMBytes: new(uint64(64 << 30))}}
	if got := discoverCXL(root); !reflect.DeepEqual(got, want) {
		t.Fatalf("persistent-only device: %+v", got)
	}
}

func TestXGMIPeers(t *testing.T) {
	root := mkRootPortTree(t, []int{0, 0, 0})
	nodes := root + "/class/kfd/kfd/topology/nodes/"
	mustWrite(t, root+"/class/kfd/kfd/topology/generation_id", "0\n")
	// Hostping GPUs 0 and 2 map to KFD nodes 7 and 3. GPU 1 is NVIDIA.
	for _, gpu := range []struct{ bdf, node, minor string }{
		{"0000:31:00.1", "7", "129"}, {"0000:51:00.1", "3", "128"},
	} {
		pci := root + "/bus/pci/devices/" + gpu.bdf
		mustWrite(t, pci+"/vendor", "0x1002\n")
		linkDevice(t, root+"/class/drm/renderD"+gpu.minor+"/device", pci)
		mustWrite(t, nodes+gpu.node+"/gpu_id", "123\n")
		mustWrite(t, nodes+gpu.node+"/properties", "drm_render_minor "+gpu.minor+"\n")
	}
	g, err := DiscoverFrom(root)
	if err != nil {
		t.Fatal(err)
	}
	check := func(want ...model.GPUPeer) {
		t.Helper()
		g.DiscoverInterconnects(root, func(gpus []model.Endpoint) ([]model.GPUPeer, map[string]bool) {
			if len(gpus) != 1 || gpus[0].ID != "gpu1" {
				t.Fatalf("NVIDIA GPUs: %+v", gpus)
			}
			return nil, nil
		})
		if !slices.Equal(g.GPUPeers, want) {
			t.Fatalf("got %+v, want %+v", g.GPUPeers, want)
		}
	}
	mustWrite(t, nodes+"7/io_links/0/properties", "node_from 7\nnode_to 3\ntype 11\nflags 1\n")
	mustWrite(t, nodes+"3/p2p_links/0/properties", "node_from 3\nnode_to 7\ntype 11\nflags 1\n")
	check()
	for _, bad := range []string{"type 2\nflags 1", "type 11\nflags 0", "type 11", "type 11\nflags -1"} {
		mustWrite(t, nodes+"3/io_links/1/properties", fmt.Sprintf("node_from 3\nnode_to 7\n%s\n", bad))
		check()
	}
	mustWrite(t, nodes+"3/io_links/1/properties", "node_from 3\nnode_to 7\ntype 11\nflags 3\n")
	check(model.GPUPeer{Source: "gpu0", Target: "gpu2", Kind: model.PeerXGMI})
	// Only partition 0 keeps the PCI parent. A separate DRM minor for
	// the other partition would escape duplicate-BDF detection.
	partition := root + "/bus/pci/devices/0000:31:00.1/current_compute_partition"
	mustWrite(t, nodes+"8/gpu_id", "124\n")
	mustWrite(t, nodes+"8/properties", "drm_render_minor 130\n")
	platform := root + "/devices/platform/amdgpu_xcp_0"
	mustWrite(t, platform+"/uevent", "")
	linkDevice(t, root+"/class/drm/renderD130/device", platform)
	for _, mode := range []string{"DPX", "TPX", "QPX", "CPX", "UNKNOWN", ""} {
		mustWrite(t, partition, mode+"\n")
		check()
	}
	mustWrite(t, partition, "SPX\n")
	check(model.GPUPeer{Source: "gpu0", Target: "gpu2", Kind: model.PeerXGMI})
	// Also reject an actual duplicate mapping.
	mustWrite(t, nodes+"8/properties", "drm_render_minor 129\n")
	check()
}

func TestKFDSnapshot(t *testing.T) {
	path := filepath.Join(t.TempDir(), "generation_id")
	peers := []model.GPUPeer{{Source: "gpu0", Target: "gpu1", Kind: model.PeerXGMI}}
	if got := kfdSnapshot(path, func() []model.GPUPeer { return peers }); len(got) != 0 {
		t.Fatalf("accepted snapshot without a generation: %+v", got)
	}
	for _, after := range []string{"8", "unavailable"} {
		mustWrite(t, path, "7")
		got := kfdSnapshot(path, func() []model.GPUPeer {
			mustWrite(t, path, after)
			return peers
		})
		if len(got) != 0 {
			t.Fatalf("generation 7 to %q: got %+v", after, got)
		}
	}
}
