import Hostping.PassiveEvents.Model

/-! # What must hold of the reports of uncorrectable PCIe link errors

Only definitions. They restate `specs/README.md`; `Safety.lean` and `Liveness.lean` prove them. -/

namespace Hostping.PassiveEvents

def owes (s : State) (e : Nat) : Prop := s.track.win = e ∨ e ∈ wins s.track.previous

/-- An event that fewer than two reports named is not forgotten. -/
def NoEventForgotten (s : State) : Prop :=
  ∀ e ∈ List.range' 1 s.counted, s.namedBy e < REPORTS → owes s e

/-- The daemon counts every report that named an event, and no other. So an event that
is repeated after a newer one came is named by two reports, not by more. -/
def CountsAreExact (s : State) : Prop :=
  (s.tracked → s.track.reports = s.namedBy s.track.win) ∧
  ∀ o ∈ s.track.previous, o.reports = s.namedBy o.win

/-- A cause that is due waits for nothing but a held report, or for the next poll when
this one started an engine run. -/
def NothingOverdue (c : Config) (s : State) : Prop :=
  due c s → s.held.held ∨ s.rebaseline

/-- And when the polls fail, for no longer than the hold limit. -/
def HoldIsLimited (c : Config) (s : State) : Prop :=
  due c s ∧ s.failed → s.held.age < c.holdLimit

/-- A passive report never comes while a held report may still name its causes. -/
def HeldReportFirst (c : Config) (s : State) : Prop :=
  ∀ r ∈ s.written, r.kind = .passive → ¬ s.held.held ∨ (s.failed ∧ s.held.age ≥ c.holdLimit)

/-- An event whose finding ended is dropped once two reports named it. -/
def EndedIsDropped (s : State) : Prop := s.track.ended → s.track.reports < REPORTS

/-- All of them. -/
def Safety (c : Config) (s : State) : Prop :=
  NoEventForgotten s ∧ CountsAreExact s ∧ NothingOverdue c s ∧ HoldIsLimited c s ∧
  HeldReportFirst c s ∧ EndedIsDropped s

section
variable (c : Config) (s : State)
instance (e : Nat) : Decidable (owes s e) := by unfold owes; infer_instance
instance : Decidable (NoEventForgotten s) := by unfold NoEventForgotten; infer_instance
instance : Decidable (CountsAreExact s) := by unfold CountsAreExact; infer_instance
instance : Decidable (NothingOverdue c s) := by unfold NothingOverdue; infer_instance
instance : Decidable (HoldIsLimited c s) := by unfold HoldIsLimited; infer_instance
instance : Decidable (HeldReportFirst c s) := by unfold HeldReportFirst; infer_instance
instance : Decidable (EndedIsDropped s) := by unfold EndedIsDropped; infer_instance
instance : Decidable (Safety c s) := by unfold Safety; infer_instance
end

/-! ## Liveness -/

/-- A tick. -/
def AnyTick (_ : State) (_ : Action) : Prop := True
/-- A tick whose poll succeeds. -/
def GoodTick (_ : State) (a : Action) : Prop := a.poll ≠ .fails
/-- A clean poll that starts no run. The poll right after a run is not clean: it only
takes a baseline. -/
def QuietTick (s : State) (a : Action) : Prop :=
  a.poll ≠ .fails ∧ a.starts = false ∧ s.rebaseline = false

section
variable {c : Config} (b : (system c).Behaviour)

/-- Polls succeed again and again. -/
def PollsSucceed : Prop := b.WeakFair GoodTick
/-- Clean polls that start no run come again and again: the cooldowns and
`--idle-interval` see to it. -/
def RunsPause : Prop := b.StrongFair QuietTick
/-- The loop goes on. -/
def LoopRuns : Prop := b.WeakFair AnyTick
/-- From some point on, all polls fail. -/
def PollsFailForEver : Prop := ∃ n, ∀ i, n ≤ i → (b.state i).failed

/-- In the end, two reports name every error. -/
def NamedTwice : Prop :=
  ∀ e, 1 ≤ e → ∀ n, e ≤ (b.state n).counted → ∃ i, n ≤ i ∧ REPORTS ≤ (b.state i).namedBy e
end

def EveryEventNamedTwice (c : Config) : Prop :=
  ∀ b : (system c).Behaviour, PollsSucceed b → RunsPause b → NamedTwice b
def NamedTwiceWhenPollsFail (c : Config) : Prop :=
  ∀ b : (system c).Behaviour, LoopRuns b → PollsFailForEver b → NamedTwice b
/-- Stronger than the contract, and false. -/
def NamedTwiceWithoutPause (c : Config) : Prop :=
  ∀ b : (system c).Behaviour, PollsSucceed b → NamedTwice b

end Hostping.PassiveEvents
