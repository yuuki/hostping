import Hostping.Passive.Model

/-!
What must hold of the reports of uncorrectable PCIe link errors. These are the requirements:
a proof that fails is no reason to weaken one. `Theorems.lean` proves them.
-/

namespace Hostping.Passive

variable (c : Config)

/-- The contract: the assumption holds and every mechanism is on. The sizes are free. -/
structure Config.Contract : Prop where
  /-- Reports that are due are written. -/
  writesSucceed : c.writesSucceed = true
  /-- See `Config`. -/
  keepEnded : c.keepEnded = true
  /-- See `Config`. -/
  keepReplaced : c.keepReplaced = true
  /-- See `Config`. -/
  countReplaced : c.countReplaced = true
  /-- See `Config`. -/
  countHeld : c.countHeld = true
  /-- See `Config`. -/
  matchWindow : c.matchWindow = true
  /-- See `Config`. -/
  limitHold : c.limitHold = true
  /-- See `Config`. -/
  holdFirst : c.holdFirst = true
  /-- `--idle-interval` is at least one tick. -/
  every : 0 < c.every
  /-- At least one report has to name an event. -/
  reports : 0 < c.reports

/-! ## Safety -/

/-- The daemon still keeps the event. -/
def Owes (s : State) (e : Nat) : Prop := s.track.win = e ∨ e ∈ wins s.track.previous

/-- An event that too few reports named is not forgotten. -/
def NoEventForgotten (s : State) : Prop :=
  ∀ e ≤ s.counted, 1 ≤ e → s.namedBy e < c.reports → Owes s e

/-- The daemon counts every report that named an event, and no other. So an event that is repeated
after a newer one came is named by `Config.reports` reports, not by more. -/
def CountsAreExact (s : State) : Prop :=
  (s.track.win ≠ 0 → s.track.reports = s.namedBy s.track.win) ∧
  ∀ o ∈ s.track.previous, o.reports = s.namedBy o.win

/-- A cause that is due waits for nothing but a held report, or for the next poll when this one
started an engine run. -/
def NothingOverdue (s : State) : Prop := Due c s → s.held.held ∨ s.rebaseline

/-- And when the polls fail, for no longer than `Config.holdLimit`. -/
def HoldIsLimited (s : State) : Prop := Due c s → s.failed → s.held.age < c.holdLimit

/-- A passive report never comes while a held report may still name its causes. -/
def HeldReportFirst (s : State) : Prop :=
  ∀ r ∈ s.written, r.kind = .passive → !s.held.held ∨ (s.failed ∧ s.held.age ≥ c.holdLimit)

/-- An event whose finding ended is dropped once enough reports named it. -/
def EndedIsDropped (s : State) : Prop := s.track.ended → s.track.reports < c.reports

section
variable (s : State)
instance (e : Nat) : Decidable (Owes s e) := by unfold Owes; infer_instance
instance : Decidable (NoEventForgotten c s) := by unfold NoEventForgotten; infer_instance
instance : Decidable (CountsAreExact s) := by unfold CountsAreExact; infer_instance
instance : Decidable (NothingOverdue c s) := by unfold NothingOverdue; infer_instance
instance : Decidable (HoldIsLimited c s) := by unfold HoldIsLimited; infer_instance
instance : Decidable (HeldReportFirst c s) := by unfold HeldReportFirst; infer_instance
instance : Decidable (EndedIsDropped c s) := by unfold EndedIsDropped; infer_instance
end

/-! ## Liveness -/

/-- A tick with a poll that succeeds. -/
def GoodTick : (system c).Kind := fun s t =>
  ∃ a : Action, a.poll ≠ .fails ∧ (system c).step s a = some t

/-- A tick with a clean poll that starts no run. -/
def QuietTick : (system c).Kind := fun s t =>
  ∃ a : Action, s.rebaseline = false ∧ a.poll ≠ .fails ∧ a.starts = false ∧ (system c).step s a = some t

variable {c}

/-- Assumption: polls succeed again and again. -/
def PollsSucceed (e : (system c).Execution) : Prop := e.WeakFair (GoodTick c)

/-- Assumption: clean polls that start no run come again and again. The cooldowns and
`--idle-interval` see to it. -/
def RunsPause (e : (system c).Execution) : Prop := e.StrongFair (QuietTick c)

/-- Assumption: the daemon's loop goes on. -/
def LoopRuns (e : (system c).Execution) : Prop := e.WeakFair (system c).Next

/-- From some moment on, every poll fails, as for an RNIC that left the bus. -/
def PollsFail (e : (system c).Execution) : Prop := e.EventuallyAlways fun s => s.failed

/-- Every event that is counted is named by enough reports in the end. -/
def EveryEventNamed (e : (system c).Execution) : Prop :=
  ∀ ev, 1 ≤ ev → e.LeadsTo (fun s => ev ≤ s.counted) (fun s => c.reports ≤ s.namedBy ev)

end Hostping.Passive
