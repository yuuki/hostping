package monitor

import (
	"context"
	"errors"
	"maps"
	"slices"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

const topoMatrix = `        GPU0 GPU1 GPU2 NIC0 CPU Affinity NUMA Affinity GPU NUMA ID
GPU0     X    SYS  NV18 PIX  0-15         0             N/A
GPU2     NV18 PHB  X    PIX  16-31        1             N/A
GPU1     SYS  X    PHB  SYS  0-15         0             N/A
NIC0     PIX  SYS  PIX  X

Legend:
  NV# = Connection traversing a bonded set of # NVLinks
NIC Legend:
  NIC0: mlx5_0
`

func TestNVLinkPeers(t *testing.T) {
	// Two domains share bus:dev.fn. Hostping's gpu0 is nvidia-smi's
	// GPU2; PCI discovery skipped GPU1 entirely.
	const index = "0, 00000001:3C:00.0\n1, 00000000:58:00.0\n2, 00000000:3C:00.0\n"
	gpus := []model.Endpoint{{ID: "gpu0", PCIeBDF: "0000:3c:00.0"}, {ID: "gpu1", PCIeBDF: "0001:3c:00.0"}}
	for _, tc := range []struct {
		name, indices, matrix string
		err                   error
		want                  []model.GPUPeer
	}{
		{"bonded", index, topoMatrix, nil, []model.GPUPeer{{Source: "gpu0", Target: "gpu1", Kind: model.PeerNVLink, NVLinks: 18}}},
		{"asymmetric", index, strings.Replace(topoMatrix, "NV18", "NV2", 1), nil, nil},
		{"no peer", index, strings.ReplaceAll(topoMatrix, "NV18", "SYS"), nil, nil},
		{"bad count", index, strings.ReplaceAll(topoMatrix, "NV18", "NV#"), nil, nil},
		{"zero", index, strings.ReplaceAll(topoMatrix, "NV18", "NV0"), nil, nil},
		{"missing row", index, "GPU0 GPU2\nGPU0 X NV18", nil, nil},
		{"shifted", index, "GPU0 GPU2\nGPU0 X NV18\nGPU2 NV18 PHB X", nil, nil},
		{"duplicate row", index, topoMatrix + "GPU0 X SYS NV18", nil, nil},
		{"duplicate column", index, "GPU0 GPU2 GPU2\nGPU0 X SYS NV18\nGPU2 NV18 SYS X", nil, nil},
		{"duplicate index", index + "2, 0000:59:00.0\n", topoMatrix, nil, nil},
		{"duplicate BDF", index + "3, 0001:3c:00.0\n", topoMatrix, nil, nil},
		{"missing index", "", topoMatrix, nil, nil},
		{"unmatched", smiIndexOut, topoMatrix, nil, nil},
		{"failed query", index, topoMatrix, errors.New("timed out"), nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			run := func(_ context.Context, name string, args ...string) ([]byte, error) {
				switch name + " " + strings.Join(args, " ") {
				case "nvidia-smi --query-gpu=index,pci.bus_id,c2c.mode --format=csv,noheader", "nvidia-smi --query-gpu=index,pci.bus_id --format=csv,noheader":
					return []byte(tc.indices), nil
				case "nvidia-smi topo -m":
					return []byte(tc.matrix), tc.err
				default:
					t.Fatalf("unexpected command %q %v", name, args)
					return nil, nil
				}
			}
			got, _ := nvidiaInterconnects(t.Context(), run, gpus)
			if !slices.Equal(got, tc.want) {
				t.Fatalf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

func FuzzParseNVLinks(f *testing.F) {
	f.Add(topoMatrix)
	f.Add("GPU0 GPU2\nGPU0 X NV4\nGPU2 NV4 X")
	f.Add("GPU0 GPU2\nGPU0 X NV4\nGPU2")
	f.Add("")
	labels := map[string]string{"0000:18:00.0": "GPU0", "0000:19:00.0": "GPU2"}
	gpus := []model.Endpoint{{ID: "a", PCIeBDF: "0000:18:00.0"}, {ID: "b", PCIeBDF: "0000:19:00.0"}, {ID: "unmapped"}}
	f.Fuzz(func(t *testing.T, matrix string) {
		got := parseNVLinks(matrix, labels, gpus)
		if len(got) > 1 || len(got) == 1 && (got[0].Source != "a" || got[0].Target != "b" || got[0].NVLinks <= 0) {
			t.Fatalf("unexpected peers %+v", got)
		}
	})
}

func TestNVIDIAC2CMode(t *testing.T) {
	run := func(_ context.Context, name string, args ...string) ([]byte, error) {
		if name != "nvidia-smi" || !slices.Equal(args, []string{"--query-gpu=index,pci.bus_id,c2c.mode", "--format=csv,noheader"}) {
			t.Fatalf("unexpected command %s %v", name, args)
		}
		return []byte("0, 00000000:3C:00.0, Enabled\n1, 00000001:3C:00.0, Disabled\n2, 0000:41:00.0, [N/A]\n"), nil
	}
	peers, modes := nvidiaInterconnects(t.Context(), run, []model.Endpoint{{ID: "gpu0", PCIeBDF: "0000:3c:00.0"}})
	if len(peers) != 0 || !maps.Equal(modes, map[string]bool{"0000:3c:00.0": true, "0001:3c:00.0": false}) {
		t.Fatalf("got peers %+v, modes %+v", peers, modes)
	}
}

func TestNVLinkWithoutC2CQuery(t *testing.T) {
	run := func(_ context.Context, name string, args ...string) ([]byte, error) {
		switch args[0] {
		case "--query-gpu=index,pci.bus_id,c2c.mode":
			return nil, errors.New("unknown query field")
		case "--query-gpu=index,pci.bus_id":
			return []byte(smiIndexOut), nil
		case "topo":
			return []byte(topoMatrix), nil
		}
		t.Fatalf("unexpected command %s %v", name, args)
		return nil, nil
	}
	gpus := []model.Endpoint{{ID: "gpu0", PCIeBDF: "0000:18:00.0"}, {ID: "gpu1", PCIeBDF: "0000:38:00.0"}}
	peers, modes := nvidiaInterconnects(t.Context(), run, gpus)
	if len(peers) != 1 || peers[0].NVLinks != 18 || len(modes) != 0 {
		t.Fatalf("got peers %+v, modes %+v", peers, modes)
	}
}
