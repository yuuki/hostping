import Hostping.IdleRun.Model

/-! # What must hold of the streaks across idle-mode runs and restarts

Only definitions. They restate `specs/README.md`; `Safety.lean` and `Liveness.lean` prove
them. -/

namespace Hostping.IdleRun

/-- The streak that the daemon goes on with if the held run is not confirmed. -/
def settledStreak (s : State) : Nat := if s.held.held then s.held.before else s.streak

/-- While the daemon runs, the streak is that of the confirmed runs: a discarded run leaves
no trace, and neither a stop, a crash nor a restart adds or loses a run. -/
def OnlyConfirmedRunsCount (s : State) : Prop := s.up → settledStreak s = s.evidence

/-- Weaker: no streak is longer than the confirmed runs make it. -/
def NoInventedStreak (s : State) : Prop := s.up → settledStreak s ≤ s.evidence

/-- The file never holds the streak of a run that is not confirmed. -/
def FileHoldsConfirmedRuns (c : Config) (s : State) : Prop :=
  s.file.present ∧ s.file.thisBoot ∧ s.up →
    s.file.streak = s.evidence ∨ min s.file.updated s.file.lastIdle = c.old

/-- A flapping diagnosis rests on `flap` confirmed runs in a row. -/
def FlappingIsProven (c : Config) (s : State) : Prop := ∀ r ∈ s.written, r.flapping → s.evidence ≥ c.flap

/-- Every idle-mode report was followed by a clean poll of an idle host. -/
def IdleReportsAreConfirmed (s : State) : Prop := ¬ s.misjudged

/-- The last run in a restored file is no older than `flap` idle intervals. That can be a
discarded run, so the last one that counted for the streak can be older. -/
def RestoredIsRecent (c : Config) (s : State) : Prop := ∀ age ∈ s.restored, age ≤ c.maxAge

/-- No restart within one boot pulls a scheduled idle run forward, counted from the last one
that measured. One that failed is not in the file. -/
def IdleCadenceKept (s : State) : Prop := ¬ s.early

/-- What also holds when the daemon can be killed. -/
def Safety (c : Config) (s : State) : Prop :=
  OnlyConfirmedRunsCount s ∧ NoInventedStreak s ∧ FileHoldsConfirmedRuns c s ∧ FlappingIsProven c s ∧
  IdleReportsAreConfirmed s ∧ RestoredIsRecent c s

section
variable (c : Config) (s : State)
instance : Decidable (OnlyConfirmedRunsCount s) := by unfold OnlyConfirmedRunsCount; infer_instance
instance : Decidable (NoInventedStreak s) := by unfold NoInventedStreak; infer_instance
instance : Decidable (FileHoldsConfirmedRuns c s) := by unfold FileHoldsConfirmedRuns; infer_instance
instance : Decidable (FlappingIsProven c s) := by unfold FlappingIsProven; infer_instance
instance : Decidable (IdleReportsAreConfirmed s) := by unfold IdleReportsAreConfirmed; infer_instance
instance : Decidable (RestoredIsRecent c s) :=
  decidable_of_iff (s.restored.all (· ≤ c.maxAge) = true) (by simp [RestoredIsRecent, Option.all_eq_true])
instance : Decidable (IdleCadenceKept s) := by unfold IdleCadenceKept; infer_instance
instance : Decidable (Safety c s) := by unfold Safety; infer_instance
end

/-! ## Liveness -/

/-- A tick of a running daemon whose poll succeeds. -/
def CleanTick (_ : State) : Action → Prop
  | .tick poll _ _ _ => poll ≠ .pollFails
  | _ => False

section
variable {c : Config} (b : (system c).Behaviour)

/-- While the daemon runs, polls succeed again and again. -/
def PollsSucceed : Prop := b.StrongFair CleanTick

/-- A held report does not wait for ever: it is confirmed or dropped (and another one can be
held at once), or the daemon ends. -/
def Settled : Prop :=
  ∀ n, (b.state n).held.held → ∃ i, n ≤ i ∧ (¬ (b.state i).held.held ∨ (b.state i).held.age = 0)
end

def HeldIsSettled (c : Config) : Prop := ∀ b : (system c).Behaviour, PollsSucceed b → Settled b
/-- Stronger than the contract, and false. -/
def AlwaysSettled (c : Config) : Prop := ∀ b : (system c).Behaviour, Settled b

end Hostping.IdleRun
