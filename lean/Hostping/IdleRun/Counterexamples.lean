import Hostping.IdleRun.Instances

/-!
No mechanism and no assumption of the contract can be left out: without it, a property fails. Each
theorem has the shortest counterexample (`lake exe explore --trace`), which the kernel runs through
the transition function.
-/

namespace Hostping.IdleRun

open TransitionSystem

/-- A tick of a poll that finds an idle host, with a gray reading if a run starts. -/
def idleTick (alarm : Bool) : Action := .tick .hostIdle alarm .gray true
/-- The same for a busy host. -/
def busyTick (alarm : Bool) : Action := .tick .hostBusy alarm .gray true

/-- A daemon that is killed while a run is held forgets when it ran, so the next one comes early. This
is a limit of the design, not a fault: `docs/operations.md` promises the cadence across a stop. -/
theorem crash_pulls_run_forward : (system withCrashes).CanReach fun s => ¬ IdleCadenceKept s :=
  canReach_of_run [idleTick true, idleTick false, .crash, .start false, idleTick true, idleTick false] (by decide +kernel)

/-- A clean run that cannot be saved is lost, and the gray streak before it comes back. This is why
the contract assumes that the file can be written; the daemon logs that it cannot. -/
theorem failing_saves : (system failingSaves).CanReach fun s => ¬ NoInventedStreak s :=
  canReach_of_run [idleTick true, busyTick true, idleTick true, .tick .hostBusy true .clean false, .stop false,
    .start false] (by decide +kernel)

/-- An idle-mode report has to wait. -/
theorem no_hold : (system noHold).CanReach fun s => ¬ IdleReportsAreConfirmed s :=
  canReach_of_run [idleTick true, idleTick true] (by decide +kernel)

/-- The poll right after the run covers the run itself, so it proves nothing. -/
theorem baseline_poll_decides : (system baselinePollDecides).CanReach fun s => ¬ IdleReportsAreConfirmed s :=
  canReach_of_run [idleTick true, idleTick true, idleTick true] (by decide +kernel)

/-- A discarded run must not stay in the streak. -/
theorem no_rollback : (system noRollback).CanReach fun s => ¬ NoInventedStreak s :=
  canReach_of_run [idleTick true, idleTick true, idleTick true, busyTick true] (by decide +kernel)

/-- Else it can make a flapping diagnosis. -/
theorem no_rollback_flapping : (system noRollback).CanReach fun s => ¬ FlappingIsProven noRollback s :=
  canReach_of_run [idleTick true, idleTick true, idleTick true, busyTick true] (by decide +kernel)

/-- Nor must a run that was held at the end. -/
theorem stop_keeps_held_streak : (system stopKeepsHeldStreak).CanReach fun s => ¬ NoInventedStreak s :=
  canReach_of_run [idleTick true, idleTick false, .stop true, .start false] (by decide +kernel)

/-- But that run did take place, and the cadence has to know. -/
theorem stop_forgets_held_run : (system stopForgetsHeldRun).CanReach fun s => ¬ IdleCadenceKept s :=
  canReach_of_run [idleTick true, idleTick false, .stop true, .start false, idleTick true, idleTick false]
    (by decide +kernel)

/-- A busy host must not confirm a run: its streak would count. -/
theorem any_host : (system anyHost).CanReach fun s => ¬ NoInventedStreak s :=
  canReach_of_run [idleTick true, idleTick true, idleTick true, busyTick true] (by decide +kernel)

/-- And its report would claim an idle host. -/
theorem any_host_report : (system anyHost).CanReach fun s => ¬ IdleReportsAreConfirmed s :=
  canReach_of_run [idleTick true, idleTick true, idleTick true, busyTick true] (by decide +kernel)

/-- The links retrain on a reboot, so an earlier boot's streak is no evidence. -/
theorem any_boot : (system anyBoot).CanReach fun s => ¬ NoInventedStreak s :=
  canReach_of_run [idleTick true, busyTick true, .stop true, .start true] (by decide +kernel)

/-- A file without a recent run must not be restored. -/
theorem any_age : (system anyAge).CanReach fun s => ¬ RestoredIsRecent anyAge s :=
  canReach_of_run [idleTick true, idleTick true, .stop true, .start false] (by decide +kernel)

/-- If every poll fails, a held report waits for ever: nothing can confirm the run. Nothing is lost,
because its report was not written and its run is in no streak. -/
theorem held_for_ever_when_polls_fail :
    ∃ x : (system contract).Execution, (∀ n, ∃ m, n ≤ m ∧ (x.state m).up = true) ∧ ¬ HeldIsSettled x := by
  let fail : Action := .tick .pollFails false .gray true
  let path : List (system contract).Action := [idleTick true, idleTick true, fail, fail, fail, fail, fail, fail, fail, fail]
  have hc : Closes path [fail] := by decide +kernel
  have h1 : ∀ m, path.length ≤ m → (fun s : State => s.up = true ∧ s.held.held = true ∧ s.held.age ≠ 0)
      ((lasso path [fail]).state m) := fun m hm => lasso_always hc (by decide +kernel)
      (P := fun s : State => s.up = true ∧ s.held.held = true ∧ s.held.age ≠ 0) (by decide +kernel) hm
  refine ⟨lasso path [fail], fun n => ⟨n + path.length, by omega, (h1 _ (by omega)).1⟩, fun h => ?_⟩
  obtain ⟨m, hm, h2⟩ := h path.length (h1 _ (Nat.le_refl _)).2.1
  have := h1 m hm
  simp_all

end Hostping.IdleRun
