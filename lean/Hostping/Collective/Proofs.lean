import Hostping.Collective.Properties
import Hostping.Count

/-!
The inductive invariant behind the safety theorems. Read `Theorems.lean` for what is proved.
-/

namespace Hostping.Collective

variable {c : Config}

/-- The inductive invariant. -/
structure Inv (s : State c) : Prop where
  /-- The first barrier counts the warm streams. -/
  ready : s.ready = count fun i => (s.stream i).warm
  /-- The second one counts those that have written. -/
  primed : s.primed = count fun i => (s.stream i).primed
  /-- `done` counts those with all samples. -/
  done : s.done = count fun i => (s.stream i).sampled
  /-- Only a stream that never ran, or has just begun, is not warm. -/
  warm : ∀ i, (s.stream i).warm = false ↔ (s.stream i).pc = .notStarted ∨ (s.stream i).pc = .warming
  /-- A stream before its first write has not written. -/
  unprimed : ∀ i, (s.stream i).pc = .notStarted ∨ (s.stream i).pc = .warming ∨ (s.stream i).pc = .atReady ∨
    (s.stream i).pc = .priming → (s.stream i).primed = false
  /-- One after it has. -/
  wrote : ∀ i, (s.stream i).pc = .atPrimed ∨ Samples (s.stream i) ∨ (s.stream i).sampled = true →
    (s.stream i).primed = true
  /-- A stream that has all samples keeps writing, or ends. -/
  sampled : ∀ i, (s.stream i).sampled = true →
    (s.stream i).pc = .tail ∨ (s.stream i).pc = .tailWriting ∨ (s.stream i).pc = .failing ∨ (s.stream i).pc = .exited
  /-- No other one only keeps writing. -/
  tail : ∀ i, (s.stream i).pc = .tail ∨ (s.stream i).pc = .tailWriting → (s.stream i).sampled = true
  /-- See `WritesAfterWarmUp`. -/
  allWarm : WritesAfterWarmUp s
  /-- See `SamplesAfterPrimers`. -/
  allPrimed : ∀ i, Samples (s.stream i) ∨ (s.stream i).sampled = true → ∀ j, (s.stream j).primed = true
  /-- No stream leaves before all have their samples, unless the round has failed. -/
  left : ∀ i, (s.stream i).pc = .exited → s.failed = true ∨ ∀ j, (s.stream j).sampled = true
  /-- A block without the writes of the others has no successor. -/
  covered : ∀ i, (s.stream i).pc ≠ .failing → (s.stream i).pc ≠ .exited → (s.stream i).covered = true
  /-- The history of a stream with all samples. -/
  coveredAll : ∀ i, (s.stream i).sampled = true → (s.stream i).covered = true
  /-- The caller starts the threads in order. -/
  started : ∀ i, (s.stream i).pc = .notStarted ↔ s.spawned ≤ i.val
  /-- It starts no more than there are. -/
  spawned : s.spawned ≤ c.streams
  /-- If it cannot start one, the round has failed. -/
  spawnFailed : s.spawnFailed = true → s.failed = true

theorem inv_init : Inv ({} : State c) := by
  have h : ∀ n, count (n := n) (fun _ => false) = 0 := by
    intro n
    induction n with
    | zero => rfl
    | succ n ih => simpa [count, total] using ih
  constructor <;> simp [h, WritesAfterWarmUp, Samples]

theorem inv_spawn {s : State c} (h : Inv s) (hi : s.spawned < c.streams) (ok : Bool) : Inv (spawn s hi ok) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16⟩ := h
  cases ok with
  | false =>
    exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, fun _ _ => .inl rfl, h12, h13, h14, h15, fun _ => rfl⟩
  | true =>
    have hp := (h14 ⟨s.spawned, hi⟩).2 (Nat.le_refl _)
    have hv : ∀ j : Fin c.streams, j = ⟨s.spawned, hi⟩ ↔ j.val = s.spawned := fun j => Fin.ext_iff
    have e1 : ∀ j, ((spawn s hi true).stream j).warm = (s.stream j).warm := by
      intro j; simp only [spawn, State.goto, State.set]; grind
    have e2 : ∀ j, ((spawn s hi true).stream j).primed = (s.stream j).primed := by
      intro j; simp only [spawn, State.goto, State.set]; grind
    have e3 : ∀ j, ((spawn s hi true).stream j).sampled = (s.stream j).sampled := by
      intro j; simp only [spawn, State.goto, State.set]; grind
    refine ⟨by rw [count_congr e1]; exact h1, by rw [count_congr e2]; exact h2, by rw [count_congr e3]; exact h3,
      ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> clear h1 h2 h3 e1 e2 e3 <;>
      simp only [spawn, State.goto, State.set, WritesAfterWarmUp, Samples] at * <;> grind

/-- The barriers and `done` still count what they should. -/
theorem counts_advance {s : State c} (h : Inv s) (id : Fin c.streams) (writeOk : Bool) :
    (advance s id writeOk).ready = (count fun i => ((advance s id writeOk).stream i).warm) ∧
    (advance s id writeOk).primed = (count fun i => ((advance s id writeOk).stream i).primed) ∧
    (advance s id writeOk).done = count fun i => ((advance s id writeOk).stream i).sampled := by
  have h1 := h.ready; have h2 := h.primed; have h3 := h.done
  have hw := h.warm id; have hp := h.unprimed id; have hs := h.sampled id
  have key : ∀ f : Stream c → Bool, ∀ n m, n = (count fun i => f (s.stream i)) →
      (∀ j, j ≠ id → f ((advance s id writeOk).stream j) = f (s.stream j)) →
      (f ((advance s id writeOk).stream id) = f (s.stream id) ∧ m = n ∨
        f (s.stream id) = false ∧ f ((advance s id writeOk).stream id) = true ∧ m = n + 1) →
      m = count fun i => f ((advance s id writeOk).stream i) := by
    intro f n m hn hj hi
    rcases hi with ⟨hi, rfl⟩ | ⟨hi, ho, rfl⟩
    · rw [hn]; exact (count_congr fun j => if e : j = id then e ▸ hi else hj j e).symm
    · rw [hn]; exact (count_add_one id hj hi ho).symm
  refine ⟨key (·.warm) _ _ h1 ?_ ?_, key (·.primed) _ _ h2 ?_ ?_, key (·.sampled) _ _ h3 ?_ ?_⟩ <;>
    clear key h1 h2 h3 h <;> cases e : (s.stream id).pc <;> simp only [e] at hw hp hs <;>
    simp only [advance, e, State.goto, State.set, State.wrote] <;> grind

/-- What a stream that goes on knows of the others. -/
structure Known (s : State c) (id : Fin c.streams) : Prop where
  /-- After the first barrier. -/
  warm : (s.stream id).pc = .atReady → s.failed = true ∨ ∀ j, (s.stream j).warm = true
  /-- After the second one. -/
  primed : (s.stream id).pc = .atPrimed → s.failed = true ∨ ∀ j, (s.stream j).primed = true
  /-- At the end. -/
  done : s.done = c.streams → ∀ j, (s.stream j).sampled = true

theorem known (hc : c.Contract) {s : State c} (h : Inv s) (id : Fin c.streams) (hs : CanStep s id) : Known s id := by
  have k1 := hc.readyBarrier; have k2 := hc.primedBarrier
  constructor
  · intro hp
    simp only [CanStep, hp, Passes, k1] at hs
    rcases hs with h1 | h1 | h1
    · cases h1
    · exact .inr (count_eq.1 (h.ready ▸ h1))
    · exact .inl h1.2
  · intro hp
    simp only [CanStep, hp, Passes, k2] at hs
    rcases hs with h1 | h1 | h1
    · cases h1
    · exact .inr (count_eq.1 (h.primed ▸ h1))
    · exact .inl h1.2
  · intro h1; exact count_eq.1 (h.done ▸ h1)

-- 13 facts for each of the 13 places a stream can be at.
set_option maxHeartbeats 1000000 in
theorem inv_advance (hc : c.Contract) {s : State c} (h : Inv s) (id : Fin c.streams) (hs : CanStep s id)
    (writeOk : Bool) : Inv (advance s id writeOk) := by
  obtain ⟨g1, g2, g3⟩ := counts_advance h id writeOk
  obtain ⟨k1, k2, k3⟩ := known hc h id hs
  have hn : (s.stream id).pc ≠ .notStarted := by intro e; simp [CanStep, e] at hs
  clear hs
  obtain ⟨-, -, -, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16⟩ := h
  have k4 := hc.overlapCheck; have k5 := hc.tailLoad
  refine ⟨g1, g2, g3, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> clear g1 g2 g3 hc
  all_goals
    cases e : (s.stream id).pc <;> simp only [e] at hn k1 k2 <;>
    simp only [advance, e, State.goto, State.set, State.wrote, WritesAfterWarmUp, Samples] at h6 h9 h10 ⊢ <;> grind

theorem inv_step (hc : c.Contract) {s t : State c} {a : Action c} (h : Inv s) (hs : step c s a = some t) : Inv t := by
  cases a with
  | spawn ok =>
    simp only [step] at hs
    split at hs
    · rename_i hi
      split at hs
      · cases hs
      · cases hs; exact inv_spawn h hi ok
    · cases hs
  | stream id writeOk =>
    simp only [step] at hs
    split at hs
    · rename_i hi; cases hs; exact inv_advance hc h id hi writeOk
    · cases hs

theorem inv_reachable (hc : c.Contract) {s : State c} (h : (system c).Reachable s) : Inv s :=
  (system c).invariant (I := Inv) inv_init (fun _ _ _ h hs => inv_step hc h hs) h

/-- While a stream samples, a stream that left means that the round has failed. -/
theorem Inv.loadWhileSampling {s : State c} (h : Inv s) : LoadWhileSampling s := by
  intro i hi j hj
  rcases h.left j hj with h1 | h1
  · exact h1
  · have := h.sampled i (h1 i)
    unfold Samples at hi; grind

theorem Inv.validRoundOverlaps {s : State c} (h : Inv s) : ValidRoundOverlaps s := by
  intro ⟨⟨h1, h2⟩, h3⟩ i
  have h4 : s.spawned = c.streams := h1.resolve_right fun h1 => by simp [h.spawnFailed h1] at h3
  have h5 := (h.left i (h2 i (by omega))).resolve_left (by simp [h3]) i
  exact ⟨h5, h.coveredAll i h5⟩

end Hostping.Collective
