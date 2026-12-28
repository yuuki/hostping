package zigprobe

import (
	"errors"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

func TestCollectiveCountABI(t *testing.T) {
	for _, n := range []int{0, 1, model.MaxCollectiveStreams + 1} {
		limit, rc, first, roundFault, msg := collectiveCountABI(n)
		if limit != model.MaxCollectiveStreams || rc == 0 {
			t.Errorf("n=%d limit=%d rc=%d", n, limit, rc)
		}
		// With n == 0 there is no entry to write to.
		wantFirst, wantFault, wantMsg := rc, true, "CollectiveRound: invalid stream count"
		if n == 0 {
			wantFirst, wantFault, wantMsg = 0, false, ""
		}
		if first != wantFirst || roundFault != wantFault || msg != wantMsg {
			t.Errorf("n=%d rc=%d: entry zero is rc=%d round_fault=%v err=%q", n, rc, first, roundFault, msg)
		}
	}
}

// The flag alone decides whether a failure names a path; the text does not.
func TestCollectiveErrorNamesThePathUnlessTheRoundFailed(t *testing.T) {
	target := model.LoopbackTarget{RNIC: model.RNIC{ID: "rnic0"}, Endpoint: model.Endpoint{ID: "mem0"}}
	cases := []struct {
		rc         int
		roundFault bool
		msg        string
		want       error
		text       string
	}{
		{rcVerbs, true, "CollectiveRound: StartSkew", model.ErrProbe, "probe failed: CollectiveRound: StartSkew"},
		{rcVerbs, true, "CollectiveRound: InsufficientOverlap", model.ErrProbe, "probe failed: CollectiveRound: InsufficientOverlap"},
		{rcTimeout, true, "CollectiveRound: RoundTimeout", model.ErrProbe, "probe failed: CollectiveRound: RoundTimeout"},
		{rcVerbs, true, "Renamed", model.ErrProbe, "probe failed: Renamed"},
		{rcNoDevice, false, "NoDevice", model.ErrNoDevice, "collective rnic0->mem0: no rdma device: NoDevice"},
		{rcPort, false, "Gid", model.ErrNoGID, "collective rnic0->mem0: no active rocev2 gid: Gid"},
		{rcVerbs, false, "CollectiveRound: x", model.ErrProbe, "collective rnic0->mem0: probe failed: CollectiveRound: x"},
	}
	for _, c := range cases {
		err := collectiveError(target, c.rc, c.roundFault, c.msg)
		if !errors.Is(err, c.want) || err.Error() != c.text {
			t.Errorf("collectiveError(%d, %v, %q) = %v, want %s", c.rc, c.roundFault, c.msg, err, c.text)
		}
	}
}
