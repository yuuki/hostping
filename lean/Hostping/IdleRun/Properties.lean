import Hostping.IdleRun.Model

/-!
What must hold of the streaks across idle-mode runs, discards and restarts. These are the
requirements: a proof that fails is no reason to weaken one. `Theorems.lean` proves them.
-/

namespace Hostping.IdleRun

variable (c : Config)

/-- The contract: every mechanism is on and the state file can be written. The sizes are free, and
the daemon may be killed unless a theorem says otherwise. -/
structure Config.Contract : Prop where
  /-- Assumption: the state file can be written. -/
  saves : c.savesFail = false
  /-- See `Config`. -/
  hold : c.hold = true
  /-- See `Config`. -/
  skipBaseline : c.skipBaseline = true
  /-- See `Config`. -/
  rollBack : c.rollBack = true
  /-- See `Config`. -/
  stopRollsBack : c.stopRollsBack = true
  /-- See `Config`. -/
  stopCountsRun : c.stopCountsRun = true
  /-- See `Config`. -/
  checkBoot : c.checkBoot = true
  /-- See `Config`. -/
  checkAge : c.checkAge = true
  /-- See `Config`. -/
  checkIdle : c.checkIdle = true
  /-- `--flap-window` is at least 1. -/
  flap : 0 < c.flap

/-! ## Safety -/

/-- The streak that the daemon goes on with if the held run is not confirmed. -/
def settledStreak (s : State) : Nat := if s.held.held then s.held.before else s.streak

/-- While the daemon runs, the streak is that of the confirmed runs: a discarded run leaves no
trace, and neither a stop, a crash nor a restart adds or loses a run. -/
def OnlyConfirmedRunsCount (s : State) : Prop := s.up → settledStreak s = s.evidence

/-- Weaker: no streak is longer than the confirmed runs make it. -/
def NoInventedStreak (s : State) : Prop := s.up → settledStreak s ≤ s.evidence

/-- The file never holds the streak of a run that is not confirmed. -/
def FileHoldsConfirmedRuns (s : State) : Prop :=
  s.file.exist → s.file.thisBoot → s.up → s.file.streak = s.evidence ∨ min s.file.updated s.file.lastIdle = c.old

/-- A flapping diagnosis rests on `--flap-window` confirmed runs in a row. -/
def FlappingIsProven (s : State) : Prop := ∀ r ∈ s.written, r.flapping → c.flap ≤ s.evidence

/-- Every idle-mode report was followed by a clean poll of an idle host. -/
def IdleReportsAreConfirmed (s : State) : Prop := s.misjudged = false

/-- The last run in a restored file is no older than `--flap-window` idle intervals. That can be a
discarded run, so the last one that counted for the streak can be older. -/
def RestoredIsRecent (s : State) : Prop := ∀ age ∈ s.restored, age ≤ c.maxAge

/-- No restart within one boot pulls a scheduled idle run forward, counted from the last one that
measured. One that failed is not in the file. -/
def IdleCadenceKept (s : State) : Prop := s.early = false

section
variable (s : State)
instance : Decidable (OnlyConfirmedRunsCount s) := by unfold OnlyConfirmedRunsCount; infer_instance
instance : Decidable (NoInventedStreak s) := by unfold NoInventedStreak; infer_instance
instance : Decidable (FileHoldsConfirmedRuns c s) := by unfold FileHoldsConfirmedRuns; infer_instance
instance : Decidable (FlappingIsProven c s) := by unfold FlappingIsProven; infer_instance
instance : Decidable (IdleReportsAreConfirmed s) := by unfold IdleReportsAreConfirmed; infer_instance
instance : Decidable (RestoredIsRecent c s) := by unfold RestoredIsRecent; infer_instance
instance : Decidable (IdleCadenceKept s) := by unfold IdleCadenceKept; infer_instance
end

/-! ## Liveness -/

/-- A tick with a poll that succeeds and a state file that can be written. -/
def CleanTick : (system c).Kind := fun s t =>
  ∃ poll alarm reading, poll ≠ .pollFails ∧ (system c).step s (.tick poll alarm reading true) = some t

variable {c}

/-- Assumption: while the daemon runs, polls succeed again and again. -/
def PollsSucceed (e : (system c).Execution) : Prop := e.StrongFair (CleanTick c)

/-- A held report does not wait for ever: it is confirmed or dropped, or the daemon ends, or a new
run took its place. -/
def HeldIsSettled (e : (system c).Execution) : Prop :=
  e.LeadsTo (fun s => s.held.held) (fun s => s.held.held = false ∨ s.held.age = 0)

end Hostping.IdleRun
