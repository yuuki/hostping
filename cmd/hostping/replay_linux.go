//go:build linux && cgo

package main

/*
#cgo LDFLAGS: -ldl
#include <dlfcn.h>
#include <stdlib.h>

// Resolve only the NVML calls needed by this child. Linking go-nvml would
// require --unresolved-symbols=ignore-in-object-files, unsupported by the
// zig cc driver used for the glibc 2.28 release build.
typedef struct nvmlDevice_st *device;
typedef struct {
	void *lib;
	int (*shutdown)(void);
	int (*lookup)(const char *, device *);
	int (*uuid)(device, char *, unsigned int);
	int (*replays)(device, unsigned int *);
	const char *(*errorString)(int);
} replayAPI;

static const char *replayError(replayAPI *api, int rc) {
	const char *msg = api->errorString ? api->errorString(rc) : NULL;
	return msg && *msg ? msg : "NVML call failed";
}

static const char *replayOpen(replayAPI *api) {
	void *lib = api->lib = dlopen("libnvidia-ml.so.1", RTLD_NOW | RTLD_LOCAL);
	if (!lib) return "ERROR_LIBRARY_NOT_FOUND";

	int (*init)(void) = dlsym(lib, "nvmlInit_v2");
	if (!init) init = dlsym(lib, "nvmlInit");
	api->shutdown = dlsym(lib, "nvmlShutdown");
	api->lookup = dlsym(lib, "nvmlDeviceGetHandleByPciBusId_v2");
	if (!api->lookup) api->lookup = dlsym(lib, "nvmlDeviceGetHandleByPciBusId");
	api->uuid = dlsym(lib, "nvmlDeviceGetUUID");
	api->replays = dlsym(lib, "nvmlDeviceGetPcieReplayCounter");
	api->errorString = dlsym(lib, "nvmlErrorString");
	if (!init || !api->shutdown || !api->lookup || !api->uuid || !api->replays)
		return "ERROR_FUNCTION_NOT_FOUND";

	int rc = init();
	return rc ? replayError(api, rc) : NULL;
}

static const char *replayRead(replayAPI *api, const char *bdf, char *uuid, unsigned int size, unsigned int *count) {
	device dev;
	int rc = api->lookup(bdf, &dev);
	if (!rc) rc = api->uuid(dev, uuid, size);
	if (!rc) rc = api->replays(dev, count);
	return rc ? replayError(api, rc) : NULL;
}

static void replayShutdown(replayAPI *api) {
	api->shutdown();
}
*/
import "C"

import (
	"encoding/json"
	"os"
	"unsafe"

	"github.com/yuuki/hostping/internal/monitor"
)

// NVML calls can block inside the driver. The monitor runs this in a
// short-lived child and applies one timeout across the entire GPU set.
func replayHelper(bdfs []string) error {
	rows := make(map[string]monitor.ReplayReading, len(bdfs))
	var api C.replayAPI
	problem := C.replayOpen(&api)
	if api.lib != nil {
		defer C.dlclose(api.lib)
	}
	if problem != nil {
		for _, bdf := range bdfs {
			rows[bdf] = monitor.ReplayReading{Problem: C.GoString(problem)}
		}
	} else {
		defer C.replayShutdown(&api)
		for _, bdf := range bdfs {
			rows[bdf] = readReplay(&api, bdf)
		}
	}
	return json.NewEncoder(os.Stdout).Encode(rows)
}

func readReplay(api *C.replayAPI, bdf string) monitor.ReplayReading {
	addr := C.CString(bdf)
	defer C.free(unsafe.Pointer(addr))
	var uuid [96]C.char // NVML_DEVICE_UUID_V2_BUFFER_SIZE
	var count C.uint
	if problem := C.replayRead(api, addr, &uuid[0], C.uint(len(uuid)), &count); problem != nil {
		return monitor.ReplayReading{Problem: C.GoString(problem)}
	}
	n := int(count)
	return monitor.ReplayReading{UUID: C.GoString(&uuid[0]), Count: &n}
}
