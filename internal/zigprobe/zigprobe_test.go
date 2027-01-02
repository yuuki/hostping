package zigprobe_test

import (
	"testing"

	"github.com/yuuki/hostping/internal/zigprobe"
)

func TestVersion(t *testing.T) {
	if zigprobe.Version() == "" {
		t.Fatal("empty version")
	}
}
