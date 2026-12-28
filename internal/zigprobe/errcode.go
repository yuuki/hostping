package zigprobe

/*
#include "hostping.h"
*/
import "C"
import (
	"fmt"

	"github.com/yuuki/hostping/internal/model"
)

// The HOSTPING_ERR_* codes as plain Go constants, so tests can use them: Go
// does not allow cgo in *_test.go. The code alone says what kind of failure it
// is; the text that comes with it is for people to read.
const (
	rcGeneric       = int(C.HOSTPING_ERR)
	rcNoDevice      = int(C.HOSTPING_ERR_NO_DEVICE)
	rcVerbs         = int(C.HOSTPING_ERR_VERBS)
	rcTimeout       = int(C.HOSTPING_ERR_TIMEOUT)
	rcConnect       = int(C.HOSTPING_ERR_CONNECT)
	rcNoGDR         = int(C.HOSTPING_ERR_NO_GDR)
	rcPort          = int(C.HOSTPING_ERR_PORT)
	rcNoLID         = int(C.HOSTPING_ERR_NO_LID)
	rcPortNotActive = int(C.HOSTPING_ERR_PORT_NOT_ACTIVE)
	rcPortUnusable  = int(C.HOSTPING_ERR_PORT_UNUSABLE)
	rcDeviceQuery   = int(C.HOSTPING_ERR_DEVICE_QUERY)
	rcNoRoute       = int(C.HOSTPING_ERR_NO_ROUTE)
)

// connectivityRC reports whether rc means the path itself failed (no route, QP
// handshake, completion error or timeout) rather than local probe setup.
func connectivityRC(rc int) bool {
	return rc == rcConnect || rc == rcTimeout || rc == rcNoRoute
}

// mapProbeErr maps a failure code to its sentinel. A code without a sentinel
// of its own, known or not, is a generic probe error.
func mapProbeErr(rc int, msg string) error {
	if msg == "" {
		msg = "probe failed"
	}
	sentinel := model.ErrProbe
	switch rc {
	case rcNoGDR:
		sentinel = model.ErrNoGDR
	case rcNoDevice:
		sentinel = model.ErrNoDevice
	case rcPort:
		sentinel = model.ErrNoGID
	case rcNoLID:
		sentinel = model.ErrNoLID
	case rcPortNotActive:
		sentinel = model.ErrPortNotActive
	}
	return fmt.Errorf("%w: %s", sentinel, msg)
}
