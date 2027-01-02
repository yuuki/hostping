import Hostping.CollectiveRound.Safety

/-!
# A round ends, for any number of streams, blocks and writes

Each step lowers a rank, except the writes of a stream that only keeps up the load. Until
the round is over, some fair class of steps is enabled that lowers it.
-/

namespace Hostping.CollectiveRound

open Lts

/-- A stream that only keeps up the load can leave. -/
def over (c : Config) (s : State) : Bool := s.failed || s.done == c.streams

/-- The stream only keeps up the load. -/
def Stream.inTail (w : Stream) : Prop := w.pc = .tail ∨ w.pc = .tailWriting

/-- More than the steps that the stream still has to take. -/
def weight (c : Config) (over : Bool) (w : Stream) : Nat :=
  let blocks := (c.blocks - w.block - 1) * (2 * c.streams + 2 * c.writes + 3)
  let all := blocks + (2 * c.streams + 2 * c.writes + 3)
  match w.pc with
  | .notStarted => c.blocks * (2 * c.streams + 2 * c.writes + 3) + 8
  | .warming => all + 7
  | .atReady => all + 6
  | .priming => all + 5
  | .atPrimed => all + 4
  | .snapshot => blocks + c.streams + (c.streams - w.peer) + 2 * c.writes + 6
  | .sampling => blocks + c.streams + 2 * (c.writes - w.writes) + 4
  | .writing => blocks + c.streams + 2 * (c.writes - w.writes) + 3
  | .checking => blocks + (c.streams - w.peer) + 4
  | .finishing => blocks + 4
  | .tailWriting => 3
  | .tail => if over then 2 else 3
  | .failing => 1
  | .exited => 0

def rank (c : Config) (s : State) : Nat :=
  (s.streams.map (weight c (over c s))).sum + if s.spawnFailed then 0 else 1

theorem weight_mono (c : Config) {a b : Bool} (h : a = true → b = true) (w : Stream) :
    weight c b w ≤ weight c a w := by
  unfold weight; cases w.pc <;> simp; cases a <;> cases b <;> simp at h ⊢

theorem sum_mono (c : Config) {a b : Bool} (h : a = true → b = true) (l : List Stream) :
    (l.map (weight c b)).sum ≤ (l.map (weight c a)).sum := by
  induction l with
  | nil => simp
  | cons x xs ih => have := weight_mono c h x; simp only [List.map_cons, List.sum_cons]; omega

theorem sum_set (f : Stream → Nat) {l : List Stream} {id : Nat} {w : Stream} (h : l[id]? = some w) (v : Stream) :
    ((l.set id v).map f).sum + f w = (l.map f).sum + f v := by
  induction l generalizing id with
  | nil => simp at h
  | cons x xs ih =>
    cases id with
    | zero => simp at h; subst h; simp; omega
    | succ id =>
      simp only [List.getElem?_cons_succ] at h
      have := ih h
      simp only [List.set_cons_succ, List.map_cons, List.sum_cons]; omega

/-- One stream goes from `w` to `v`. -/
theorem rank_set {c : Config} {s t : State} {id : Nat} {w v : Stream} (h : s.streams[id]? = some w)
    (str : t.streams = s.streams.set id v) (sf : t.spawnFailed = s.spawnFailed)
    (o : over c s = true → over c t = true) :
    rank c t + weight c (over c s) w ≤ rank c s + weight c (over c s) v := by
  have a := sum_set (weight c (over c s)) h v
  have b := sum_mono c o (s.streams.set id v)
  simp only [rank, str, sf]; omega

/-- A step that leaves the rank as it is: a stream in the tail goes on. -/
structure Idles (c : Config) (s t : State) (id : Nat) : Prop where
  inTail : ∃ w, s.streams[id]? = some w ∧ w.inTail
  over : over c s = false
  others : ∀ j, j ≠ id → t.streams[j]? = s.streams[j]?
  ready : t.ready = s.ready
  primed : t.primed = s.primed
  failed : t.failed = s.failed
  rank : rank c t = rank c s

theorem over_mono {c : Config} {s t : State} (j : Inv c t) (d : s.done ≤ t.done) (f : s.failed = true → t.failed = true) :
    over c s = true → over c t = true := by
  have : t.done ≤ c.streams := by rw [j.done, ← j.length]; exact List.countP_le_length
  simp only [over, Bool.or_eq_true, beq_iff_eq]
  rintro (h | h)
  · exact .inl (f h)
  · exact .inr (by omega)

theorem advance_rank {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) {id : Nat} {w : Stream}
    (h : s.streams[id]? = some w) (can : canStep c s w = true) (ok : Bool) :
    rank c (advance c s id w ok) < rank c s ∨ Idles c s (advance c s id w ok) id := by
  have j := i.advance hc h can ok
  have l := i.each w (List.mem_of_getElem? h)
  obtain ⟨_, _, ho, ht, _, hs, bp, wp⟩ := hc
  have lower := fun {t : State} {v : Stream} (j : Inv c t) (str : t.streams = s.streams.set id v) sf d f
      (lt : weight c (over c s) v < weight c (over c s) w) =>
    show rank c t < rank c s by have := rank_set h str sf (over_mono j d f); omega
  have block := l.block
  have writes := l.writes
  have peer := l.peer
  have unsampled := l.notSampled
  have blocks : w.block + 1 < c.blocks → (c.blocks - w.block - 1) * (2 * c.streams + 2 * c.writes + 3)
      = (c.blocks - (w.block + 1) - 1) * (2 * c.streams + 2 * c.writes + 3) + (2 * c.streams + 2 * c.writes + 3) := by
    intro lt
    rw [show c.blocks - w.block - 1 = c.blocks - (w.block + 1) - 1 + 1 by omega, Nat.succ_mul]
  have idles : w.inTail → over c s = false → ∀ {t : State} {v : Stream}, Inv c t → t.streams = s.streams.set id v →
      t.spawnFailed = s.spawnFailed → t.ready = s.ready → t.primed = s.primed → t.done = s.done →
      t.failed = s.failed → weight c (over c s) v = weight c (over c s) w → Idles c s t id := by
    intro tl ov t v j str sf er ep ed ef we
    have o : over c t = over c s := by simp only [over, ed, ef]
    refine ⟨⟨w, h, tl⟩, ov, fun j ne => by rw [str, List.getElem?_set_ne (Ne.symm ne)], er, ep, ef, ?_⟩
    have := sum_set (weight c (over c s)) h v
    simp only [rank, o, str, sf]; omega
  revert j
  unfold advance
  cases e : w.pc <;> simp only
  case notStarted => simp [canStep, e] at can
  case exited => simp [canStep, e] at can
  case tail =>
    intro j
    cases ov : over c s
    · have : (s.done == c.streams || c.tailSeesFailure && s.failed) = false := by
        simpa [over, hs, Bool.or_comm] using ov
      simp only [this] at j ⊢
      exact .inr (idles (.inl e) ov j rfl rfl rfl rfl rfl rfl (by simp [weight, e, ov]))
    · have : (s.done == c.streams || c.tailSeesFailure && s.failed) = true := by
        simpa [over, hs, Bool.or_comm] using ov
      simp only [this] at j ⊢
      exact .inl (lower j rfl rfl (by simp [set]) (by simp [set]) (by simp [weight, e, ov]))
  case tailWriting =>
    split
    · intro j; exact .inl (lower j rfl rfl (by simp [set]) (by simp [set]) (by simp [weight, e]))
    · intro j
      cases ov : over c s
      · exact .inr (idles (.inr e) ov j rfl rfl rfl rfl rfl rfl (by simp [weight, e, ov]))
      · exact .inl (lower j rfl rfl (by simp [set, wrote]) (by simp [set, wrote]) (by simp [weight, e, ov]))
  all_goals
    try simp only [ho, ht]
    repeat' split
  all_goals
    intro j
    refine .inl (lower j rfl rfl (by simp [set, wrote]) (by simp [set, wrote]) ?_)
    simp only [weight, e, Stream.samples] at *
    try split
  all_goals first | omega | grind
/-- No step raises the rank, and only a stream in the tail keeps it. -/
theorem next_rank {c : Config} (hc : c.Contract) {s t : State} {a : Action} (i : Inv c s)
    (h : next c s a = some t) : rank c t < rank c s ∨ ∃ id ok, a = .stream id ok ∧ Idles c s t id := by
  have j := i.next hc h
  cases a with
  | spawn ok =>
    left
    simp only [next] at h
    split at h
    · rename_i g
      simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at g
      cases ok
      · simp only [Bool.false_eq_true, ite_false, Option.some.injEq] at h; subst h
        have := sum_mono c (over_mono (s := s) j (Nat.le_refl _) fun _ => rfl) s.streams
        simp only [rank, g.2, ite_true, Bool.false_eq_true, ite_false]
        omega
      · simp only [ite_true, Option.some.injEq] at h; subst h
        obtain ⟨w, hw⟩ : ∃ w, s.streams[s.spawned]? = some w :=
          ⟨_, List.getElem?_eq_getElem (by rw [i.length]; exact g.1)⟩
        have e : w.pc = .notStarted := (i.started _ w hw).mpr (Nat.le_refl _)
        have o := over_mono (s := s) j (Nat.le_refl _) fun h => h
        have := rank_set hw (v := { pc := .warming }) (t := { set s s.spawned { pc := .warming } with spawned := s.spawned + 1 })
          rfl rfl o
        have bp := hc.2.2.2.2.2.2.1
        have : c.blocks * (2 * c.streams + 2 * c.writes + 3) = (c.blocks - 0 - 1) * (2 * c.streams + 2 * c.writes + 3) + (2 * c.streams + 2 * c.writes + 3) := by
          rw [← Nat.succ_mul]; congr 1; omega
        simp only [weight, e] at *
        omega
    · simp at h
  | stream id ok =>
    simp only [next] at h
    split at h
    · rename_i w hw
      split at h
      · rename_i can
        simp only [Option.some.injEq] at h; subst h
        exact (advance_rank hc i hw can ok).imp (fun x => x) fun x => ⟨id, ok, rfl, x⟩
      · simp at h
    · simp at h

/-- The stream can take a step that lowers the rank. -/
def Helps (c : Config) (s : State) (id : Nat) : Prop :=
  ∃ w, s.streams[id]? = some w ∧ ¬ w.inTail ∧ canStep c s w = true

/-- Until the round is over, something lowers the rank: whatever step comes next, or the
next step of some stream. -/
theorem progress {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) (nj : ¬ joined c s) :
    ((system c).Enabled AnyStep s ∧ ∀ w ∈ s.streams, w.inTail → over c s = true) ∨ ∃ id < c.streams, Helps c s id := by
  have sp := i.spawned
  have notAll : ∀ {p : Stream → Bool}, s.streams.countP p ≠ c.streams → ∃ w ∈ s.streams, p w = false := by
    intro p ne
    refine Classical.byContradiction fun no => ne ?_
    rw [← i.length]
    refine List.countP_eq_length.mpr fun w hw => ?_
    cases e : p w
    · exact absurd ⟨w, hw, e⟩ no
    · rfl
  cases ov : over c s
  · have nf : s.failed = false := by simp [over] at ov; exact ov.1
    have nd : s.done ≠ c.streams := by simp [over] at ov; exact ov.2
    have nsf : s.spawnFailed = false := by
      cases h : s.spawnFailed
      · rfl
      · rw [i.spawnFailed h] at nf; cases nf
    by_cases lt : s.spawned < c.streams
    · -- A thread is still to start, so nobody is past the first barrier.
      refine .inl ⟨⟨.spawn true, trivial, by simp [next, lt, nsf]⟩, fun w hw tl => ?_⟩
      have l := i.each w hw
      have r := l.passedReady (.inl (l.primed (by rcases tl with h | h <;> simp [h])))
      obtain ⟨u, hu⟩ : ∃ u, s.streams[s.spawned]? = some u := ⟨_, List.getElem?_eq_getElem (by rw [i.length]; exact lt)⟩
      have ns := (i.started _ u hu).mpr (Nat.le_refl _)
      have mu := List.mem_of_getElem? hu
      have := all_of_count i (p := (·.warm)) (i.ready ▸ r) u mu
      exact absurd ns ((i.each u mu).warm.mp this).1
    · right
      have started : ∀ w ∈ s.streams, w.pc ≠ .notStarted := by
        intro w hw e
        obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hw
        have := (i.started j _ (List.getElem?_eq_getElem hj)).mp e
        have := i.length; omega
      have helps : ∀ w ∈ s.streams, ¬ w.inTail → canStep c s w = true → ∃ id < c.streams, Helps c s id := by
        intro w hw nt can
        obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hw
        exact ⟨j, i.length ▸ hj, _, List.getElem?_eq_getElem hj, nt, can⟩
      -- The stream that holds up the others is not at a barrier itself.
      by_cases r : s.ready = c.streams
      · by_cases p : s.primed = c.streams
        · obtain ⟨w, hw, h⟩ := notAll (p := (·.sampled)) (i.done ▸ nd)
          have l := i.each w hw
          have := started w hw
          have := l.sampled
          have := l.exited
          refine helps w hw (fun tl => by simp_all [l.sampled tl]) ?_
          cases e : w.pc <;> simp_all [canStep, passes]
        · obtain ⟨w, hw, h⟩ := notAll (p := (·.primed)) (i.primed ▸ p)
          have l := i.each w hw
          have := started w hw
          have := l.primed
          have := l.exited
          refine helps w hw (fun tl => by rcases tl with e | e <;> simp_all) ?_
          cases e : w.pc <;> simp_all [canStep, passes]
      · obtain ⟨w, hw, h⟩ := notAll (p := (·.warm)) (i.ready ▸ r)
        have l := i.each w hw
        have := started w hw
        have := l.warm
        refine helps w hw (fun tl => by rcases tl with e | e <;> simp_all) ?_
        cases e : w.pc <;> simp_all [canStep, passes]
  · -- Every stream leaves, so every step helps.
    refine .inl ⟨?_, fun _ _ _ => rfl⟩
    by_cases g : s.spawned < c.streams ∧ s.spawnFailed = false
    · exact ⟨.spawn true, trivial, by simp [next, g]⟩
    · have all : s.spawned = c.streams ∨ s.spawnFailed = true := by
        cases h : s.spawnFailed
        · exact .inl (by simp [h] at g; omega)
        · exact .inr rfl
      obtain ⟨w, hw, ne⟩ : ∃ w ∈ s.streams.take s.spawned, w.pc ≠ .exited := by
        refine Classical.byContradiction fun no => nj ⟨all, fun w hw => ?_⟩
        exact Classical.byContradiction fun h => no ⟨w, hw, h⟩
      obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hw
      simp only [List.length_take] at hj
      have hl : j < s.streams.length := by omega
      rw [List.getElem_take] at ne
      have ns : s.streams[j].pc ≠ .notStarted := fun e => by
        have := (i.started j _ (List.getElem?_eq_getElem hl)).mp e; omega
      have l := i.each _ (List.getElem_mem hl)
      have un := l.notSampled
      have pr := l.notPrimed
      have can : canStep c s s.streams[j] = true := by
        simp only [over, Bool.or_eq_true, beq_iff_eq] at ov
        rcases ov with f | d
        · cases e : s.streams[j].pc <;> simp_all [canStep, passes, hc.2.2.2.2.1]
        · have := all_of_count i (p := (·.sampled)) (i.done ▸ d) _ (List.getElem_mem hl)
          cases e : s.streams[j].pc <;> simp_all [canStep]
      exact ⟨.stream j true, trivial, by simp [next, List.getElem?_eq_getElem hl, can]⟩

/-- **Liveness.** Every round ends, if no thread is stopped for ever and every write ends. -/
theorem roundEnds {c : Config} (hc : c.Contract) : RoundEnds c := by
  intro b ⟨any, each⟩
  have inv := fun i => invariant hc _ (b.reachable i)
  refine Classical.byContradiction fun no => ?_
  have nj : ∀ i, ¬ joined c (b.state i) := fun i h => no ⟨i, h⟩
  have noninc : ∀ i, rank c (b.state (i + 1)) ≤ rank c (b.state i) := by
    intro i
    rcases b.step_cases i with ⟨_, h⟩ | ⟨a, _, h⟩
    · rw [h]; exact Nat.le_refl _
    · rcases next_rank hc (inv i) h with h | ⟨_, _, _, h⟩
      · omega
      · exact Nat.le_of_eq h.rank
  -- From some point on the rank stays as it is.
  have settles : ∃ n, ∀ i, n ≤ i → rank c (b.state i) = rank c (b.state n) := by
    suffices ∀ r n, rank c (b.state n) = r → ∃ n, ∀ i, n ≤ i → rank c (b.state i) = rank c (b.state n) from
      this _ 0 rfl
    intro r
    induction r using Nat.strongRecOn with
    | ind r ih =>
      intro n hr
      by_cases h : ∀ i, n ≤ i → rank c (b.state i) = rank c (b.state n)
      · exact ⟨n, h⟩
      · obtain ⟨i, h⟩ := Classical.not_forall.mp h
        obtain ⟨hi, ne⟩ := Classical.not_imp.mp h
        have le : ∀ k, rank c (b.state (n + k)) ≤ rank c (b.state n) := by
          intro k; induction k with
          | zero => exact Nat.le_refl _
          | succ k ih => exact Nat.le_trans (noninc _) ih
        have := le (i - n)
        rw [show n + (i - n) = i by omega] at this
        exact ih _ (by omega) i rfl
  obtain ⟨n, same⟩ := settles
  have idle : ∀ i, n ≤ i → ∀ a, b.label i = some a → ∃ id ok, a = .stream id ok ∧ Idles c (b.state i) (b.state (i + 1)) id := by
    intro i hi a l
    have := b.steps i; rw [l] at this
    refine (next_rank hc (inv i) this).resolve_left ?_
    rw [same i hi, same (i + 1) (by omega)]; exact Nat.lt_irrefl _
  rcases progress hc (inv n) (nj n) with ⟨en, tl⟩ | ⟨id, lt, hp⟩
  · -- Nothing changes before the next step, and that one lowers the rank.
    have loud : ∀ {t id}, Idles c (b.state n) t id → False := fun x => by
      obtain ⟨w, hw, h⟩ := x.inTail
      have := tl w (List.mem_of_getElem? hw) h
      rw [x.over] at this; cases this
    have rest : ∀ k, b.state (n + k) = b.state n := by
      intro k; induction k with
      | zero => rfl
      | succ k ih =>
        rcases b.step_cases (n + k) with ⟨_, h⟩ | ⟨a, l, h⟩
        · exact h.trans ih
        · obtain ⟨id, _, _, x⟩ := idle _ (by omega) a l
          rw [ih] at x
          exact (loud x).elim
    obtain ⟨i, hi, a, l, _⟩ := any n fun i hi => by
      rw [show i = n + (i - n) by omega, rest]; exact en
    obtain ⟨id, _, _, x⟩ := idle _ hi a l
    have e := rest (i - n)
    rw [show n + (i - n) = i by omega] at e
    rw [e] at x
    exact loud x
  · -- The stream can go on for ever, so it does, and that lowers the rank.
    have helps : ∀ k, Helps c (b.state (n + k)) id := by
      intro k; induction k with
      | zero => exact hp
      | succ k ih =>
        rcases b.step_cases (n + k) with ⟨_, h⟩ | ⟨a, l, h⟩
        · show Helps c (b.state (n + k + 1)) id
          rw [h]; exact ih
        · obtain ⟨j, _, _, x⟩ := idle _ (by omega) a l
          obtain ⟨w, hw, nt, can⟩ := ih
          have ne : id ≠ j := by
            rintro rfl
            obtain ⟨v, hv, tv⟩ := x.inTail
            rw [hw] at hv; cases hv; exact nt tv
          refine ⟨w, (x.others id ne).trans hw, nt, ?_⟩
          have e : canStep c (b.state (n + k + 1)) w = canStep c (b.state (n + k)) w := by
            simp only [canStep, passes, x.ready, x.primed, x.failed]
          exact e.trans can
    have helps : ∀ i, n ≤ i → Helps c (b.state i) id := fun i hi => by
      have := helps (i - n); rwa [show n + (i - n) = i by omega] at this
    obtain ⟨i, hi, a, l, ok, rfl⟩ := each id lt n fun i hi => by
      obtain ⟨w, hw, _, can⟩ := helps i hi
      exact ⟨.stream id true, ⟨true, rfl⟩, by simp [next, hw, can]⟩
    obtain ⟨j, _, e, x⟩ := idle _ hi _ l
    cases e
    obtain ⟨w, hw, nt, _⟩ := helps i hi
    obtain ⟨v, hv, tv⟩ := x.inTail
    rw [hw] at hv; cases hv; exact nt tv

end Hostping.CollectiveRound
