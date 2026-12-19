package zigprobe

import (
	"errors"
	"strings"
	"testing"

	"github.com/yuuki/hostping/internal/model"
)

func TestCollectiveCountABI(t *testing.T) {
	for _, n := range []int{0, 1, model.MaxCollectiveStreams + 1} {
		limit, rc, first, msg := collectiveCountABI(n)
		if limit != model.MaxCollectiveStreams || rc == 0 || (n == 0 && (first != 0 || msg != "")) || (n > 0 && (rc != first || !strings.HasPrefix(msg, "CollectiveRound: "))) {
			t.Errorf("n=%d limit=%d rc=%d first=%d msg=%q", n, limit, rc, first, msg)
		}
	}
}

func TestCollectiveRoundErrorHasNoPath(t *testing.T) {
	target := model.LoopbackTarget{RNIC: model.RNIC{ID: "rnic0"}, Endpoint: model.Endpoint{ID: "mem0"}}
	for _, msg := range []string{"CollectiveRound: StartSkew", "CollectiveRound: InsufficientOverlap", "CollectiveRound: RoundTimeout"} {
		err := collectiveError(target, 1, msg)
		if !errors.Is(err, model.ErrProbe) || strings.Contains(err.Error(), "rnic0") || !strings.Contains(err.Error(), msg) {
			t.Errorf("misattributed %v", err)
		}
	}
}
