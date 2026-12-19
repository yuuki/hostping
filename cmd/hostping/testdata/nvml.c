#include <limits.h>
#include <string.h>

int nvmlInit_v2(void) { return 0; }
int nvmlShutdown(void) { return 0; }
const char *nvmlErrorString(int rc) { return rc == 4 ? "No permission" : "Unknown"; }

int nvmlDeviceGetHandleByPciBusId_v2(const char *bdf, void **dev) {
    if (strcmp(bdf, "0000:01:00.0") != 0) return 4;
    *dev = (void *)1;
    return 0;
}

int nvmlDeviceGetUUID(void *dev, char *uuid, unsigned int size) {
    if (!dev || size < sizeof("GPU-test")) return 2;
    strcpy(uuid, "GPU-test");
    return 0;
}

#ifndef OMIT_REPLAYS
int nvmlDeviceGetPcieReplayCounter(void *dev, unsigned int *count) {
    if (!dev) return 2;
    *count = UINT_MAX;
    return 0;
}
#endif
