package topology

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/pci"
	"github.com/yuuki/hostping/internal/sysfs"
)

func isCXLMemdev(name string) bool {
	id, ok := strings.CutPrefix(name, "mem")
	_, err := strconv.ParseUint(id, 10, 32)
	return ok && err == nil
}

// A CXL memdev's numa_node describes the proximity of its host PCI
// device, not the node serving its memory. Follow the PCI parent for
// attachment and leave the association with system RAM unknown.
func discoverCXL(sysroot string) []model.CXLMemory {
	dir := filepath.Join(sysroot, "bus/cxl/devices")
	entries, _ := os.ReadDir(dir)
	var out []model.CXLMemory
	for _, e := range entries {
		if !isCXLMemdev(e.Name()) {
			continue
		}
		dev, err := filepath.EvalSymlinks(filepath.Join(dir, e.Name()))
		if err != nil || filepath.Base(dev) != e.Name() {
			continue
		}
		m := model.CXLMemory{
			Device:    e.Name(),
			RAMBytes:  cxlSize(filepath.Join(dev, "ram/size")),
			PMEMBytes: cxlSize(filepath.Join(dev, "pmem/size")),
		}
		// Linux 6.18 can expose the uninitialized first partition
		// while media is unavailable. Its inclusive range [0, 0]
		// reads as one byte. Neither partition size is known yet.
		if m.RAMBytes != nil && *m.RAMBytes == 1 {
			m.RAMBytes, m.PMEMBytes = nil, nil
		}
		if bdf := filepath.Base(filepath.Dir(dev)); pci.IsBDF(bdf) {
			m.PCIeBDF = bdf
			if chain, err := walkPCI(sysroot, bdf); err == nil {
				m.RootPort = chain.RootPort
			}
		}
		out = append(out, m)
	}
	return out
}

func cxlSize(path string) *uint64 {
	raw := strings.TrimSpace(sysfs.ReadString(path))
	base := 10
	if hex, ok := strings.CutPrefix(raw, "0x"); ok {
		raw, base = hex, 16
	}
	size, err := strconv.ParseUint(raw, base, 64)
	if err != nil {
		return nil
	}
	return &size
}
