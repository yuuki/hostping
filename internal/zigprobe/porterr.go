package zigprobe

import (
	"fmt"
	"strings"

	"github.com/yuuki/hostping/internal/model"
)

// The Zig error names that lead a probe's error text ("Name: detail"; see
// errclass.zig for which HOSTPING_ERR_* code each maps to). One code covers
// several Zig errors, so the Go side sub-classifies by the leading name;
// include/hostping.h says so at the codes concerned. Gid is the whole
// text; the others match as prefixes of it.
const (
	zigErrGid      = "Gid"      // HOSTPING_ERR_PORT: no active RoCEv2 GID; carries no detail
	zigErrNoLid    = "NoLid"    // HOSTPING_ERR_PORT: InfiniBand port without a LID
	zigErrPortDown = "PortDown" // HOSTPING_ERR_PORT: InfiniBand port not ACTIVE
	zigErrConnect  = "Connect"  // HOSTPING_ERR_CONNECT: no address handle to the peer
)

// zigErrIs reports whether msg is the Zig error name's text.
func zigErrIs(msg, name string) bool {
	return strings.HasPrefix(msg, name)
}

// portErr maps a HOSTPING_ERR_PORT failure to its sentinel by the Zig
// error name that leads msg: "NoLid: …" and "PortDown: …" are InfiniBand
// ports without a usable LID, "Port: …" a probe that could not use the port
// it found (a RoCE RNIC paired with an InfiniBand one), and "Gid" is the RoCE
// case, no active RoCEv2 GID. Any other name is a generic probe error: it is
// no evidence that a GID table was read, so it must not claim a missing GID.
func portErr(msg string) error {
	switch {
	case msg == zigErrGid:
		return fmt.Errorf("%w: %s", model.ErrNoGID, msg)
	case zigErrIs(msg, zigErrNoLid):
		return fmt.Errorf("%w: %s", model.ErrNoLID, msg)
	case zigErrIs(msg, zigErrPortDown):
		return fmt.Errorf("%w: %s", model.ErrPortNotActive, msg)
	default: // Port, and any name not known here
		return fmt.Errorf("%w: %s", model.ErrProbe, msg)
	}
}
