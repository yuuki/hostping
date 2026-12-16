package analyzer

import (
	"github.com/yuuki/hostping/internal/model"
	"github.com/yuuki/hostping/internal/topology"
)

func suppressOverlaps(causes []model.RootCause, g topology.Graph) []model.RootCause {
	o := newCauseOverlaps(g, causes)
	var out []model.RootCause
	for _, c := range causes {
		if !o.suppresses(c) {
			out = append(out, c)
		}
	}
	return out
}

// causeOverlaps is what suppressOverlaps reads from every cause of the run
// before it filters any: the sockets of the failed CPU root ports, whether
// ACS or ATS misconfiguration was found, and the RNICs with an RNIC-wide
// cause.
type causeOverlaps struct {
	g         topology.Graph
	rpSockets map[int]bool
	hasACS    bool
	rnicWide  map[string]bool
}

func newCauseOverlaps(g topology.Graph, causes []model.RootCause) causeOverlaps {
	o := causeOverlaps{g: g, rpSockets: map[int]bool{}, rnicWide: map[string]bool{}}
	for _, c := range causes {
		o.add(c)
	}
	return o
}

func (o *causeOverlaps) add(c model.RootCause) {
	switch c.Code {
	case model.CauseCPURootPortFailure:
		for _, id := range c.Links {
			if l, ok := o.g.Link(id); ok {
				o.rpSockets[l.Socket] = true
			}
		}
	case model.CauseACSEnabled, model.CauseATSDisabled:
		o.hasACS = true
	case model.CauseRNICPCIeFailure, model.CauseRNICSlowStart, model.CauseRNICTxWindow, model.CauseOverloadedRNICPCIe:
		for _, id := range c.RNICs {
			o.rnicWide[id] = true
		}
	}
}

// suppresses reports whether another cause of the run already explains c: a
// memory channel failure on the socket of a failed CPU root port, or a GPU
// PCIe failure alongside ACS/ATS misconfiguration or under an RNIC-wide
// cause.
func (o causeOverlaps) suppresses(c model.RootCause) bool {
	switch c.Code {
	case model.CauseMemoryChannelFailure:
		return o.onRootPortSocket(c)
	case model.CauseGPUPCIeFailure:
		return o.hasACS || gpuUnderWideRNIC(o.g, c, o.rnicWide)
	}
	return false
}

// onRootPortSocket reports whether a link of c is on the socket of a failed
// CPU root port.
func (o causeOverlaps) onRootPortSocket(c model.RootCause) bool {
	for _, id := range c.Links {
		if l, ok := o.g.Link(id); ok && o.rpSockets[l.Socket] {
			return true
		}
	}
	return false
}

func gpuUnderWideRNIC(g topology.Graph, c model.RootCause, wide map[string]bool) bool {
	if len(wide) == 0 {
		return false
	}
	for _, id := range c.Endpoints {
		e, ok := g.Endpoint(id)
		if !ok {
			continue
		}
		if wide[affinitiveRNIC(g, e)] {
			return true
		}
	}
	for _, id := range c.RNICs {
		if wide[id] {
			return true
		}
	}
	return false
}
