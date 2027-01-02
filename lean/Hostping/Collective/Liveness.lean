import Hostping.Collective.Proofs

/-!
Why a round ends. Read `Theorems.lean` for what is proved.

Every step brings the round closer to its end (`measure`), except the writes that a stream makes for
the others once it has all its samples. So if the round did not end, from some moment on only such
writes would take place. But then another thread could take a step all the time, and fairness says
that it does.
-/

namespace Hostping.Collective

open TransitionSystem

variable {c : Config}

/-! ## The measure -/

/-- What a stream that is done waits for. -/
def Over (s : State c) : Prop := s.done = c.streams ∨ s.failed = true

instance (s : State c) : Decidable (Over s) := by unfold Over; infer_instance

variable (c) in
/-- The writes of a block. It has one at least. -/
def size (b : Nat) : Nat := max (c.writes b) 1

variable (c) in
/-- The steps of all blocks before `b`, and some more. -/
def before : Nat → Nat
  | 0 => 0
  | b + 1 => before b + (2 * size c b + 4)

theorem before_mono {a b : Nat} (h : a ≤ b) : before c a ≤ before c b := by
  induction h with
  | refl => exact Nat.le_refl _
  | step _ ih => exact Nat.le_trans ih (Nat.le_add_right _ _)

/-- How far a stream is from its end, at most. -/
def rank (s : State c) (w : Stream c) : Nat :=
  let u := before c c.blocks
  let rest := 10 + (u - before c (w.block + 1))
  match w.pc with
  | .notStarted => u + 15
  | .warming => u + 14
  | .atReady => u + 13
  | .priming => u + 12
  | .atPrimed => u + 11
  | .snapshot => rest + (2 * size c w.block + 4)
  | .sampling => rest + (2 * (size c w.block - w.writes) + 3)
  | .writing => rest + (2 * (size c w.block - w.writes) + 2)
  | .checking => rest + 3
  | .tail => if Over s then 1 else 3
  | .tailWriting => if Over s then 2 else 3
  | .failing => 1
  | .exited => 0

/-- How far the round is from its end, at most. -/
def measure (s : State c) : Nat :=
  total c.streams (fun i => rank s (s.stream i)) + if s.spawnFailed then 0 else 1

/-- Where the counters of a stream are. -/
structure Bounded (w : Stream c) : Prop where
  /-- No stream is past the last block. -/
  block : w.block < c.blocks
  /-- It begins with the first one. -/
  first : w.pc = .notStarted ∨ w.pc = .warming ∨ w.pc = .atReady ∨ w.pc = .priming ∨ w.pc = .atPrimed → w.block = 0
  /-- There is a write left. -/
  writes : w.pc = .sampling ∨ w.pc = .writing → w.writes < size c w.block

theorem bounded_step {s t : State c} {a : Action c} (h0 : Inv s) (h : ∀ i, Bounded (s.stream i)) (hs : step c s a = some t) :
    ∀ i, Bounded (t.stream i) := by
  intro i
  obtain ⟨h1, h2, h3⟩ := h i
  cases a with
  | spawn ok =>
    simp only [step] at hs
    split at hs
    · rename_i hi
      split at hs
      · cases hs
      · cases hs
        cases ok
        · exact ⟨h1, h2, h3⟩
        · have hp := (h0.started ⟨s.spawned, hi⟩).2 (Nat.le_refl _)
          constructor <;> simp only [spawn, State.goto, State.set] <;> grind
    · cases hs
  | stream id writeOk =>
    simp only [step] at hs
    split at hs
    · cases hs
      cases e : (s.stream id).pc <;> constructor <;>
        simp only [advance, e, State.goto, State.set, State.wrote, size] at h1 h2 h3 ⊢ <;> grind
    · cases hs

/-- A write for the others. -/
def TailStep (s t : State c) : Prop :=
  ¬ Over s ∧ (∃ id, (s.stream id).pc = .tail ∨ (s.stream id).pc = .tailWriting) ∧
  t.failed = s.failed ∧ t.done = s.done ∧ t.ready = s.ready ∧ t.primed = s.primed ∧ t.spawned = s.spawned ∧
  t.spawnFailed = s.spawnFailed ∧
  ∀ i, (t.stream i).pc = (s.stream i).pc ∨
    (s.stream i).pc = .tail ∧ (t.stream i).pc = .tailWriting ∨ (s.stream i).pc = .tailWriting ∧ (t.stream i).pc = .tail

/-- A round that is over stays so. -/
theorem over_advance {s : State c} (h : Inv s) (id : Fin c.streams) (writeOk : Bool) (ho : Over s) :
    Over (advance s id writeOk) := by
  have hd : s.done = c.streams → (s.stream id).pc ≠ .checking := by
    intro h1 h2
    have h3 := count_eq.1 (h.done ▸ h1) id
    have := h.sampled id h3
    grind
  unfold Over at *
  cases e : (s.stream id).pc <;> simp only [advance, e, State.goto, State.set, State.wrote] <;> grind

/-- Other streams get no further from their end. -/
theorem rank_mono {s t : State c} (h : Over s → Over t) {v w : Stream c} (h1 : w.pc = v.pc) (h2 : w.block = v.block)
    (h3 : w.writes = v.writes) : rank t w ≤ rank s v := by
  simp only [rank, h1, h2, h3]
  cases v.pc <;> simp only [Nat.le_refl] <;> grind

theorem advance_others (s : State c) (id j : Fin c.streams) (hj : j ≠ id) (writeOk : Bool) :
    ((advance s id writeOk).stream j).pc = (s.stream j).pc ∧
    ((advance s id writeOk).stream j).block = (s.stream j).block ∧
    ((advance s id writeOk).stream j).writes = (s.stream j).writes := by
  cases e : (s.stream id).pc <;> simp only [advance, e, State.goto, State.set, State.wrote] <;> grind

/-- The stream that takes a step gets closer to its end, or writes for the others. -/
theorem advance_rank (hc : c.Contract) {s : State c} (id : Fin c.streams) (hb : Bounded (s.stream id))
    (hs : CanStep s id) (writeOk : Bool) :
    let t := advance s id writeOk
    rank t (t.stream id) < rank s (s.stream id) ∨
      (TailStep s t ∧ ((s.stream id).pc = .tail ∨ (s.stream id).pc = .tailWriting)) ∧
        rank t (t.stream id) ≤ rank s (s.stream id) := by
  obtain ⟨b1, b2, b3⟩ := hb
  have k1 := hc.tailSeesFailure
  have hu := before_mono (c := c) (a := (s.stream id).block + 1) (b := c.blocks) b1
  have h0 : before c (0 + 1) = 2 * size c 0 + 4 := by simp [before]
  have h1 : before c ((s.stream id).block + 1 + 1) = before c ((s.stream id).block + 1) + (2 * size c ((s.stream id).block + 1) + 4) := rfl
  have hv := before_mono (c := c) (a := (s.stream id).block + 1 + 1) (b := c.blocks)
  dsimp only
  cases e : (s.stream id).pc
  case notStarted => simp [CanStep, e] at hs
  case exited => simp [CanStep, e] at hs
  case tail =>
    by_cases ho : Over s
    · left
      have : s.done = c.streams ∨ c.tailSeesFailure = true ∧ s.failed = true := by unfold Over at ho; grind
      simp [advance, e, State.goto, State.set, rank, this, ho]
    · right
      have : ¬ (s.done = c.streams ∨ c.tailSeesFailure = true ∧ s.failed = true) := by unfold Over at ho; grind
      refine ⟨⟨⟨ho, ⟨id, .inl e⟩, ?_⟩, .inl rfl⟩, ?_⟩
      · simp only [advance, e, State.goto, State.set, this]; grind
      · simp only [advance, e, State.goto, State.set, this, rank]; unfold Over at *; grind
  case tailWriting =>
    cases writeOk
    · left; simp only [advance, e, State.goto, State.set, rank]; grind
    · by_cases ho : Over s
      · left; simp only [advance, e, State.goto, State.set, State.wrote, rank]; unfold Over at *; grind
      · right
        refine ⟨⟨⟨ho, ⟨id, .inr e⟩, ?_⟩, .inr rfl⟩, ?_⟩
        · simp only [advance, e, State.goto, State.set, State.wrote]; grind
        · simp only [advance, e, State.goto, State.set, State.wrote, rank]; unfold Over at *; grind
  all_goals
    left
    clear hs
    simp only [e] at b2 b3
    simp only [advance, e, State.goto, State.set, State.wrote, rank, size] at *
    grind

/-! ## Progress -/

/-- A stream whose next step brings the round closer to its end. -/
def Useful (s : State c) (i : Fin c.streams) : Prop :=
  CanStep s i ∧ ((s.stream i).pc = .tail ∨ (s.stream i).pc = .tailWriting → Over s)

theorem measure_step (hc : c.Contract) {s t : State c} {a : Action c} (h : Inv s) (hb : ∀ i, Bounded (s.stream i))
    (hs : step c s a = some t) : measure t < measure s ∨
      (TailStep s t ∧ ∀ i, Useful s i → ∀ ok, a ≠ .stream i ok) ∧ measure t ≤ measure s := by
  cases a with
  | spawn ok =>
    left
    simp only [step] at hs
    split at hs
    · rename_i hi
      split at hs
      · cases hs
      · rename_i hf
        cases hs
        cases ok with
        | false =>
          have h1 : ∀ i, rank (spawn s hi false) ((spawn s hi false).stream i) ≤ rank s (s.stream i) :=
            fun i => rank_mono (fun _ => .inr rfl) rfl rfl rfl
          have := total_le h1
          simp only [measure, show (spawn s hi false).spawnFailed = true from rfl, hf]
          simp; omega
        | true =>
          have hp := (h.started ⟨s.spawned, hi⟩).2 (Nat.le_refl _)
          have h1 : rank (spawn s hi true) ((spawn s hi true).stream ⟨s.spawned, hi⟩) < rank s (s.stream ⟨s.spawned, hi⟩) := by
            simp [spawn, State.goto, State.set, rank, hp]
          have h2 : ∀ i, rank (spawn s hi true) ((spawn s hi true).stream i) ≤ rank s (s.stream i) := by
            intro i
            by_cases hi' : i = ⟨s.spawned, hi⟩
            · exact hi' ▸ Nat.le_of_lt h1
            · exact rank_mono (fun h => h) (by simp [spawn, State.goto, State.set, hi'])
                (by simp [spawn, State.goto, State.set, hi']) (by simp [spawn, State.goto, State.set, hi'])
          have := total_lt h2 _ h1
          simp only [measure, show (spawn s hi true).spawnFailed = s.spawnFailed from rfl]
          omega
    · cases hs
  | stream id writeOk =>
    simp only [step] at hs
    split at hs
    · rename_i hi
      cases hs
      have h1 : ∀ j, j ≠ id → rank (advance s id writeOk) ((advance s id writeOk).stream j) ≤ rank s (s.stream j) :=
        fun j hj => have ⟨e1, e2, e3⟩ := advance_others s id j hj writeOk
          rank_mono (over_advance h id writeOk) e1 e2 e3
      have h2 : (advance s id writeOk).spawnFailed = s.spawnFailed := by
        cases e : (s.stream id).pc <;> simp only [advance, e, State.goto, State.set, State.wrote] <;> grind
      have h3 := advance_rank hc id (hb id) hi writeOk
      dsimp only at h3
      have h4 : ∀ j, rank (advance s id writeOk) ((advance s id writeOk).stream j) ≤ rank s (s.stream j) := by
        intro j
        by_cases hj : j = id
        · subst hj; omega
        · exact h1 j hj
      simp only [measure, h2]
      rcases h3 with h3 | ⟨⟨h3, h5⟩, -⟩
      · left; have := total_lt h4 id h3; omega
      · right
        refine ⟨⟨h3, fun i hu ok e => ?_⟩, by have := total_le h4; omega⟩
        cases e
        exact h3.1 (hu.2 h5)
    · cases hs

/-- There is no deadlock: if the round is not over, the caller can start a thread, or some stream is
useful. -/
theorem progress (hc : c.Contract) {s : State c} (h : Inv s) (hj : ¬ Joined s) :
    (s.spawned < c.streams ∧ s.spawnFailed = false) ∨ ∃ i, Useful s i := by
  apply Classical.byContradiction
  intro hno
  have h1 : ¬ (s.spawned < c.streams ∧ s.spawnFailed = false) := fun h => hno (.inl h)
  have h2 : ∀ i, ¬ Useful s i := fun i h => hno (.inr ⟨i, h⟩)
  have k := hc.waitsSeeFailure
  have h3 : s.spawned = c.streams ∨ s.spawnFailed = true := by
    have := h.spawned
    cases hf : s.spawnFailed
    · left; simp only [hf, and_true] at h1; omega
    · exact .inr rfl
  obtain ⟨i, hi, he⟩ : ∃ i : Fin c.streams, i.val < s.spawned ∧ (s.stream i).pc ≠ .exited := by
    apply Classical.byContradiction
    intro hn
    exact hj ⟨h3, fun i hi => Classical.byContradiction fun he => hn ⟨i, hi, he⟩⟩
  have hns : ∀ i : Fin c.streams, i.val < s.spawned → (s.stream i).pc ≠ .notStarted :=
    fun i hi e => by have := (h.started i).1 e; omega
  -- Where a stream is that is not useful.
  have h4 : ∀ i : Fin c.streams, i.val < s.spawned → (s.stream i).pc = .exited ∨
      (s.stream i).pc = .atReady ∧ s.failed = false ∧ s.ready ≠ c.streams ∨
      (s.stream i).pc = .atPrimed ∧ s.failed = false ∧ s.primed ≠ c.streams ∨
      ((s.stream i).pc = .tail ∨ (s.stream i).pc = .tailWriting) ∧ ¬ Over s := by
    intro i hi
    have h5 := h2 i
    have h6 := hns i hi
    unfold Useful CanStep Passes at h5
    cases e : (s.stream i).pc <;> simp [e, k] at h5 h6 ⊢ <;> grind
  have hf : s.failed = false := by
    have := h4 i hi
    unfold Over at this
    grind
  have hs : s.spawned = c.streams := h3.resolve_right fun h7 => by simp [h.spawnFailed h7] at hf
  replace h4 := fun i : Fin c.streams => h4 i (by omega)
  -- All are warm, so none waits at the first barrier, and so on.
  have w1 : s.ready = c.streams := by
    rw [h.ready, count_eq]
    intro j
    have := h.warm j; have := h4 j
    cases hw : (s.stream j).warm <;> grind
  have hx : ∀ j, (s.stream j).pc = .exited → Over s := fun j hj =>
    .inl (by rw [h.done, count_eq]; exact (h.left j hj).resolve_left (by simp [hf]))
  have w2 : s.primed = c.streams := by
    rw [h.primed, count_eq]
    intro j
    have h5 := h.wrote j; have h6 := h.tail j; have h7 := h4 j
    rcases h7 with h7 | h7 | h7 | h7
    · rcases h.left j h7 with h8 | h8
      · simp [hf] at h8
      · exact h5 (.inr (.inr (h8 j)))
    · exact absurd w1 h7.2.2
    · exact h5 (.inl h7.1)
    · exact h5 (.inr (.inr (h6 h7.1)))
  have w3 : Over s := by
    left
    rw [h.done, count_eq]
    intro j
    have h6 := h.tail j; have h7 := h4 j
    rcases h7 with h7 | h7 | h7 | h7
    · rcases h.left j h7 with h8 | h8
      · simp [hf] at h8
      · exact h8 j
    · exact absurd w1 h7.2.2
    · exact absurd w2 h7.2.2
    · exact h6 h7.1
  have h7 := h4 i
  grind

/-- What a write for the others leaves as it is. -/
theorem useful_frame {s t : State c} (h : TailStep s t) {i : Fin c.streams} (hi : Useful s i) : Useful t i := by
  obtain ⟨h1, -, h2, h3, h4, h5, -, -, h6⟩ := h
  have h7 := h6 i
  obtain ⟨h8, h9⟩ := hi
  have h10 : (t.stream i).pc = (s.stream i).pc := by grind
  refine ⟨?_, by grind⟩
  unfold CanStep Passes at *
  rw [h10, h2, h4, h5]; exact h8

/-! ## The end -/

theorem bounded_reachable (hc : c.Contract) (h0 : 0 < c.blocks) {s : State c} (h : (system c).Reachable s) :
    ∀ i, Bounded (s.stream i) :=
  ((system c).invariant (I := fun s => (∀ i, Bounded (s.stream i)) ∧ Inv s)
    ⟨fun _ => ⟨h0, fun _ => rfl, by simp⟩, inv_init⟩
    (fun _ _ _ h hs => ⟨bounded_step h.2 h.1 hs, inv_step hc h.2 hs⟩) h).1

/-- A number that never grows stays the same from some moment on. -/
theorem settles {f : Nat → Nat} (h : ∀ n, f (n + 1) ≤ f n) : ∃ n, ∀ m, n ≤ m → f m = f n := by
  suffices ∀ k n, f n ≤ k → ∃ n, ∀ m, n ≤ m → f m = f n from this (f 0) 0 (Nat.le_refl _)
  have mono : ∀ n d, f (n + d) ≤ f n := by
    intro n d
    induction d with
    | zero => exact Nat.le_refl _
    | succ d ih => exact Nat.le_trans (h _) ih
  intro k
  induction k with
  | zero => exact fun n hn => ⟨n, fun m hm => by have := mono n (m - n); rw [Nat.add_sub_cancel' hm] at this; omega⟩
  | succ k ih =>
    intro n hn
    by_cases hx : ∃ m, n ≤ m ∧ f m < f n
    · obtain ⟨m, -, h1⟩ := hx
      exact ih m (by omega)
    · refine ⟨n, fun m hm => ?_⟩
      have := mono n (m - n); rw [Nat.add_sub_cancel' hm] at this
      have : ¬ f m < f n := fun h1 => hx ⟨m, hm, h1⟩
      omega

theorem round_ends (hc : c.Contract) (h0 : 0 < c.blocks) (x : (system c).Execution) (hf : Scheduled x) : Ends x := by
  apply Classical.byContradiction
  intro hno
  have hj : ∀ n, ¬ Joined (x.state n) := fun n h => hno ⟨n, h⟩
  have hi : ∀ n, Inv (x.state n) := fun n => inv_reachable hc (x.reachable n)
  have hb : ∀ n i, Bounded ((x.state n).stream i) := fun n => bounded_reachable hc h0 (x.reachable n)
  have hm : ∀ n, measure (x.state (n + 1)) ≤ measure (x.state n) := by
    intro n
    rcases x.steps n with h | ⟨a, h⟩
    · rw [h]; exact Nat.le_refl _
    · rcases measure_step hc (hi n) (hb n) h with h | h
      · exact Nat.le_of_lt h
      · exact h.2
  obtain ⟨n, hn⟩ := settles (f := fun n => measure (x.state n)) hm
  -- From `n` on, there are only writes for the others.
  have ht : ∀ m, n ≤ m → x.state (m + 1) = x.state m ∨ TailStep (x.state m) (x.state (m + 1)) := by
    intro m hm
    rcases x.steps m with h | ⟨a, h⟩
    · exact .inl h
    · rcases measure_step hc (hi m) (hb m) h with h | h
      · have := hn m hm; have := hn (m + 1) (by omega); omega
      · exact .inr h.1.1
  rcases progress hc (hi n) (hj n) with hs | ⟨i, hu⟩
  · -- The caller could start a thread for ever.
    have hs : ∀ m, n ≤ m → (x.state m).spawned < c.streams ∧ (x.state m).spawnFailed = false := by
      intro m hm
      induction hm with
      | refl => exact hs
      | step hm ih =>
        rcases ht _ hm with h | ⟨-, -, -, -, -, -, h1, h2, -⟩
        · simp only [Nat.succ_eq_add_one, h]; exact ih
        · simp only [Nat.succ_eq_add_one, h1, h2]; exact ih
    obtain ⟨m, hm, -, h1⟩ := hf.1 n fun m hm => by
      obtain ⟨h1, h2⟩ := hs m hm
      have h3 : step c (x.state m) (.spawn false) = some (spawn (x.state m) h1 false) := by simp [step, h1, h2]
      refine ⟨_, ⟨.spawn false, h3⟩, fun e => ?_⟩
      have := congrArg State.spawnFailed e
      simp [spawn, h2] at this
    obtain ⟨-, ⟨id, h2⟩, -⟩ := (ht m hm).resolve_left h1
    have h3 := (hi m).tail id h2
    have h4 := (hi m).allWarm id (.inl ((hi m).wrote id (.inr (.inr h3)))) ⟨(x.state m).spawned, (hs m hm).1⟩
    have h5 := ((hi m).started ⟨(x.state m).spawned, (hs m hm).1⟩).2 (Nat.le_refl _)
    have h6 := ((hi m).warm _).2 (.inl h5)
    simp [h4] at h6
  · -- A useful stream could take a step for ever.
    have hu : ∀ m, n ≤ m → Useful (x.state m) i := by
      intro m hm
      induction hm with
      | refl => exact hu
      | step hm ih =>
        rcases ht _ hm with h | h
        · simp only [Nat.succ_eq_add_one, h]; exact ih
        · exact useful_frame h ih
    have hr : ∀ {m t}, n ≤ m → StreamStep c i (x.state m) t → measure t < measure (x.state m) := by
      intro m t hm ⟨ok, h⟩
      rcases measure_step hc (hi m) (hb m) (a := .stream i ok) h with h1 | ⟨⟨-, h1⟩, -⟩
      · exact h1
      · exact absurd rfl (h1 i (hu m hm) ok)
    obtain ⟨m, hm, h1, -⟩ := hf.2 i n fun m hm => by
      have h3 : step c (x.state m) (.stream i true) = some (advance (x.state m) i true) := by
        simp [step, (hu m hm).1]
      have h4 := hr hm ⟨_, h3⟩
      exact ⟨_, ⟨true, h3⟩, fun e => by rw [e] at h4; omega⟩
    have := hr hm h1
    have := hn m hm; have := hn (m + 1) (by omega); omega

end Hostping.Collective
