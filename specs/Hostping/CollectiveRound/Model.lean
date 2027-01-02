import Hostping.Lts

/-!
# One round of the collective stress

Every stream samples under the load of all others, or the round is invalid, and it always
ends. The contract is in `docs/design.md` ("Collective stress").

The model follows the threads of `zig/src/collective.zig` through the steps that the other
threads can see: a step is what one thread does between two such points.
-/

namespace Hostping.CollectiveRound

/-- Where a stream's thread is in `Group.drive`. -/
inductive Pc where
  | notStarted
  /-- No write before all streams are warm. -/
  | warming
  /-- Waits until all are. -/
  | atReady
  /-- The first write, not sampled. -/
  | priming
  /-- Waits until all have done it. -/
  | atPrimed
  /-- Notes the progress of the others at the start of a block, one after the other. -/
  | snapshot
  /-- Looks for a failure before the next sampled write. -/
  | sampling
  /-- The sampled write. -/
  | writing
  /-- Compares the progress at the end of a block, one after the other. -/
  | checking
  /-- The last block is over: counts itself as done. -/
  | finishing
  /-- All samples are taken: is another stream still sampling? -/
  | tail
  /-- It is, so this one goes on writing. -/
  | tailWriting
  /-- About to raise the flag. -/
  | failing
  | exited
  deriving DecidableEq, Repr, Hashable

structure Stream where
  pc : Pc := .notStarted
  block : Nat := 0
  /-- The writes in this block. -/
  writes : Nat := 0
  /-- The stream whose progress is the next to be read. -/
  peer : Nat := 0
  warm : Bool := false
  primed : Bool := false
  /-- It took all its samples. -/
  sampled : Bool := false
  /-- In every block so far, every other stream completed a write since this one noted its
  progress, -/
  covered : Bool := true
  /-- and since the first write of the block. -/
  loaded : Bool := true
  deriving DecidableEq, Repr, Hashable

structure State where
  streams : List Stream
  /-- For each stream, those that completed a write since it noted their progress, in
  ascending order. -/
  moved : List (List Nat)
  /-- The same since its own first write of this block began. -/
  fresh : List (List Nat)
  spawned : Nat := 0
  spawnFailed : Bool := false
  ready : Nat := 0
  primed : Nat := 0
  done : Nat := 0
  failed : Bool := false
  deriving DecidableEq, Repr, Hashable

/-- The parameters. The defaults of the mechanisms are the contract; without any one of
them a property is violated (`Witnesses.lean`). -/
structure Config where
  streams : Nat
  blocks : Nat
  /-- The sampled writes of a block. -/
  writes : Nat
  /-- No write before every stream is warm. -/
  readyBarrier : Bool := true
  /-- No sample before every stream has written once. -/
  primedBarrier : Bool := true
  /-- A block in which another stream stood still fails the round. -/
  overlapCheck : Bool := true
  /-- A stream that is done keeps writing for the others. -/
  tailLoad : Bool := true
  /-- A stream that waits for the others sees that one failed, -/
  waitsSeeFailure : Bool := true
  /-- and so does one that only keeps writing. -/
  tailSeesFailure : Bool := true
  deriving DecidableEq, Repr

/-- Every mechanism is in place, and a round has a block and a block a write, as
`collective.zig` sees to. The number of streams is open. -/
def Config.Contract (c : Config) : Prop :=
  c.readyBarrier ∧ c.primedBarrier ∧ c.overlapCheck ∧ c.tailLoad ∧ c.waitsSeeFailure ∧ c.tailSeesFailure ∧
  0 < c.blocks ∧ 0 < c.writes

instance (c : Config) : Decidable c.Contract := by unfold Config.Contract; infer_instance

/-- Adds a stream to an ascending list. -/
def add (id : Nat) : List Nat → List Nat
  | [] => [id]
  | x :: xs => if id < x then id :: x :: xs else if id = x then x :: xs else x :: add id xs

/-- The stream completed a write; every other one can see that. -/
def wrote (s : State) (id : Nat) : State :=
  { s with moved := s.moved.map (add id), fresh := s.fresh.map (add id) }

def set (s : State) (id : Nat) (w : Stream) : State := { s with streams := s.streams.set id w }

/-- May a stream pass a barrier with this count? It waits otherwise. -/
def passes (c : Config) (s : State) (barrier : Bool) (count : Nat) : Bool :=
  !barrier || count == c.streams || (c.waitsSeeFailure && s.failed)

def canStep (c : Config) (s : State) (w : Stream) : Bool :=
  match w.pc with
  | .notStarted | .exited => false
  | .atReady => passes c s c.readyBarrier s.ready
  | .atPrimed => passes c s c.primedBarrier s.primed
  | _ => true

/-- One step of the stream `id`, whose state is `w`. `ok` says whether it succeeds: the write
of the step, or the clock that the stream reads before its first block and after its last. -/
def advance (c : Config) (s : State) (id : Nat) (w : Stream) (ok : Bool) : State :=
  match w.pc with
  | .warming => { set s id { w with warm := true, pc := .atReady } with ready := s.ready + 1 }
  | .atReady => set s id { w with pc := if s.failed then .exited else .priming }
  | .priming =>
    if !ok then set s id { w with pc := .failing }
    else { wrote (set s id { w with primed := true, pc := .atPrimed }) id with primed := s.primed + 1 }
  | .atPrimed => set s id { w with pc := if s.failed then .exited else .snapshot, peer := 0 }
  | .snapshot =>
    if !ok then set s id { w with pc := .failing }
    else
      { set s id (if w.peer + 1 < c.streams then { w with peer := w.peer + 1 }
          else { w with writes := 0, pc := .sampling }) with
        moved := s.moved.set id ((s.moved.getD id []).filter (· != w.peer)) }
  | .sampling =>
    if s.failed then set s id { w with pc := .exited }
    else
      { set s id { w with pc := .writing } with
        fresh := if w.writes = 0 then s.fresh.set id [] else s.fresh }
  | .writing =>
    if !ok then set s id { w with pc := .failing }
    else
      let pc := if w.writes + 1 < c.writes then .sampling else .checking
      wrote (set s id { w with writes := w.writes + 1, pc, peer := 0 }) id
  | .checking =>
    let covered := w.peer == id || (s.moved.getD id []).contains w.peer
    let after := { w with
      covered := w.covered && covered
      loaded := w.loaded && (w.peer == id || (s.fresh.getD id []).contains w.peer) }
    if c.overlapCheck && !covered then set s id { after with pc := .failing }
    else if w.peer + 1 < c.streams then set s id { after with peer := w.peer + 1 }
    else if w.block + 1 ≠ c.blocks then set s id { after with block := w.block + 1, pc := .snapshot, peer := 0 }
    else set s id { after with pc := .finishing }
  | .finishing =>
    if !ok then set s id { w with pc := .failing }
    else
      { set s id { w with sampled := true, pc := if c.tailLoad then .tail else .exited } with
        done := s.done + 1 }
  | .tail =>
    let leaves := s.done == c.streams || (c.tailSeesFailure && s.failed)
    set s id { w with pc := if leaves then .exited else .tailWriting }
  | .tailWriting =>
    if !ok then set s id { w with pc := .failing } else wrote (set s id { w with pc := .tail }) id
  | .failing => { set s id { w with pc := .exited } with failed := true }
  | .notStarted | .exited => s

inductive Action where
  /-- The caller starts the next thread. If it cannot, it waits for the ones it has
  started. -/
  | spawn (ok : Bool)
  | stream (id : Nat) (ok : Bool)
  deriving DecidableEq, Repr

def init (c : Config) : State :=
  { streams := List.replicate c.streams {}
    moved := List.replicate c.streams []
    fresh := List.replicate c.streams [] }

def next (c : Config) (s : State) : Action → Option State
  | .spawn ok =>
    if s.spawned < c.streams && !s.spawnFailed then
      some (if ok then { set s s.spawned { pc := .warming } with spawned := s.spawned + 1 }
        else { s with spawnFailed := true, failed := true })
    else none
  | .stream id ok =>
    match s.streams[id]? with
    | some w => if canStep c s w then some (advance c s id w ok) else none
    | none => none

abbrev system (c : Config) : Lts := ⟨State, Action, init c, next c⟩

end Hostping.CollectiveRound
