import Hostping.LtsProofs
import Hostping.CollectiveRound.Properties

/-! # Safety of a round of the collective stress

For any number of streams, blocks and writes. -/

namespace Hostping.CollectiveRound

theorem samples_iff (w : Stream) : w.samples = true ↔
    w.pc = .snapshot ∨ w.pc = .sampling ∨ w.pc = .writing ∨ w.pc = .checking ∨
    w.pc = .finishing := by simp [Stream.samples]

/-- What the state of one stream says about the counters. `n` is the number of streams. -/
structure Local (c : Config) (s : State) (w : Stream) : Prop where
  warm : w.warm = true ↔ w.pc ≠ .notStarted ∧ w.pc ≠ .warming
  /-- A stream that has written, or is about to, passed the first barrier. -/
  passedReady : w.primed = true ∨ w.pc = .priming → s.ready = c.streams
  notPrimed : w.pc = .notStarted ∨ w.pc = .warming ∨ w.pc = .atReady ∨ w.pc = .priming → w.primed = false
  primed : w.pc = .atPrimed ∨ w.samples = true ∨ w.pc = .tail ∨ w.pc = .tailWriting ∨ w.sampled = true →
    w.primed = true
  passedPrimed : w.samples = true ∨ w.sampled = true → s.primed = c.streams
  notSampled : w.samples = true ∨ w.pc = .atPrimed ∨ w.primed = false → w.sampled = false
  sampled : w.pc = .tail ∨ w.pc = .tailWriting → w.sampled = true
  exited : w.pc = .exited → s.failed = true ∨ s.done = c.streams
  covered : w.covered = false → w.pc = .failing ∨ s.failed = true
  block : w.sampled = false → w.pc ≠ .failing → w.pc ≠ .exited → w.block < c.blocks
  writes : w.pc = .sampling ∨ w.pc = .writing → w.writes < c.writes
  peer : w.pc = .snapshot ∨ w.pc = .checking → w.peer < c.streams

/-- The inductive invariant. -/
structure Inv (c : Config) (s : State) : Prop where
  length : s.streams.length = c.streams
  spawned : s.spawned ≤ c.streams
  started : ∀ i w, s.streams[i]? = some w → (w.pc = .notStarted ↔ s.spawned ≤ i)
  ready : s.ready = s.streams.countP (·.warm)
  primed : s.primed = s.streams.countP (·.primed)
  done : s.done = s.streams.countP (·.sampled)
  spawnFailed : s.spawnFailed = true → s.failed = true
  each : ∀ w ∈ s.streams, Local c s w

theorem countP_set {l : List Stream} {id : Nat} {w : Stream} (h : l[id]? = some w) (p : Stream → Bool) (v : Stream) :
    (l.set id v).countP p + (if p w then 1 else 0) = l.countP p + (if p v then 1 else 0) := by
  induction l generalizing id with
  | nil => simp at h
  | cons x xs ih =>
    cases id with
    | zero => simp at h; subst h; simp [List.countP_cons]; omega
    | succ id =>
      simp only [List.getElem?_cons_succ] at h
      have := ih h
      simp only [List.set_cons_succ, List.countP_cons]; omega

/-- Everyone has `p` when the count says so. -/
theorem all_of_count {c : Config} {s : State} (i : Inv c s) {p : Stream → Bool}
    (h : s.streams.countP p = c.streams) : ∀ w ∈ s.streams, p w = true := by
  rw [← i.length] at h; exact List.countP_eq_length.mp h

/-- One stream goes from `w` to `v`, and the counters follow. -/
theorem Inv.update {c : Config} {s t : State} (i : Inv c s) {id : Nat} {w v : Stream}
    (h : s.streams[id]? = some w) (str : t.streams = s.streams.set id v)
    (sp : t.spawned = s.spawned) (sf : t.spawnFailed = s.spawnFailed)
    (pcs : w.pc ≠ .notStarted) (pcv : v.pc ≠ .notStarted)
    (ready : t.ready + (if w.warm then 1 else 0) = s.ready + (if v.warm then 1 else 0))
    (primed : t.primed + (if w.primed then 1 else 0) = s.primed + (if v.primed then 1 else 0))
    (done : t.done + (if w.sampled then 1 else 0) = s.done + (if v.sampled then 1 else 0))
    (mr : w.warm = true → v.warm = true) (mp : w.primed = true → v.primed = true)
    (ms : w.sampled = true → v.sampled = true)
    (failed : s.failed = true → t.failed = true)
    (new : t.ready ≤ c.streams → t.primed ≤ c.streams → t.done ≤ c.streams →
      (t.ready = c.streams → ∀ u ∈ t.streams, u.warm = true) →
      (t.primed = c.streams → ∀ u ∈ t.streams, u.primed = true) →
      (t.done = c.streams → ∀ u ∈ t.streams, u.sampled = true) → Local c t v) : Inv c t := by
  have len : t.streams.length = c.streams := by rw [str, List.length_set, i.length]
  have cr := countP_set h (·.warm) v
  have cp := countP_set h (·.primed) v
  have cd := countP_set h (·.sampled) v
  have er : t.ready = t.streams.countP (·.warm) := by rw [str]; have := i.ready; omega
  have ep : t.primed = t.streams.countP (·.primed) := by rw [str]; have := i.primed; omega
  have ed : t.done = t.streams.countP (·.sampled) := by rw [str]; have := i.done; omega
  have lr : t.ready ≤ c.streams := by rw [er, ← len]; exact List.countP_le_length
  have lp : t.primed ≤ c.streams := by rw [ep, ← len]; exact List.countP_le_length
  have ld : t.done ≤ c.streams := by rw [ed, ← len]; exact List.countP_le_length
  have gr : s.ready ≤ t.ready := by split at ready <;> split at ready <;> simp_all <;> omega
  have gp : s.primed ≤ t.primed := by split at primed <;> split at primed <;> simp_all <;> omega
  have gd : s.done ≤ t.done := by split at done <;> split at done <;> simp_all <;> omega
  have nv := new lr lp ld
    (fun e => List.countP_eq_length.mp (by rw [← er, e, len]))
    (fun e => List.countP_eq_length.mp (by rw [← ep, e, len]))
    (fun e => List.countP_eq_length.mp (by rw [← ed, e, len]))
  refine ⟨len, sp ▸ i.spawned, ?_, er, ep, ed, fun h => failed (i.spawnFailed (sf ▸ h)), ?_⟩
  · intro j u hu
    rw [str, List.getElem?_set] at hu
    rw [sp]
    split at hu
    · rename_i e; subst e
      split at hu
      · simp only [Option.some.injEq] at hu; subst hu
        have := i.started id w h
        constructor
        · intro x; exact absurd x pcv
        · intro x; exact absurd (this.mpr x) pcs
      · simp at hu
    · exact i.started j u hu
  · intro u hu
    rw [str] at hu
    rcases List.mem_or_eq_of_mem_set hu with hu | rfl
    · obtain ⟨l1, l2, l3, l4, l5, l6, l7, l8, l9, l10, l11, l12⟩ := i.each u hu
      exact ⟨l1, fun x => by have := l2 x; omega, l3, l4, fun x => by have := l5 x; omega, l6, l7,
        fun x => (l8 x).imp failed (fun _ => by omega), fun x => (l9 x).imp (fun y => y) failed, l10, l11, l12⟩
    · exact nv

set_option maxHeartbeats 2000000 in
theorem Inv.advance {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) {id : Nat} {w : Stream}
    (h : s.streams[id]? = some w) (can : canStep c s w = true) (ok : Bool) :
    Inv c (advance c s id w ok) := by
  have l := i.each w (List.mem_of_getElem? h)
  have ns : w.pc ≠ .notStarted := by intro e; simp [canStep, e] at can
  obtain ⟨l1, l2, l3, l4, l5, l6, l7, l8, l9, l10, l11, l12⟩ := l
  have pos : 0 < c.streams := by
    have := (List.getElem?_eq_some_iff.mp h).1; have := i.length; omega
  obtain ⟨hr, hp, ho, ht, hw, hs, bp, wp⟩ := hc
  -- A step that changes the stream and, at most, one counter.
  have up := fun {t : State} {v : Stream} => @Inv.update c s t i id w v h
  unfold CollectiveRound.advance
  cases e : w.pc <;> simp only
  case notStarted => exact i
  case exited => exact i
  all_goals
    simp only [canStep, passes, e, hr, hp, hw] at can
    try simp only [ho, ht, hs]
    repeat' split
  all_goals
    refine up rfl rfl rfl ns ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_ ?_
  all_goals simp only [set, wrote]
  all_goals first | grind [samples_iff] | (intro _ _ _ _ _ _; constructor <;> grind [samples_iff])

theorem Inv.spawn {c : Config} {s : State} (bp : 0 < c.blocks) (i : Inv c s)
    (lt : s.spawned < c.streams) :
    Inv c { set s s.spawned { pc := .warming } with spawned := s.spawned + 1 } := by
  obtain ⟨w, h⟩ : ∃ w, s.streams[s.spawned]? = some w := ⟨_, List.getElem?_eq_getElem (by rw [i.length]; exact lt)⟩
  have l := i.each w (List.mem_of_getElem? h)
  have e : w.pc = .notStarted := (i.started _ w h).mpr (Nat.le_refl _)
  have w0 : w.warm = false := by have := l.warm; simp [e] at this; exact this
  have p0 : w.primed = false := l.notPrimed (.inl e)
  have s0 : w.sampled = false := l.notSampled (.inr (.inr p0))
  have cr := countP_set h (·.warm) { pc := .warming }
  have cp := countP_set h (·.primed) { pc := .warming }
  have cd := countP_set h (·.sampled) { pc := .warming }
  simp only [w0, p0, s0] at cr cp cd
  refine ⟨by simp [set, i.length], lt, ?_, by simp only [set]; have := i.ready; omega,
    by simp only [set]; have := i.primed; omega, by simp only [set]; have := i.done; omega, i.spawnFailed, ?_⟩
  · intro j u hu
    simp only [set, List.getElem?_set] at hu
    have := i.started j u
    grind
  · intro u hu
    rcases List.mem_or_eq_of_mem_set hu with hu | rfl
    · have l := i.each u hu
      exact ⟨l.1, l.2, l.3, l.4, l.5, l.6, l.7, l.8, l.9, l.10, l.11, l.12⟩
    · constructor <;> simp [Stream.samples, bp]

theorem Inv.init {c : Config} (bp : 0 < c.blocks) : Inv c (init c) := by
  have each : ∀ w ∈ (CollectiveRound.init c).streams, w = {} := fun w h => (List.mem_replicate.mp h).2
  refine ⟨by simp [CollectiveRound.init], by simp [CollectiveRound.init], ?_, ?_, ?_, ?_, by simp [CollectiveRound.init], ?_⟩
  · intro i w h
    have := each w (List.mem_of_getElem? h)
    simp [this, CollectiveRound.init]
  all_goals simp [CollectiveRound.init, List.countP_replicate]
  intro _
  constructor <;> simp [Stream.samples, bp]

theorem Inv.next {c : Config} (hc : c.Contract) {s t : State} {a : Action} (i : Inv c s)
    (h : next c s a = some t) : Inv c t := by
  cases a with
  | spawn ok =>
    simp only [CollectiveRound.next] at h
    split at h
    · rename_i g
      simp only [Bool.and_eq_true, decide_eq_true_eq] at g
      cases ok
      · simp only [Bool.false_eq_true, ite_false, Option.some.injEq] at h; subst h
        refine ⟨i.length, i.spawned, i.started, i.ready, i.primed, i.done, fun _ => rfl, fun u hu => ?_⟩
        have l := i.each u hu
        exact ⟨l.1, l.2, l.3, l.4, l.5, l.6, l.7, fun _ => .inl rfl, fun _ => .inr rfl, l.10, l.11, l.12⟩
      · simp only [ite_true, Option.some.injEq] at h; subst h
        exact i.spawn hc.2.2.2.2.2.2.1 g.1
    · simp at h
  | stream id ok =>
    simp only [CollectiveRound.next] at h
    split at h
    · rename_i w hw
      split at h
      · rename_i can
        simp only [Option.some.injEq] at h; subst h
        exact i.advance hc hw can ok
      · simp at h
    · simp at h

theorem invariant {c : Config} (hc : c.Contract) : (system c).Invariant (Inv c) :=
  Lts.invariant_of_inductive _ (Inv.init hc.2.2.2.2.2.2.1) fun _ _ _ i h => i.next hc h

/-- **Safety** of every round, with any number of streams, blocks and writes. -/
theorem safety {c : Config} (hc : c.Contract) : (system c).Invariant (Safety c) := by
  refine (invariant hc).mono fun s i => ⟨?_, ?_, ?_, ?_⟩
  · intro w hw h other ho
    exact all_of_count i (p := (·.warm)) (i.ready ▸ (i.each w hw).passedReady h) other ho
  · intro w hw h other ho
    exact all_of_count i (p := (·.primed)) (i.primed ▸ (i.each w hw).passedPrimed (.inl h)) other ho
  · rintro ⟨⟨w, hw, sw⟩, x, hx, ex⟩
    refine ((i.each x hx).exited ex).resolve_right fun d => ?_
    have := all_of_count i (p := (·.sampled)) (i.done ▸ d) w hw
    have := (i.each w hw).notSampled (.inl sw)
    simp_all
  · rintro ⟨⟨all, ex⟩, nf⟩ w hw
    have sp : s.spawned = c.streams := all.resolve_right fun h => nf (i.spawnFailed h)
    rw [sp, ← i.length, List.take_length] at ex
    have l := i.each w hw
    have d := (l.exited (ex w hw)).resolve_left nf
    refine ⟨all_of_count i (p := (·.sampled)) (i.done ▸ d) w hw, ?_⟩
    cases cv : w.covered
    · rcases l.covered cv with h | h
      · simp [ex w hw] at h
      · exact absurd h nf
    · rfl

end Hostping.CollectiveRound
