import Hostping.Collective.Model

/-!
What must hold of a round of the collective stress. These are the requirements: a proof that fails
is no reason to weaken one. `Theorems.lean` proves them.
-/

namespace Hostping.Collective

/-- The contract: every mechanism is on. The sizes are free. -/
structure Config.Contract (c : Config) : Prop where
  /-- See `Config`. -/
  readyBarrier : c.readyBarrier = true
  /-- See `Config`. -/
  primedBarrier : c.primedBarrier = true
  /-- See `Config`. -/
  overlapCheck : c.overlapCheck = true
  /-- See `Config`. -/
  tailLoad : c.tailLoad = true
  /-- See `Config`. -/
  waitsSeeFailure : c.waitsSeeFailure = true
  /-- See `Config`. -/
  tailSeesFailure : c.tailSeesFailure = true

variable {c : Config}

/-- The round is over: the caller has joined every thread that it started. -/
def Joined (s : State c) : Prop :=
  (s.spawned = c.streams ∨ s.spawnFailed) ∧ ∀ i : Fin c.streams, i.val < s.spawned → (s.stream i).pc = .exited

/-- The round is over and counts. -/
def Valid (s : State c) : Prop := Joined s ∧ s.failed = false

/-- The stream takes its samples. -/
def Samples (w : Stream c) : Prop :=
  w.pc = .snapshot ∨ w.pc = .sampling ∨ w.pc = .writing ∨ w.pc = .checking

/-! ## Safety -/

/-- The first write of any stream comes after the warm-up of all. -/
def WritesAfterWarmUp (s : State c) : Prop :=
  ∀ i, ((s.stream i).primed ∨ (s.stream i).pc = .priming) → ∀ j, (s.stream j).warm

/-- No stream samples before every stream has written. -/
def SamplesAfterPrimers (s : State c) : Prop := ∀ i, Samples (s.stream i) → ∀ j, (s.stream j).primed

/-- While a stream samples, no other one has left, unless the round has failed. -/
def LoadWhileSampling (s : State c) : Prop :=
  ∀ i, Samples (s.stream i) → ∀ j, (s.stream j).pc = .exited → s.failed

/-- In a valid round every stream took all samples, and every other stream completed a write between
the snapshot and the end of every block. -/
def ValidRoundOverlaps (s : State c) : Prop := Valid s → ∀ i, (s.stream i).sampled ∧ (s.stream i).covered

/-- Stronger, and false (`Counterexamples.lean`): that write came after the first sampled write of
the block had begun. A stream can be held up between its snapshot and that write. -/
def ValidRoundIsLoaded (s : State c) : Prop := Valid s → ∀ i, (s.stream i).loaded

section
variable (s : State c)
instance : Decidable (Joined s) := by unfold Joined; infer_instance
instance : Decidable (Valid s) := by unfold Valid; infer_instance
instance (w : Stream c) : Decidable (Samples w) := by unfold Samples; infer_instance
instance : Decidable (WritesAfterWarmUp s) := by unfold WritesAfterWarmUp; infer_instance
instance : Decidable (SamplesAfterPrimers s) := by unfold SamplesAfterPrimers; infer_instance
instance : Decidable (LoadWhileSampling s) := by unfold LoadWhileSampling; infer_instance
instance : Decidable (ValidRoundOverlaps s) := by unfold ValidRoundOverlaps; infer_instance
instance : Decidable (ValidRoundIsLoaded s) := by unfold ValidRoundIsLoaded; infer_instance
end

/-! ## Liveness -/

variable (c)

/-- A step of one stream. -/
def StreamStep (id : Fin c.streams) : (system c).Kind := fun s t =>
  ∃ writeOk, (system c).step s (.stream id writeOk) = some t

/-- A step of one stream that is no write. -/
def StepWithoutWrite (id : Fin c.streams) : (system c).Kind := fun s t =>
  (s.stream id).pc ≠ .priming ∧ (s.stream id).pc ≠ .writing ∧ (s.stream id).pc ≠ .tailWriting ∧ StreamStep c id s t

/-- The caller starts a thread, or cannot. -/
def SpawnStep : (system c).Kind := fun s t => ∃ ok, (system c).step s (.spawn ok) = some t

variable {c}

/-- Assumption: no thread is stopped for ever, and every write ends, with or without success. -/
def Scheduled (e : (system c).Execution) : Prop :=
  e.WeakFair (system c).Next ∧ ∀ id, e.WeakFair (StreamStep c id)

/-- The same without the assumption that every write ends. -/
def WritesCanHang (e : (system c).Execution) : Prop :=
  e.WeakFair (SpawnStep c) ∧ ∀ id, e.WeakFair (StepWithoutWrite c id)

/-- The round ends. -/
def Ends (e : (system c).Execution) : Prop := ∃ n, Joined (e.state n)

end Hostping.Collective
