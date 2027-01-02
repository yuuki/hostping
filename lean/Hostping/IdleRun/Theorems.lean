import Hostping.IdleRun.Instances
import Hostping.IdleRun.Proofs

/-!
What is proved of the streaks across idle-mode runs, for every `--flap-window` of at least 1, every
`--idle-interval`, and every sequence of actions. The daemon may be killed at any time, except for
the idle cadence. The state file can be written.

These are theorems about the model. `lean/README.md` says what links it to the code. Each theorem
has a witness: an execution that is not a trivial case of it.
-/

namespace Hostping.IdleRun

open TransitionSystem

variable {c : Config} {s : State}

/-- While the daemon runs, its streak is that of the confirmed runs. -/
theorem only_confirmed_runs_count (hc : c.Contract) (h : (system c).Reachable s) : OnlyConfirmedRunsCount s :=
  (inv_reachable hc h).1.settled

/-- A run is held on top of a streak of one confirmed run, after a restart. -/
theorem only_confirmed_runs_count_witness :
    (system traced).CanReach fun s => s.up = true ∧ s.held.held = true ∧ s.evidence = 1 ∧ s.streak = 2 :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostBusy true .gray true, .stop true, .start false,
    .tick .hostIdle false .gray true, .tick .hostIdle true .gray true] (by decide +kernel)

/-- So no streak is longer than the confirmed runs make it. -/
theorem no_invented_streak (hc : c.Contract) (h : (system c).Reachable s) : NoInventedStreak s :=
  fun hu => Nat.le_of_eq (only_confirmed_runs_count hc h hu)

/-- A discard that took a gray run back. -/
theorem no_invented_streak_witness : ∃ s t, (system traced).Reachable s ∧
    (system traced).step s (.tick .hostBusy false .clean true) = some t ∧ s.streak = 1 ∧ t.streak = 0 := by
  obtain ⟨s, hs, h1, h2⟩ : (system traced).CanReach fun s =>
      s.streak = 1 ∧ ∃ t ∈ (system traced).step s (.tick .hostBusy false .clean true), t.streak = 0 :=
    canReach_of_run [.tick .hostIdle true .gray true, .tick .hostIdle true .gray true, .tick .hostIdle true .gray true]
      (by decide +kernel)
  obtain ⟨t, ht, h3⟩ := h2
  exact ⟨s, t, hs, ht, h1, h3⟩

/-- The file never holds the streak of a run that is not confirmed. -/
theorem file_holds_confirmed_runs (hc : c.Contract) (h : (system c).Reachable s) : FileHoldsConfirmedRuns c s := by
  intro h1 h2 h3
  refine ((inv_reachable hc h).1.file h1 h2).imp_right fun h4 => ?_
  have := file_age h
  omega

/-- The file holds a streak while a run is held. -/
theorem file_holds_confirmed_runs_witness :
    (system traced).CanReach fun s => s.file.exist = true ∧ s.file.streak = 1 ∧ s.held.held = true ∧ s.streak = 2 :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostBusy true .gray true,
    .tick .hostIdle true .gray true, .tick .hostIdle true .gray true] (by decide +kernel)

/-- A flapping diagnosis rests on `--flap-window` confirmed runs in a row. -/
theorem flapping_is_proven (hc : c.Contract) (h : (system c).Reachable s) : FlappingIsProven c s :=
  (inv_reachable hc h).1.proven

/-- A flapping diagnosis is written, and the runs for it come from two lives of the daemon. -/
theorem flapping_is_proven_witness :
    (system contract).CanReach fun s => (⟨false, true⟩ : Report) ∈ s.written ∧ s.cur.exist = true :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostBusy true .gray true, .stop true, .start false,
    .tick .hostIdle true .gray true, .tick .hostBusy true .gray true] (by decide +kernel)

/-- Every idle-mode report was followed by a clean poll of an idle host. -/
theorem idle_reports_are_confirmed (hc : c.Contract) (h : (system c).Reachable s) : IdleReportsAreConfirmed s :=
  (system c).invariant (I := IdleReportsAreConfirmed) rfl (fun _ _ _ h hs => judged_step hc h hs) h

/-- An idle-mode report is written. -/
theorem idle_reports_are_confirmed_witness : (system traced).CanReach fun s => (⟨true, false⟩ : Report) ∈ s.written :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostIdle true .gray true, .tick .hostIdle true .gray true,
    .tick .hostIdle false .gray true] (by decide +kernel)

/-- The last run in a restored file is no older than `--flap-window` idle intervals. -/
theorem restored_is_recent (hc : c.Contract) (h : (system c).Reachable s) : RestoredIsRecent c s :=
  (inv_reachable hc h).1.restored

/-- A streak is restored after the daemon was down for a while. -/
theorem restored_is_recent_witness : (system traced).CanReach fun s => s.restored = some 2 ∧ s.streak = 1 :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostBusy true .gray true, .stop true, .down, .down,
    .start false] (by decide +kernel)

/-- If the daemon is never killed, no restart within one boot pulls a scheduled idle run forward. -/
theorem idle_cadence_kept (hc : c.Contract) (hk : c.crashes = false) (h : (system c).Reachable s) : IdleCadenceKept s :=
  (cadence_reachable hc hk h).early

/-- After a restart, the daemon waits for the rest of the interval although the run was held at the
end. -/
theorem idle_cadence_kept_witness : (system contract).CanReach fun s =>
    s.up = true ∧ s.restored ≠ none ∧ s.sinceIdle = 1 ∧ s.sinceRun = 1 :=
  canReach_of_run [.tick .hostIdle true .gray true, .tick .hostIdle false .gray true, .stop true, .down, .start false]
    (by decide +kernel)

/-- If polls succeed again and again, no report stays held for ever. -/
theorem held_is_settled (hc : c.Contract) (x : (system c).Execution) (h : PollsSucceed x) : HeldIsSettled x :=
  held_settled hc x h

/-- A run is held, and polls succeed for ever. -/
theorem held_is_settled_witness :
    ∃ x : (system traced).Execution, PollsSucceed x ∧ ∃ n, (x.state n).held.held = true ∧ (x.state n).held.age ≠ 0 := by
  let busy : Action := .tick .hostBusy false .clean true
  let path : List (system traced).Action := [busy, .tick .hostIdle true .gray true, .tick .hostIdle false .gray true]
  let cycle : List (system traced).Action := [.tick .hostIdle true .clean true, busy]
  have hc : Closes (path ++ (List.replicate 15 cycle).flatten) cycle := by decide +kernel
  refine ⟨lasso (path ++ (List.replicate 15 cycle).flatten) cycle, fun _ n => ?_, 3, by decide +kernel⟩
  exact lasso_often hc (by decide +kernel) (P := fun s t => CleanTick traced s t ∧ t ≠ s) 0
    ⟨⟨.hostIdle, true, .clean, by decide, by decide +kernel⟩, by decide +kernel⟩ n

end Hostping.IdleRun
