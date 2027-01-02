import Hostping.Replay
import Hostping.CollectiveRound.Properties

/-! # The executions of `zig/src/round_trace.zig`

Each line tells of one access of a thread to what the threads share, and the value that it
read or left there. -/

namespace Hostping.CollectiveRound

open Lean

/-- What a stream did and saw. -/
inductive Saw where
  /-- It was warm, as the n-th. -/
  | warm (ready : Nat)
  /-- It left the first barrier, where it had read this count and then this flag. -/
  | leaveReady (count : Nat) (failed : Bool)
  /-- It wrote for the first time, as the n-th. -/
  | prime (primed : Nat)
  | leavePrimed (count : Nat) (failed : Bool)
  /-- It noted the progress of a stream, -/
  | note (peer : Nat)
  /-- and compared it: has that one completed a write since? -/
  | compare (peer : Nat) (moved : Bool)
  /-- It looked for a failure before a sampled write. -/
  | look (failed : Bool)
  | write
  /-- It was done, as the n-th. -/
  | finish (done : Nat)
  /-- It read that all are done, -/
  | allDone (done : Nat)
  /-- or that not all are, and no failure, -/
  | notYet (done : Nat)
  /-- or a failure. -/
  | giveUp
  /-- It wrote only for the others. -/
  | keepUp
  /-- Its write or its clock failed. -/
  | error
  /-- It raised the flag. -/
  | raise
  deriving FromJson, ToJson, Repr

inductive Line where
  /-- The caller started a thread, or could not. -/
  | spawn (ok : Bool)
  | stream (id : Nat) (saw : Saw)
  /-- All threads have ended, and the round has a result or none. -/
  | ended (valid : Bool)
  deriving FromJson, ToJson, Repr

/-- What `id` did and saw agrees with the model. -/
def agree (c : Config) (before : State) (id : Nat) (w : Stream) (saw : Saw) (after : State) : Except String Unit :=
  match w.pc, saw with
  | .warming, .warm n => same "ready" after.ready n
  -- The count is the last one that it read, and the flag came after it.
  | .atReady, .leaveReady n f => do
    same "failed" before.failed f
    require (f || n == c.streams) "left the first barrier early"
    require (n ≤ before.ready) "more streams are ready than in the model"
  | .priming, .prime n => same "primed" after.primed n
  | .atPrimed, .leavePrimed n f => do
    same "failed" before.failed f
    require (f || n == c.streams) "left the second barrier early"
    require (n ≤ before.primed) "more streams are primed than in the model"
  | .snapshot, .note peer => same "peer" w.peer peer
  | .checking, .compare peer moved => do
    same "peer" w.peer peer
    same "moved" (peer == id || (before.moved.getD id []).contains peer) moved
  | .sampling, .look f => same "failed" before.failed f
  | .writing, .write | .tailWriting, .keepUp | .failing, .raise => .ok ()
  | .finishing, .finish n => same "done" after.done n
  | .tail, .allDone n => do
    same "done" before.done n
    same "streams" c.streams n
  | .tail, .notYet n => do
    same "done" before.done n
    same "failed" before.failed false
  | .tail, .giveUp => same "failed" before.failed true
  -- The clock is read after the second barrier and after the last block.
  | .snapshot, .error => require (w.block == 0 && w.peer == 0) "an error between two readings"
  | .priming, .error | .writing, .error | .tailWriting, .error | .finishing, .error => .ok ()
  | pc, _ => .error s!"the stream is at {repr pc} in the model"

def recording (c : Config) : Recording (system c) where
  Line := Line
  action
    | .spawn ok => some (.spawn ok)
    | .stream id .error => some (.stream id false)
    | .stream id _ => some (.stream id true)
    | .ended _ => none
  agrees before
    | .spawn _, _ => .ok ()
    | .stream id saw, after => match before.streams[id]? with
      | some w => agree c before id w saw after
      | none => .error "no such stream"
    | .ended result, after => do
      require (decide (joined c after)) "a stream goes on in the model"
      same "valid" (decide (valid c after)) result

/-- The parameters that the first line names. The mechanisms are those of the contract. -/
structure Params where
  streams : Nat
  blocks : Nat
  writes : Nat
  deriving FromJson

def Params.config (p : Params) : Config := { streams := p.streams, blocks := p.blocks, writes := p.writes }

theorem Params.contract (p : Params) (h : 0 < p.blocks ∧ 0 < p.writes) : p.config.Contract := by
  simp [config, Config.Contract, h]

end Hostping.CollectiveRound
