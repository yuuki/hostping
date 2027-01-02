import Hostping.CollectiveRound.Model

/-! # What must hold of a round of the collective stress

Only definitions. They restate `specs/README.md`; `Safety.lean` and `Liveness.lean` prove
them. -/

namespace Hostping.CollectiveRound

/-- The stream is between its first snapshot and the moment it counts as done. -/
def Stream.samples (w : Stream) : Bool :=
  w.pc = .snapshot ∨ w.pc = .sampling ∨ w.pc = .writing ∨ w.pc = .checking ∨ w.pc = .finishing

/-- The round is over. -/
def joined (c : Config) (s : State) : Prop :=
  (s.spawned = c.streams ∨ s.spawnFailed) ∧ ∀ w ∈ s.streams.take s.spawned, w.pc = .exited

/-- The round is over and has a result. -/
def valid (c : Config) (s : State) : Prop := joined c s ∧ ¬ s.failed

/-- The first write of any stream comes after the warm-up of all. -/
def WritesAfterWarmUp (s : State) : Prop :=
  ∀ w ∈ s.streams, w.primed ∨ w.pc = .priming → ∀ other ∈ s.streams, other.warm

/-- No stream samples before every stream has written. -/
def SamplesAfterPrimers (s : State) : Prop :=
  ∀ w ∈ s.streams, w.samples → ∀ other ∈ s.streams, other.primed

/-- While a stream samples, no other one has left, unless the round has failed. -/
def LoadWhileSampling (s : State) : Prop :=
  (∃ w ∈ s.streams, w.samples) ∧ (∃ w ∈ s.streams, w.pc = .exited) → s.failed

/-- In a valid round every stream took all samples, and in every block every other stream
completed a write between the two moments at which this one read its progress. -/
def ValidRoundOverlaps (c : Config) (s : State) : Prop :=
  valid c s → ∀ w ∈ s.streams, w.sampled ∧ w.covered

/-- Stronger, and false: that write came after the first sampled write of the block had
begun. A stream can be held up between its snapshot and that write. -/
def ValidRoundIsLoaded (c : Config) (s : State) : Prop := valid c s → ∀ w ∈ s.streams, w.loaded

/-- Every safety property of the contract. -/
def Safety (c : Config) (s : State) : Prop :=
  WritesAfterWarmUp s ∧ SamplesAfterPrimers s ∧ LoadWhileSampling s ∧ ValidRoundOverlaps c s

section
variable (c : Config) (s : State)
instance : Decidable (joined c s) := by unfold joined; infer_instance
instance : Decidable (valid c s) := by unfold valid; infer_instance
instance : Decidable (WritesAfterWarmUp s) := by unfold WritesAfterWarmUp; infer_instance
instance : Decidable (SamplesAfterPrimers s) := by unfold SamplesAfterPrimers; infer_instance
instance : Decidable (LoadWhileSampling s) := by unfold LoadWhileSampling; infer_instance
instance : Decidable (ValidRoundOverlaps c s) := by unfold ValidRoundOverlaps; infer_instance
instance : Decidable (ValidRoundIsLoaded c s) := by unfold ValidRoundIsLoaded; infer_instance
instance : Decidable (Safety c s) := by unfold Safety; infer_instance
end

/-! ## Liveness -/

def AnyStep (_ : State) (_ : Action) : Prop := True
/-- A step of the stream `id`. -/
def StepOf (id : Nat) (_ : State) (a : Action) : Prop := ∃ ok, a = .stream id ok

/-- The write of the step that the stream `id` is about to take. -/
def writes (s : State) (id : Nat) : Prop :=
  s.streams[id]?.any (fun w => w.pc = .priming ∨ w.pc = .writing ∨ w.pc = .tailWriting) = true
def AnySpawn (_ : State) (a : Action) : Prop := ∃ ok, a = .spawn ok
/-- The same, except for a write. -/
def StepWithoutWrite (id : Nat) (s : State) (a : Action) : Prop := StepOf id s a ∧ ¬ writes s id

section
variable {c : Config} (b : (system c).Behaviour)

/-- No thread is stopped for ever, and every write ends, with or without success. -/
def Scheduled : Prop := b.WeakFair AnyStep ∧ ∀ id < c.streams, b.WeakFair (StepOf id)
/-- The same without the assumption that every write ends. -/
def WritesCanHang : Prop := b.WeakFair AnySpawn ∧ ∀ id < c.streams, b.WeakFair (StepWithoutWrite id)
def Ends : Prop := ∃ i, joined c (b.state i)
end

def RoundEnds (c : Config) : Prop := ∀ b : (system c).Behaviour, Scheduled b → Ends b
/-- Stronger than the contract, and false. -/
def RoundEndsWithoutWrites (c : Config) : Prop := ∀ b : (system c).Behaviour, WritesCanHang b → Ends b

end Hostping.CollectiveRound
