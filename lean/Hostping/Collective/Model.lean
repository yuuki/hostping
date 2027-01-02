import Hostping.TransitionSystem

/-!
# The synchronization of one round of the collective stress

Every stream samples under the load of all others, or the round is invalid, and it always ends.
The contract is in `docs/design.md` ("Collective stress"); the code is `zig/src/collective.zig`.

One step is what one thread does between two points that the others can see. Atomic operations are
taken as sequentially consistent, and a stream reads the progress counters of all others at one
moment. There is no time, so the check of the start skew is not in the model.

This file has definitions only. `Properties.lean` says what must hold, `Theorems.lean` that it does.
-/

namespace Hostping.Collective

/-- Where a stream is in `Group.drive`. -/
inductive Pc where
  /-- Its thread has not been started. -/
  | notStarted
  /-- It warms up: no write before all streams are warm. -/
  | warming
  /-- It waits until all are. -/
  | atReady
  /-- The first write, not sampled. -/
  | priming
  /-- It waits until all have done it. -/
  | atPrimed
  /-- It notes the progress of the others at the start of a block. -/
  | snapshot
  /-- It looks for a failure before the next sampled write. -/
  | sampling
  /-- The sampled write. -/
  | writing
  /-- It compares the progress at the end of a block. -/
  | checking
  /-- All samples are taken: is another stream still sampling? -/
  | tail
  /-- One is, so this one goes on writing. -/
  | tailWriting
  /-- It is about to raise the flag. -/
  | failing
  /-- Its thread has ended. -/
  | exited
  deriving DecidableEq, Repr, Hashable

/-- The size of a round, and its mechanisms. Every mechanism is on in the contract. Without any one
of them a property is violated, which `Counterexamples.lean` proves. -/
structure Config where
  /-- The number of streams. -/
  streams : Nat
  /-- The number of blocks. -/
  blocks : Nat
  /-- The sampled writes of each block. -/
  writes : Nat → Nat
  /-- No write before every stream is warm. -/
  readyBarrier : Bool := true
  /-- No sample before every stream has written once. -/
  primedBarrier : Bool := true
  /-- A block in which another stream stood still fails the round. -/
  overlapCheck : Bool := true
  /-- A stream that is done keeps writing for the others. -/
  tailLoad : Bool := true
  /-- A stream that waits for the others sees that one failed. -/
  waitsSeeFailure : Bool := true
  /-- So does one that only keeps writing. -/
  tailSeesFailure : Bool := true

/-- The blocks of a round of `iters` samples, as `drive` cuts them: up to eight of about the same
size. `blocks_cover` proves that they hold every sample and that none is empty. -/
def Config.ofIters (streams iters : Nat) : Config :=
  let blocks := min 8 (max 1 (iters / 16))
  { streams, blocks, writes := fun b => (b + 1) * iters / blocks - b * iters / blocks }

variable (c : Config)

/-- One stream. Another stream is named by its number. -/
structure Stream where
  /-- Where it is. -/
  pc : Pc := .notStarted
  /-- The block. -/
  block : Nat := 0
  /-- The writes in this block. -/
  writes : Nat := 0
  /-- The streams that completed a write since this one's snapshot. -/
  moved : Fin c.streams → Bool := fun _ => false
  /-- History: the same since its own first write of this block began. -/
  fresh : Fin c.streams → Bool := fun _ => false
  /-- History: it is warm. -/
  warm : Bool := false
  /-- History: it has done its first write. -/
  primed : Bool := false
  /-- History: it took all its samples. -/
  sampled : Bool := false
  /-- History: in every block so far, every other stream completed a write since the snapshot. -/
  covered : Bool := true
  /-- History: and since the first write of the block. -/
  loaded : Bool := true

/-- The state of the round (`Group`) and of its threads. -/
structure State where
  /-- The streams. -/
  stream : Fin c.streams → Stream c := fun _ => {}
  /-- How many threads have been started. -/
  spawned : Nat := 0
  /-- A thread could not be started. -/
  spawnFailed : Bool := false
  /-- How many streams reached the first barrier. -/
  ready : Nat := 0
  /-- How many reached the second one. -/
  primed : Nat := 0
  /-- How many took all their samples. -/
  done : Nat := 0
  /-- The round has failed. -/
  failed : Bool := false

/-- What the scheduler and the environment choose. -/
inductive Action where
  /-- The caller starts the next thread, or cannot. -/
  | spawn (ok : Bool)
  /-- A stream takes a step. `writeOk` says whether its write succeeds, if it makes one. -/
  | stream (id : Fin c.streams) (writeOk : Bool)
  deriving DecidableEq, Repr

variable {c}

/-- Replace one stream. -/
def State.set (s : State c) (id : Fin c.streams) (w : Stream c) : State c :=
  { s with stream := fun j => if j = id then w else s.stream j }

/-- Move a stream on. -/
def State.goto (s : State c) (id : Fin c.streams) (pc : Pc) : State c :=
  s.set id { s.stream id with pc }

/-- The stream completed a write (`Progress.completed`). Every other one can see that. -/
def State.wrote (s : State c) (id : Fin c.streams) : State c :=
  { s with stream := fun j =>
      { s.stream j with
        moved := fun k => (s.stream j).moved k || decide (k = id)
        fresh := fun k => (s.stream j).fresh k || decide (k = id) } }

/-- A stream may pass a barrier with this count. It waits otherwise (`rendezvous`). -/
def Passes (s : State c) (barrier : Bool) (count : Nat) : Prop :=
  barrier = false ∨ count = c.streams ∨ (c.waitsSeeFailure ∧ s.failed)

instance (s : State c) (barrier : Bool) (count : Nat) : Decidable (Passes s barrier count) := by
  unfold Passes; infer_instance

/-- Every other stream is in the set. -/
def Others (id : Fin c.streams) (seen : Fin c.streams → Bool) : Prop := ∀ j, j ≠ id → seen j

instance (id : Fin c.streams) (seen : Fin c.streams → Bool) : Decidable (Others id seen) := by
  unfold Others; infer_instance

/-- The stream is not waiting. -/
def CanStep (s : State c) (id : Fin c.streams) : Prop :=
  match (s.stream id).pc with
  | .notStarted => False
  | .atReady => Passes s c.readyBarrier s.ready
  | .atPrimed => Passes s c.primedBarrier s.primed
  | .exited => False
  | _ => True

instance (s : State c) (id : Fin c.streams) : Decidable (CanStep s id) := by
  unfold CanStep; split <;> infer_instance

/-- One step of a stream. -/
def advance (s : State c) (id : Fin c.streams) (writeOk : Bool) : State c :=
  let w := s.stream id
  match w.pc with
  | .notStarted => s
  | .warming => { s.set id { w with warm := true, pc := .atReady } with ready := s.ready + 1 }
  | .atReady => s.goto id (if s.failed then .exited else .priming)
  | .priming =>
    if writeOk then
      { (s.set id { w with primed := true, pc := .atPrimed }).wrote id with primed := s.primed + 1 }
    else s.goto id .failing
  | .atPrimed => s.goto id (if s.failed then .exited else .snapshot)
  | .snapshot => s.set id { w with moved := fun _ => false, writes := 0, pc := .sampling }
  | .sampling =>
    if s.failed then s.goto id .exited
    else s.set id { w with fresh := if w.writes = 0 then fun _ => false else w.fresh, pc := .writing }
  | .writing =>
    if writeOk then
      (s.set id { w with
        writes := w.writes + 1
        pc := if w.writes + 1 < c.writes w.block then .sampling else .checking }).wrote id
    else s.goto id .failing
  | .checking =>
    let after := { w with
      covered := w.covered && decide (Others id w.moved)
      loaded := w.loaded && decide (Others id w.fresh) }
    if c.overlapCheck ∧ ¬ Others id w.moved then s.set id { after with pc := .failing }
    else if w.block + 1 = c.blocks then
      { s.set id { after with sampled := true, pc := if c.tailLoad then .tail else .exited } with
        done := s.done + 1 }
    else s.set id { after with block := w.block + 1, pc := .snapshot }
  | .tail =>
    s.goto id (if s.done = c.streams ∨ (c.tailSeesFailure ∧ s.failed) then .exited else .tailWriting)
  | .tailWriting => if writeOk then (s.goto id .tail).wrote id else s.goto id .failing
  | .failing => { s.goto id .exited with failed := true }
  | .exited => s

/-- The caller starts the threads one by one. If it cannot, it waits for those it has started. -/
def spawn (s : State c) (h : s.spawned < c.streams) (ok : Bool) : State c :=
  if ok then { s.goto ⟨s.spawned, h⟩ .warming with spawned := s.spawned + 1 }
  else { s with spawnFailed := true, failed := true }

variable (c)

/-- The transition function. -/
def step (s : State c) : Action c → Option (State c)
  | .spawn ok =>
    if h : s.spawned < c.streams then if s.spawnFailed then none else some (spawn s h ok) else none
  | .stream id writeOk => if CanStep s id then some (advance s id writeOk) else none

/-- The transition system. -/
@[reducible] def system : TransitionSystem where
  State := State c
  Action := Action c
  init := {}
  step := step c

end Hostping.Collective
