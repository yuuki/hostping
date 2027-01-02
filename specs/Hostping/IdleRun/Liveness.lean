import Hostping.IdleRun.Safety

/-! # A held report is settled in the end, for every window and interval -/

namespace Hostping.IdleRun

open Lts

variable {c : Config}

/-- A clean tick settles a held report, or is the baseline that lets the next one do so. -/
theorem clean_tick (hc : c.Contract) {s : State} (h : s.held.held = true) {p : Poll} (ok : p ≠ .pollFails)
    (alarm : Bool) (r : Reading) (saveOk : Bool) :
    let t := judgedTick c s p alarm r saveOk
    (t.held.held = false ∨ t.held.age = 0) ∨
      (s.rebaseline = true ∧ t.rebaseline = false ∧ t.held.held = true ∧ t.up = s.up) := by
  have hs := hc.2.2.1
  have run : ∀ o t i, o.held.held = false →
      (engineRun c o t i r saveOk).held.held = false ∨ (engineRun c o t i r saveOk).held.age = 0 := by
    intro o t i h
    unfold engineRun
    cases t <;> cases r <;> cases i <;> simp [save, h] <;> repeat' split
    all_goals simp [h]
  simp only [judgedTick, tick, ok, ite_false]
  have ro : (older c s).rebaseline = s.rebaseline := rfl
  have ho : (older c s).held.held = true := by unfold older; simp [h]
  have uo : (older c s).up = s.up := rfl
  split
  · rename_i rb
    right
    have e : settle c (older c s) p saveOk = older c s := by unfold settle; simp [hs, rb]
    simp only [e]
    exact ⟨rb, trivial, ho, rfl⟩
  · rename_i rb
    have cl := settle_cleared (c := c) (s := older c s) (by simpa using rb) p saveOk
    left
    split
    · exact run _ _ _ cl
    · split
      · exact run _ _ _ cl
      · exact .inl cl

/-- **Liveness.** A held report does not wait for ever. -/
theorem heldIsSettled (hc : c.Contract) : HeldIsSettled c := by
  intro b polls n hn
  refine Classical.byContradiction fun no => ?_
  have never : ∀ i, n ≤ i → (b.state i).held.held = true ∧ (b.state i).held.age ≠ 0 := by
    intro i hi
    refine ⟨?_, fun h => no ⟨i, hi, .inr h⟩⟩
    cases h : (b.state i).held.held
    · exact absurd ⟨i, hi, .inl (by simp [h])⟩ no
    · rfl
  have up : ∀ i, n ≤ i → (b.state i).up = true := fun i hi =>
    (invariant hc _ (b.reachable i)).heldUp (never i hi).1
  -- The report stays held, so the daemon is up and clean ticks come again and again.
  have often := polls fun m => ⟨max n m, by omega,
    .tick .hostIdle false .clean true, by simp [CleanTick], by simp [next, up (max n m) (by omega)]⟩
  -- After a baseline no poll makes another one without a run.
  have stays : ∀ i, n ≤ i → (b.state i).rebaseline = false → (b.state (i + 1)).rebaseline = false := by
    intro i hi rb
    rcases b.step_cases i with ⟨_, h⟩ | ⟨a, l, h⟩
    · rw [h]; exact rb
    · have hu := up i hi
      have hu' := up (i + 1) (by omega)
      have nv := never (i + 1) (by omega)
      cases a with
      | tick p alarm r ok =>
        by_cases pf : p = .pollFails
        · subst pf
          simp only [next] at h; split at h
          · simp only [Option.some.injEq] at h; rw [← h]; exact rb
          · simp at h
        · simp only [next] at h; split at h
          · simp only [Option.some.injEq] at h
            rcases clean_tick hc (never i hi).1 pf alarm r ok with x | ⟨x, _⟩
            · rw [h] at x; rcases x with x | x
              · simp [x] at nv
              · exact absurd x nv.2
            · simp [rb] at x
          · simp at h
      | stop ok =>
        simp only [next] at h; split at h
        · simp only [Option.some.injEq] at h; rw [← h] at hu'; simp [stop, ended] at hu'
        · simp at h
      | crash =>
        simp only [next] at h; split at h
        · simp only [Option.some.injEq] at h; rw [← h] at hu'; simp [crash, ended] at hu'
        · simp at h
      | start _ => simp [next, hu] at h
      | stayDown => simp [next, hu] at h
  have clean : ∀ i, n ≤ i → b.Takes CleanTick i →
      (b.state i).rebaseline = true ∧ (b.state (i + 1)).rebaseline = false := by
    intro i hi ⟨a, l, k⟩
    rcases b.step_cases i with ⟨l', _⟩ | ⟨a', l', h⟩
    · rw [l] at l'; cases l'
    · rw [l] at l'; cases l'
      cases a with
      | tick p alarm r ok =>
        simp only [next] at h; split at h
        · simp only [Option.some.injEq] at h
          have nv := never (i + 1) (by omega)
          rcases clean_tick hc (never i hi).1 k alarm r ok with x | ⟨x, y, _⟩
          · rw [h] at x; rcases x with x | x
            · simp [x] at nv
            · exact absurd x nv.2
          · exact ⟨x, h ▸ y⟩
        · simp at h
      | _ => exact k.elim
  obtain ⟨i, hi, ti⟩ := often n
  obtain ⟨j, hj, tj⟩ := often (i + 1)
  have all : ∀ k, (b.state (i + 1 + k)).rebaseline = false := by
    intro k
    induction k with
    | zero => exact (clean i hi ti).2
    | succ k ih => exact stays (i + 1 + k) (by omega) ih
  have := all (j - (i + 1))
  rw [show i + 1 + (j - (i + 1)) = j by omega, (clean j (by omega) tj).1] at this
  cases this

end Hostping.IdleRun
