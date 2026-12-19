//go:build !linux || !cgo

package main

import "errors"

func replayHelper([]string) error { return errors.New("NVML replay collection requires Linux and cgo") }
