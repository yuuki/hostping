package model

// GPUPeer is an undirected connection reported by the GPU driver. It can
// span a switch. Neither the route nor a successful DMA is implied.
type GPUPeer struct {
	Source  string `json:"source"` // GPU endpoint IDs
	Target  string `json:"target"`
	Kind    string `json:"kind"`
	NVLinks int    `json:"nvlinks,omitempty"` // bonded count in nvidia-smi topo -m
}

const (
	PeerNVLink = "nvlink"
	PeerXGMI   = "xgmi"
)

// CXLMemory describes a Linux CXL memory device. Its partitions need not
// be online as system RAM. A nil size is unknown. Zero is a reported size.
type CXLMemory struct {
	Device    string  `json:"device"` // memN on the CXL bus, independent of endpoint memN
	PCIeBDF   string  `json:"pcie_bdf,omitempty"`
	RootPort  string  `json:"root_port,omitempty"`
	RAMBytes  *uint64 `json:"ram_bytes,omitempty"`
	PMEMBytes *uint64 `json:"pmem_bytes,omitempty"`
}
