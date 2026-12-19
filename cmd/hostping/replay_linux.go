//go:build linux && cgo

package main

import (
	"encoding/json"
	"os"

	"github.com/NVIDIA/go-nvml/pkg/nvml"

	"github.com/yuuki/hostping/internal/monitor"
)

// NVML calls can block inside the driver. The monitor runs this in a
// short-lived child and applies one timeout across the entire GPU set.
func replayHelper(bdfs []string) error {
	rows := make(map[string]monitor.ReplayReading, len(bdfs))
	if rc := nvml.Init(); rc != nvml.SUCCESS {
		for _, bdf := range bdfs {
			rows[bdf] = monitor.ReplayReading{Problem: rc.String()}
		}
	} else {
		defer func() { _ = nvml.Shutdown() }()
		for _, bdf := range bdfs {
			rows[bdf] = readReplay(bdf)
		}
	}
	return json.NewEncoder(os.Stdout).Encode(rows)
}

func readReplay(bdf string) monitor.ReplayReading {
	dev, rc := nvml.DeviceGetHandleByPciBusId(bdf)
	if rc != nvml.SUCCESS {
		return monitor.ReplayReading{Problem: rc.String()}
	}
	uuid, rc := dev.GetUUID()
	if rc != nvml.SUCCESS {
		return monitor.ReplayReading{Problem: rc.String()}
	}
	n, rc := dev.GetPcieReplayCounter()
	if rc != nvml.SUCCESS {
		return monitor.ReplayReading{Problem: rc.String()}
	}
	return monitor.ReplayReading{UUID: uuid, Count: &n}
}
