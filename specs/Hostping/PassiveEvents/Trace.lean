import Hostping.Replay
import Hostping.PassiveEvents.Model

/-! # The executions of `internal/agent/passive_trace_test.go` -/

namespace Hostping.PassiveEvents

open Lean

deriving instance FromJson, ToJson for Sample, Poll, Owed, Track, Held, Kind, Report

/-- What the test chose, and whether an engine run started. -/
structure Did where
  sample : Sample
  rate : Bool
  poll : Poll
  /-- A mutual alarm asks for a run. -/
  alarm : Bool
  started : Bool
  deriving FromJson

/-- What the daemon wrote and keeps. -/
structure Saw where
  written : List Report
  track : Track
  held : Held
  sinceEvent : Nat
  sinceRate : Nat
  deriving FromJson, ToJson, BEq

/-- The events of a report have no order. -/
def State.shows (s : State) : Saw :=
  { s with written := s.written.map fun r => { r with events := r.events.mergeSort } }

def recording (c : Config) : Recording (system c) where
  Line := Did × Saw
  action | (d, _) => some ⟨d.sample, d.rate, d.poll, d.started⟩
  agrees before | (d, saw), after => do
    same "a run started" (d.alarm && d.poll != .fails && !before.rebaseline) d.started
    same "the daemon" after.shows saw

/-- The parameters that the first line names. The mechanisms are those of the contract. -/
structure Params where
  every : Nat
  holdLimit : Nat
  deriving FromJson

def Params.config (p : Params) : Config := { every := p.every, holdLimit := p.holdLimit }

theorem Params.contract (p : Params) : p.config.Contract := by simp [config, Config.Contract]

end Hostping.PassiveEvents
