import Hostping.PassiveEvents.Safety

/-! # Liveness of the reports of uncorrectable PCIe link errors

In the end two reports name every error: when clean polls that start no run come
again and again, and also when all polls fail from some point on. -/

namespace Hostping.PassiveEvents

/-- No report about `e` is lost, and while none comes its next one draws nearer. -/
structure Nearer (e : Nat) (s t : State) : Prop where
  counted : s.counted ≤ t.counted
  named : s.namedBy e ≤ t.namedBy e
  since : s.namedBy e < REPORTS → s.namedBy e < t.namedBy e ∨ s.sinceEvent ≤ t.sinceEvent

theorem Nearer.trans {e : Nat} {s t u : State} (a : Nearer e s t) (b : Nearer e t u) : Nearer e s u := by
  refine ⟨Nat.le_trans a.counted b.counted, Nat.le_trans a.named b.named, fun h => ?_⟩
  have := a.named; have := b.named
  rcases a.since h with x | x
  · exact .inl (by omega)
  · by_cases y : t.namedBy e < REPORTS
    · rcases b.since y with z | z
      · exact .inl (by omega)
      · exact .inr (Nat.le_trans x z)
    · exact .inl (by omega)

/-- A step that changes neither the reports nor the time. -/
theorem Nearer.same {e : Nat} {s t : State} (n : t.named = s.named) (h : t.sinceEvent = s.sinceEvent) :
    Nearer e s t :=
  ⟨by simp [State.counted, n], by simp [State.namedBy, n], fun _ => .inr (Nat.le_of_eq h.symm)⟩

section
variable {c : Config} {s : State} {e : Nat}

/-- An error that is not named twice is owed: so something is tracked. -/
theorem Inv.owed (i : Inv c s) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) (lt : s.namedBy e < REPORTS) :
    s.track.win ≠ 0 ∧ e ∈ s.track.win :: wins s.track.previous := by
  rcases i.book.kept e h1 h2 lt with rfl | ⟨o, ho, rfl⟩
  · exact ⟨by omega, by simp⟩
  · have := i.book.prevWin o ho
    exact ⟨by omega, List.mem_cons_of_mem _ (List.mem_map.mpr ⟨o, ho, rfl⟩)⟩

theorem namedBy_write (hc : c.Contract) (r : Report) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    (write c s r).namedBy e = if e ∈ r.events then min (s.namedBy e + 1) REPORTS else s.namedBy e := by
  simp only [write, hc.1, ite_true, State.namedBy]
  exact bump_get _ _ _ h1 h2

theorem Nearer.write (hc : c.Contract) (r : Report) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) (i : Inv c s) :
    Nearer e s (write c s r) := by
  have le : s.namedBy e ≤ REPORTS := i.book.capped _
  refine ⟨?_, ?_, fun _ => .inr ?_⟩
  · simp [PassiveEvents.write, hc.1, State.counted, bump_length]
  · rw [namedBy_write hc r h1 h2]; split <;> omega
  · simp [PassiveEvents.write, hc.1]

theorem acknowledge_named (r : Report) : (acknowledge c (write c s r)).named = (write c s r).named := by
  rw [acknowledge_eq]

/-- A report that names the tracked event and all older ones brings every error that is
owed nearer, and names it. -/
theorem named_acknowledge (hc : c.Contract) (r : Report) (h1 : 1 ≤ e) (h2 : e ≤ s.counted)
    (m : e ∈ r.events) (lt : s.namedBy e < REPORTS) :
    s.namedBy e < (acknowledge c (write c s r)).namedBy e := by
  have := namedBy_write hc r h1 h2
  simp only [State.namedBy, acknowledge_named] at *
  rw [this, ite_eq_left m]; omega

theorem passive_names (hc : c.Contract) (i : Inv c s) (h1 : 1 ≤ e) (h2 : e ≤ s.counted)
    (lt : s.namedBy e < REPORTS) (d : s.sinceEvent = c.every) :
    s.namedBy e < (passiveReport c s).namedBy e := by
  have ⟨w, m⟩ := i.owed h1 h2 lt
  have t : s.tracked = true := by simpa [State.tracked] using w
  have du : due c s = true := by simp [due, t, d]
  simp only [passiveReport, du, Bool.not_true, Bool.false_eq_true, ite_false, t, ite_true]
  exact named_acknowledge hc _ h1 h2 m lt

theorem Nearer.passive (hc : c.Contract) (i : Inv c s) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Nearer e s (passiveReport c s) := by
  refine ⟨Nat.le_of_eq (passiveReport_frame c s).length.symm, ?_, fun lt => ?_⟩
  · simp only [passiveReport]
    split
    · exact Nat.le_refl _
    · split
      · simp only [State.namedBy, acknowledge_named]; exact (Nearer.write hc _ h1 h2 i).named
      · exact (Nearer.write hc _ h1 h2 i).named
  · by_cases d : due c s
    · have ⟨w, m⟩ := i.owed h1 h2 lt
      have t : s.tracked = true := by simpa [State.tracked] using w
      left
      simp only [passiveReport, d, Bool.not_true, Bool.false_eq_true, ite_false, t, ite_true]
      exact named_acknowledge hc _ h1 h2 m lt
    · simp only [passiveReport, d, Bool.not_false, ite_true]
      exact .inr (Nat.le_refl _)

theorem Nearer.engine (hc : c.Contract) (i : Inv c s) (win : Nat) (rate : Bool) (h1 : 1 ≤ e)
    (h2 : e ≤ s.counted) : Nearer e s (engineReport c s win rate) := by
  have mw := hc.2.2.2.2.2.1
  simp only [engineReport, mw, Bool.not_true, Bool.false_and, Bool.or_false]
  split
  · rename_i cur
    simp only [Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq] at cur
    obtain ⟨w0, rfl⟩ := cur
    refine ⟨Nat.le_of_eq (acknowledge_frame c s _).length.symm, ?_, fun lt => .inl ?_⟩
    · simp only [State.namedBy, acknowledge_named]; exact (Nearer.write hc _ h1 h2 i).named
    · apply named_acknowledge hc _ h1 h2 _ lt
      have m := (i.owed h1 h2 lt).2
      have wb : (s.track.win != 0) = true := by simpa using w0
      have self : (s.track.win == s.track.win) = true := by simp
      simp only [w0, wb, self, ite_false, List.singleton_append, Bool.and_true, Bool.true_or, ite_true]
      rcases List.mem_cons.mp m with h | h
      · exact h ▸ List.mem_cons_self
      · obtain ⟨o, ho, rfl⟩ := List.mem_map.mp h
        exact List.mem_cons_of_mem _ (List.mem_filter.mpr ⟨h, by simpa using (i.book.prevWin o ho).2⟩)
  · split
    · exact (Nearer.write hc _ h1 h2 i).trans (.same rfl rfl)
    · exact (Nearer.write hc _ h1 h2 i).trans (.same rfl rfl)

theorem Nearer.observe (i : Inv c s) (a : Sample) (r : Bool) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Nearer e s (observe c s a r) := by
  cases a with
  | counted =>
    refine ⟨by simp [PassiveEvents.observe, State.counted], ?_, fun _ => .inr i.sinceEvent⟩
    simp only [PassiveEvents.observe, State.namedBy]
    rw [namedBy_append _ _ h1 h2]; exact Nat.le_refl _
  | unchanged => exact .same rfl rfl
  | ends =>
    simp only [PassiveEvents.observe]
    split
    · exact .same rfl rfl
    · split
      · exact .same rfl rfl
      · exact ⟨Nat.le_refl _, Nat.le_refl _, fun _ => .inr i.sinceEvent⟩

theorem settle_cleared (h : s.rebaseline = false) (p : Poll) : (settle c s p).held.held = false := by
  unfold settle
  by_cases x : s.held.held
  · simp only [x, h, Bool.not_true, Bool.or_self, Bool.false_eq_true, ite_false]
    split
    · rw [(engineReport_frame ..).held]
    · rfl
  · simp [x]

theorem Nearer.settle (hc : c.Contract) (i : Inv c s) (p : Poll) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Nearer e s (settle c s p) := by
  unfold PassiveEvents.settle
  split
  · exact .same rfl rfl
  · have o : Inv c { s with held := {} } :=
      ⟨i.book, Nat.zero_le _, Nat.zero_le _, i.sinceEvent, i.sinceRate⟩
    simp only; split
    · exact (Nearer.same (s := s) (t := { s with held := {} }) rfl rfl).trans (.engine hc o _ _ h1 h2)
    · exact .same rfl rfl

end

theorem observe_rebaseline (c : Config) (s : State) (a : Sample) (r : Bool) :
    (observe c s a r).rebaseline = s.rebaseline := by
  cases a <;> simp only [observe] <;> repeat' split
  all_goals rfl

theorem observe_held (c : Config) (s : State) (a : Sample) (r : Bool) :
    (observe c s a r).held = s.held := by
  cases a <;> simp only [observe] <;> repeat' split
  all_goals rfl

/-- While polls fail, a passive report waits this long at the most. -/
def wait (c : Config) (s : State) : Nat :=
  (c.every - s.sinceEvent) + if s.held.held then c.holdLimit - s.held.age else 0

/-- What a tick does for an error `e` that is owed a report. -/
structure TickFor (c : Config) (e : Nat) (s : State) (a : Action) (t : State) : Prop where
  nearer : Nearer e s t
  quiet : s.namedBy e < REPORTS → QuietTick s a →
    s.namedBy e < t.namedBy e ∨ c.every - t.sinceEvent < c.every - s.sinceEvent
  fails : s.namedBy e < REPORTS → a.poll = .fails →
    s.namedBy e < t.namedBy e ∨ wait c t < wait c s

theorem tick_for {c : Config} (hc : c.Contract) {s : State} (i : Inv c s)
    (a : Action) {e : Nat} (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    TickFor c e s a (tick c s a.sample a.rate a.poll a.starts) := by
  have io := (i.older).observe hc a.sample a.rate
  have no : Nearer e s (older c s) :=
    ⟨Nat.le_refl _, Nat.le_refl _, fun _ => .inr (Nat.le_min.mpr ⟨Nat.le_succ _, i.sinceEvent⟩)⟩
  have nb := Nearer.observe (i.older) a.sample a.rate h1 (e := e) (by exact h2)
  have n := no.trans nb
  have rb : (observe c (older c s) a.sample a.rate).rebaseline = s.rebaseline := observe_rebaseline ..
  have hh : (observe c (older c s) a.sample a.rate).held = (older c s).held := observe_held ..
  -- A tick later, unless the error was named.
  have later : s.namedBy e < REPORTS → s.namedBy e < (observe c (older c s) a.sample a.rate).namedBy e ∨
      min (s.sinceEvent + 1) c.every ≤ (observe c (older c s) a.sample a.rate).sinceEvent := nb.since
  have si := i.sinceEvent
  simp only [tick]
  generalize observe c (older c s) a.sample a.rate = o at io n rb hh later ⊢
  have le := fun {t : State} (m : Nearer e s t) => Nat.le_trans h2 m.counted
  -- After a passive report the error was named, or that report draws nearer.
  have report : ∀ u : State, Inv c u → Nearer e o u → s.namedBy e < REPORTS →
      s.namedBy e < (passiveReport c u).namedBy e ∨
        (s.sinceEvent < c.every ∧ s.sinceEvent < (passiveReport c u).sinceEvent) := by
    intro u iu nu lt
    have m := n.trans nu
    have p := Nearer.passive hc iu h1 (le m)
    have iv := (iu.passiveReport hc).sinceEvent
    by_cases x : s.namedBy e < (passiveReport c u).namedBy e
    · exact .inl x
    · right
      have a1 := n.named; have a2 := nu.named; have a3 := p.named
      have l1 := (later lt).resolve_left (by omega)
      have l2 := (nu.since (by omega)).resolve_left (by omega)
      have l3 := (p.since (by omega)).resolve_left (by omega)
      have ne : u.sinceEvent ≠ c.every := by
        intro d
        have := passive_names hc iu h1 (le m) (by omega) d
        omega
      have := iu.sinceEvent
      omega
  split
  · rename_i pf
    simp only [failedPoll]
    have iF : Inv c { o with failed := true } :=
      ⟨io.book, io.heldKnown, io.heldAge, io.sinceEvent, io.sinceRate⟩
    have nF : Nearer e o { o with failed := true } := .same rfl rfl
    have no : ¬ QuietTick s a := fun q => q.1 pf
    split
    · refine ⟨(n.trans nF).trans (.passive hc iF h1 (le (n.trans nF))), fun _ q => (no q).elim, fun lt _ => ?_⟩
      rcases report _ iF nF lt with x | ⟨x, y⟩
      · exact .inl x
      · right
        have fh := (passiveReport_frame c { o with failed := true }).held
        generalize passiveReport c { o with failed := true } = v at fh y ⊢
        simp only [wait, fh, hh, older]
        by_cases z : s.held.held
        · simp only [z, ite_true]; omega
        · simp only [z, Bool.false_eq_true, ite_false]; omega
    · rename_i h
      refine ⟨n.trans nF, fun _ q => (no q).elim, fun lt _ => ?_⟩
      have lh := hc.2.2.2.2.2.2.1
      have hf := hc.2.2.2.2.2.2.2
      simp only [lh, hf, Bool.not_true, Bool.or_false, Bool.true_and, Bool.or_eq_true, Bool.not_eq_true',
        decide_eq_true_eq, not_or, Bool.not_eq_false] at h
      rcases later lt with x | x
      · exact .inl x
      · right
        simp only [wait, hh, older] at h ⊢
        by_cases z : s.held.held
        · simp only [z, ite_true] at h ⊢; omega
        · simp [z] at h
  · rename_i pf
    have is := io.settle hc a.poll
    have ns := Nearer.settle hc io a.poll h1 (le n)
    have cl : s.rebaseline = false → (settle c o a.poll).held.held = false :=
      fun h => settle_cleared (rb.trans h) _
    generalize settle c o a.poll = u at is ns cl ⊢
    have ir : Inv c { u with rebaseline := false } :=
      ⟨is.book, is.heldKnown, is.heldAge, is.sinceEvent, is.sinceRate⟩
    have nr : Nearer e o { u with rebaseline := false } :=
      ns.trans (Nearer.same rfl rfl)
    split
    · rename_i st
      refine ⟨(n.trans ns).trans ?_, fun _ q => by simp [QuietTick, st] at q, fun _ x => (pf x).elim⟩
      simp only [engineRun]
      split
      · exact .same rfl rfl
      · have ib : Inv c { u with rebaseline := true } :=
          ⟨is.book, is.heldKnown, is.heldAge, is.sinceEvent, is.sinceRate⟩
        exact (Nearer.same (s := u) (t := { u with rebaseline := true }) rfl rfl).trans
          (.engine hc ib _ _ h1 (le (t := u) (n.trans ns)))
    · split
      · rename_i h
        refine ⟨n.trans nr, fun _ q => ?_, fun _ x => (pf x).elim⟩
        simp [cl q.2.2] at h
      · refine ⟨(n.trans nr).trans (.passive hc ir h1 (le (n.trans nr))), fun lt _ => ?_, fun _ x => (pf x).elim⟩
        rcases report _ ir nr lt with x | ⟨x, y⟩
        · exact .inl x
        · right; omega

/-! ### Along a behaviour -/

open Lts

variable {c : Config}

theorem step_for (hc : c.Contract) (b : (system c).Behaviour) (i : Nat) (inv : Inv c (b.state i))
    {e : Nat} (h1 : 1 ≤ e) (h2 : e ≤ (b.state i).counted) :
    (b.label i = none ∧ b.state (i + 1) = b.state i) ∨
      ∃ a, b.label i = some a ∧ TickFor c e (b.state i) a (b.state (i + 1)) := by
  rcases b.step_cases i with h | ⟨a, l, h⟩
  · exact .inl h
  · obtain ⟨_, x⟩ := next_eq h
    exact .inr ⟨a, l, x ▸ tick_for hc inv a h1 h2⟩

/-- One report more names `e`, when steps come again and again that lower a rank which no
other step raises. -/
theorem one_more (hc : c.Contract) (pos : 0 < c.every) (b : (system c).Behaviour)
    (rank : State → Nat) (Helpful : Nat → Prop) (often : ∀ n, ∃ i, n ≤ i ∧ Helpful i)
    {e : Nat} (h1 : 1 ≤ e) (n : Nat) (h2 : e ≤ (b.state n).counted)
    (any : ∀ i a, n ≤ i → b.label i = some a → TickFor c e (b.state i) a (b.state (i + 1)) →
      (b.state i).namedBy e < REPORTS →
      (b.state i).namedBy e < (b.state (i + 1)).namedBy e ∨ rank (b.state (i + 1)) ≤ rank (b.state i))
    (helpful : ∀ i, n ≤ i → Helpful i → ∃ a, b.label i = some a ∧
      (TickFor c e (b.state i) a (b.state (i + 1)) → (b.state i).namedBy e < REPORTS →
      (b.state i).namedBy e < (b.state (i + 1)).namedBy e ∨ rank (b.state (i + 1)) < rank (b.state i))) :
    ∃ i, n ≤ i ∧ (REPORTS ≤ (b.state i).namedBy e ∨ (b.state n).namedBy e < (b.state i).namedBy e) := by
  have inv := fun i => (invariant hc pos _ (b.reachable i)).inv
  refine b.eventually_of_rank n
    (Goal := fun s : State => REPORTS ≤ s.namedBy e ∨ (b.state n).namedBy e < s.namedBy e)
    (Inv := fun s : State => e ≤ s.counted ∧ (b.state n).namedBy e ≤ s.namedBy e)
    rank Helpful often ⟨h2, Nat.le_refl _⟩ ?_ ?_
  · intro i hi ⟨h3, h4⟩
    rcases step_for hc b i (inv i) h1 h3 with ⟨_, h⟩ | ⟨a, l, h⟩
    · rw [h]; exact .inr ⟨⟨h3, h4⟩, Nat.le_refl _⟩
    · have := h.nearer.named; have := h.nearer.counted
      by_cases lt : (b.state i).namedBy e < REPORTS
      · rcases any i a hi l h lt with x | x
        · exact .inl (.inr (by omega))
        · exact .inr ⟨⟨by omega, by omega⟩, x⟩
      · exact .inl (.inl (by omega))
  · intro i hi ⟨h3, h4⟩ hh
    obtain ⟨a, l, h⟩ := helpful i hi hh
    rcases step_for hc b i (inv i) h1 h3 with ⟨l', _⟩ | ⟨a', l', h'⟩
    · rw [l] at l'; cases l'
    · rw [l] at l'; cases l'
      have := h'.nearer.named
      by_cases lt : (b.state i).namedBy e < REPORTS
      · rcases h h' lt with x | x
        · exact .inl (.inr (by omega))
        · exact .inr x
      · exact .inl (.inl (by omega))

theorem twice {b : (system c).Behaviour} {e : Nat} {n : Nat}
    (h : ∀ m, n ≤ m → ∃ i, m ≤ i ∧
      (REPORTS ≤ (b.state i).namedBy e ∨ (b.state m).namedBy e < (b.state i).namedBy e)) :
    ∃ i, n ≤ i ∧ REPORTS ≤ (b.state i).namedBy e := by
  have r2 : REPORTS = 2 := rfl
  obtain ⟨i, hi, x | x⟩ := h n (Nat.le_refl _)
  · exact ⟨i, hi, x⟩
  · obtain ⟨j, hj, y | y⟩ := h i hi
    · exact ⟨j, by omega, y⟩
    · exact ⟨j, by omega, by omega⟩

theorem counted_mono (hc : c.Contract) (pos : 0 < c.every) (b : (system c).Behaviour) {e : Nat}
    (h1 : 1 ≤ e) {n m : Nat} (h : n ≤ m) (h2 : e ≤ (b.state n).counted) : e ≤ (b.state m).counted := by
  induction m with
  | zero => have : n = 0 := by omega
            exact this ▸ h2
  | succ m ih =>
    by_cases x : n = m + 1
    · exact x ▸ h2
    · have h3 := ih (by omega)
      rcases step_for hc b m (invariant hc pos _ (b.reachable m)).inv h1 h3 with ⟨_, h⟩ | ⟨_, _, h⟩
      · rw [h]; exact h3
      · exact Nat.le_trans h3 h.nearer.counted

/-- **Liveness.** When polls succeed again and again, and clean ones that start no run too,
two reports name every error in the end. -/
theorem everyEventNamedTwice (hc : c.Contract) (pos : 0 < c.every) : EveryEventNamedTwice c := by
  intro b polls pause e h1 n h2
  have good : ∀ n, ∃ i, n ≤ i ∧ b.Takes GoodTick i := fun n =>
    polls n fun i _ => ⟨⟨.unchanged, false, .hostIdle, false⟩, by simp [GoodTick],
      by simp [system, next, enabled]⟩
  have quiet := pause fun n => by
    -- Of a poll that succeeds and the next one, one is no baseline.
    have en : ∀ i, (b.state i).rebaseline = false → Enabled (system c) QuietTick (b.state i) := fun i h =>
      ⟨⟨.unchanged, false, .hostIdle, false⟩, ⟨by simp, rfl, h⟩, by simp [system, next, enabled]⟩
    obtain ⟨i, hi, a, l, g⟩ := good n
    by_cases r : (b.state i).rebaseline
    · refine ⟨i + 1, by omega, en _ ?_⟩
      rcases b.step_cases i with ⟨l', _⟩ | ⟨a', l', h⟩
      · rw [l] at l'; cases l'
      · rw [l] at l'; cases l'
        obtain ⟨x, y⟩ := next_eq h
        have st : a.starts = false := by
          simp only [enabled, r, Bool.not_true, Bool.and_false, Bool.or_false, Bool.and_eq_true,
            Bool.not_eq_true'] at x
          exact x.2
        rw [← y]
        simp only [tick, show a.poll ≠ .fails from g, st, ite_false, Bool.false_eq_true]
        split
        · rfl
        · rw [(passiveReport_frame c _).rebaseline]
    · exact ⟨i, hi, en i (by simpa using r)⟩
  refine twice fun m hm => one_more hc pos b (fun s => c.every - s.sinceEvent) _ quiet h1 m
    (counted_mono hc pos b h1 hm h2) ?_ ?_
  · intro i a _ _ t lt
    rcases t.nearer.since lt with x | x
    · exact .inl x
    · exact .inr (by omega)
  · intro i _ ⟨a, l, q⟩
    exact ⟨a, l, fun t lt => t.quiet lt q⟩

/-- So they do when all polls fail from some point on, as for an RNIC that left the bus. -/
theorem namedTwiceWhenPollsFail (hc : c.Contract) (pos : 0 < c.every) : NamedTwiceWhenPollsFail c := by
  intro b runs ⟨f, fails⟩ e h1 n h2
  have ticks : ∀ n, ∃ i, n ≤ i ∧ b.Takes AnyTick i := fun n =>
    runs n fun i _ => ⟨⟨.unchanged, false, .hostIdle, false⟩, trivial, by simp [system, next, enabled]⟩
  have failing : ∀ i a, f ≤ i → b.label i = some a → a.poll = .fails := by
    intro i a hi l
    rcases b.step_cases i with ⟨l', _⟩ | ⟨a', l', h⟩
    · rw [l] at l'; cases l'
    · rw [l] at l'; cases l'
      obtain ⟨_, y⟩ := next_eq h
      have := fails (i + 1) (by omega)
      by_cases p : a.poll = .fails
      · exact p
      · exfalso
        rw [← y] at this
        have fs : ∀ p, (settle c (observe c (older c (b.state i)) a.sample a.rate) p).failed = false := by
          intro p; rw [settle_failed, observe_failed]; rfl
        simp only [tick, p, ite_false] at this
        split at this
        · simp only [engineRun] at this
          split at this
          · simp [fs] at this
          · rw [(engineReport_frame ..).failed] at this; simp [fs] at this
        · split at this
          · simp [fs] at this
          · rw [(passiveReport_frame ..).failed] at this; simp [fs] at this
  obtain ⟨i, hi, x⟩ : ∃ i, max n f ≤ i ∧ REPORTS ≤ (b.state i).namedBy e := by
    refine twice fun m hm => one_more hc pos b (wait c) _ ticks h1 m
      (counted_mono hc pos b h1 (by omega) h2) ?_ ?_
    · intro i a hi l t lt
      rcases t.fails lt (failing i a (by omega) l) with x | x
      · exact .inl x
      · exact .inr (Nat.le_of_lt x)
    · intro i hi ⟨a, l, _⟩
      exact ⟨a, l, fun t lt => t.fails lt (failing i a (by omega) l)⟩
  exact ⟨i, by omega, x⟩

end Hostping.PassiveEvents
