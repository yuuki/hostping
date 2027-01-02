import Hostping.Replay
import Hostping.IdleRun.Model

/-! # The executions of `internal/agent/idle_run_trace_test.go` -/

namespace Hostping.IdleRun

open Lean

deriving instance FromJson, ToJson for Reading, Poll, Trigger, Held, Report, File

inductive Kind where
  | tick | stop | crash | start | stayDown
  deriving FromJson, BEq

/-- What the test chose. Only a tick has a poll and a reading. -/
structure Did where
  action : Kind
  poll : Option Poll
  alarm : Bool
  reading : Option Reading
  reboot : Bool
  deriving FromJson

/-- What the daemon wrote and keeps, and the file on disk. -/
structure Saw where
  up : Bool
  streak : Nat
  held : Held
  file : File
  written : List Report
  deriving FromJson, ToJson, BEq

def State.shows (s : State) : Saw := { s with }

def recording (c : Config) : Recording (system c) where
  Line := Did × Saw
  action | (d, _) => some <| match d.action with
    | .tick => .tick (d.poll.getD .pollFails) d.alarm (d.reading.getD .untested) true
    | .stop => .stop true
    | .crash => .crash
    | .start => .start d.reboot
    | .stayDown => .stayDown
  agrees | _, (d, saw), after => do
    require ((d.action == .tick) == (d.poll.isSome && d.reading.isSome)) "a tick, and only that, has a poll and a reading"
    same "the daemon" after.shows saw

/-- The parameters that the first line names. The mechanisms are those of the contract. -/
structure Params where
  flap : Nat
  interval : Nat
  deriving FromJson

/-- The test also kills the daemon. -/
def Params.config (p : Params) : Config := { flap := p.flap, interval := p.interval, crashes := true }

theorem Params.contract (p : Params) : p.config.Contract := by simp [config, Config.Contract]

end Hostping.IdleRun
