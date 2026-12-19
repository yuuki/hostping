package main

import (
	"flag"
	"testing"
)

func TestDiagnoseNeverIgnoresTrailingFlags(t *testing.T) {
	for _, args := range [][]string{
		{"--collective-stress", "false", "--sim"},
		{"--sim", "--collective-stress", "true", "--idle-gate-command=/bin/false"},
		{"--collective-stress", "--", "--sim"},
		{"--collective-stress", "--fault", "busy:rnic0"},
		{"--fault", "contention:pcie.rnic0"},
	} {
		if _, err := parseCommand("diagnose", args, flag.ContinueOnError); err == nil {
			t.Errorf("accepted %v", args)
		}
	}
	cfg, err := parseCommand("diagnose", []string{"--collective-stress=false", "--sim"}, flag.ContinueOnError)
	if err != nil || !cfg.Sim || cfg.CollectiveStress {
		t.Fatalf("explicit opt-out: sim=%t stress=%t err=%v", cfg.Sim, cfg.CollectiveStress, err)
	}
}

func TestCollectiveAlwaysOneShot(t *testing.T) {
	cfg, err := parseCommand("diagnose", []string{"--sim", "--once=false", "--collective-stress"}, flag.ContinueOnError)
	if err != nil || !cfg.Once || !cfg.CollectiveStress {
		t.Fatalf("once=%t stress=%t err=%v", cfg.Once, cfg.CollectiveStress, err)
	}
}
