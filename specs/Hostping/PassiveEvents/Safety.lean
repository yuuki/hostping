import Hostping.LtsProofs
import Hostping.PassiveEvents.Properties

/-! # Safety of the reports of uncorrectable PCIe link errors

For any number of errors, any `--idle-interval` of at least a tick and any hold
limit: an inductive invariant that implies every safety property. -/

namespace Hostping.PassiveEvents

/-- What ties the daemon's bookkeeping to the reports that were written. -/
structure Book (t : Track) (named : List Nat) (finding : Nat) : Prop where
  none : t.win = 0 → t = {}
  latest : t.win ≠ 0 → t.win = named.length
  exact : t.win ≠ 0 → t.reports = named.getD (t.win - 1) 0
  prevWin : ∀ o ∈ t.previous, 0 < o.win ∧ o.win < t.win
  prevExact : ∀ o ∈ t.previous, o.reports = named.getD (o.win - 1) 0
  /-- Every report of the tracked event named the older ones too. -/
  prevMore : ∀ o ∈ t.previous, t.reports ≤ o.reports
  prevOwed : ∀ o ∈ t.previous, o.reports < REPORTS
  stands : finding ≠ 0 → finding = t.win ∧ t.ended = false
  ended : t.ended = true → t.reports < REPORTS
  kept : ∀ e, 1 ≤ e → e ≤ named.length → named.getD (e - 1) 0 < REPORTS →
    t.win = e ∨ ∃ o ∈ t.previous, o.win = e
  capped : ∀ i, named.getD i 0 ≤ REPORTS

theorem Book.known {t : Track} {named : List Nat} {finding : Nat} (b : Book t named finding) :
    t.win ≤ named.length := by
  by_cases h : t.win = 0
  · omega
  · exact Nat.le_of_eq (b.latest h)

/-- The inductive invariant. -/
structure Inv (c : Config) (s : State) : Prop where
  book : Book s.track s.named s.finding
  heldKnown : s.held.win ≤ s.named.length
  heldAge : s.held.age ≤ c.holdLimit
  sinceEvent : s.sinceEvent ≤ c.every
  sinceRate : s.sinceRate ≤ c.every

theorem bump_length (named : List Nat) (ev : List Nat) : (bump named ev).length = named.length := by
  simp [bump]

theorem bump_get (named : List Nat) (ev : List Nat) (e : Nat) (h1 : 1 ≤ e) (h2 : e ≤ named.length) :
    (bump named ev).getD (e - 1) 0
      = if e ∈ ev then min (named.getD (e - 1) 0 + 1) REPORTS else named.getD (e - 1) 0 := by
  have lt : e - 1 < named.length := by omega
  have e1 : e - 1 + 1 = e := by omega
  simp [bump, List.getD_eq_getElem?_getD, lt, e1]

theorem bump_capped {named : List Nat} (h : ∀ i, named.getD i 0 ≤ REPORTS) (ev : List Nat) (i : Nat) :
    (bump named ev).getD i 0 ≤ REPORTS := by
  have := h i
  simp only [bump, List.getD_eq_getElem?_getD, List.getElem?_mapIdx] at *
  cases x : named[i]? with
  | none => simp
  | some v => simp only [x, Option.getD_some, Option.map_some] at *; split <;> omega

theorem mem_oneMore {c : Config} (hc : c.countReplaced = true) {l : List Owed} {w : Nat} {o : Owed} :
    o ∈ oneMore c l w ↔
      (o ∈ l ∧ w < o.win) ∨ (∃ p ∈ l, p.win ≤ w ∧ p.reports + 1 < REPORTS ∧ o = ⟨p.win, p.reports + 1⟩) := by
  have r2 : REPORTS = 2 := rfl
  simp only [oneMore, hc, Bool.not_true, Bool.false_eq_true, ite_false, List.mem_filterMap]
  constructor
  · rintro ⟨p, hp, h⟩
    split at h
    · simp at h; subst h; exact .inl ⟨hp, by assumption⟩
    · split at h
      · simp at h
      · simp at h; exact .inr ⟨p, hp, by omega, by omega, h.symm⟩
  · rintro (⟨h, lt⟩ | ⟨p, hp, le, lt, rfl⟩)
    · exact ⟨o, h, by simp [lt]⟩
    · refine ⟨p, hp, ?_⟩
      rw [ite_eq_right (by omega), ite_eq_right (by omega)]

/-- A report named the events of `previous` up to `w`, and `w`. If that is the tracked
event, it counts for it. -/
theorem Book.report {c : Config} (hc : c.countReplaced = true) {t : Track} {named : List Nat} {finding : Nat}
    (b : Book t named finding) {w : Nat} {ev : List Nat} (hw0 : w ≠ 0) (hwt : w ≤ t.win)
    (prev : ∀ o ∈ t.previous, (o.win ∈ ev ↔ o.win ≤ w)) (cur : t.win ∈ ev ↔ w = t.win) :
    let t' : Track := { t with
      reports := if w = t.win then min (t.reports + 1) REPORTS else t.reports
      previous := oneMore c t.previous w }
    Book (if t'.ended && t'.reports ≥ REPORTS then {} else t') (bump named ev) finding := by
  have tw : t.win ≠ 0 := by omega
  have got := fun e h1 h2 => bump_get named ev e h1 h2
  have r2 : REPORTS = 2 := rfl
  have exactT : (if w = t.win then min (t.reports + 1) REPORTS else t.reports)
      = (bump named ev).getD (t.win - 1) 0 := by
    rw [got t.win (by omega) b.known, ← b.exact tw]
    by_cases h : w = t.win
    · simp [h, cur.mpr h]
    · simp [h, mt cur.mp h]
  intro t'
  have keptAfter : ∀ e, 1 ≤ e → e ≤ (bump named ev).length → (bump named ev).getD (e - 1) 0 < REPORTS →
      t.win = e ∨ ∃ o ∈ oneMore c t.previous w, o.win = e := by
    intro e h1 h2 h3
    rw [bump_length] at h2
    rw [got e h1 h2] at h3
    have h4 : named.getD (e - 1) 0 < REPORTS := by split at h3 <;> omega
    rcases b.kept e h1 h2 h4 with h | ⟨o, ho, rfl⟩
    · exact .inl h
    · right
      have ex := b.prevExact o ho
      by_cases le : o.win ≤ w
      · rw [ite_eq_left ((prev o ho).mpr le)] at h3
        exact ⟨⟨o.win, o.reports + 1⟩, (mem_oneMore hc).mpr (.inr ⟨o, ho, le, by omega, rfl⟩), rfl⟩
      · exact ⟨o, (mem_oneMore hc).mpr (.inl ⟨ho, by omega⟩), rfl⟩
  split
  · -- The ended event was named often enough, and with it every older one.
    rename_i h
    simp only [t', Bool.and_eq_true, decide_eq_true_eq] at h
    have e0 := b.ended h.1
    have wt : w = t.win := by
      have := h.2
      split at this <;> omega
    have f0 : finding = 0 := by
      by_cases f : finding = 0
      · exact f
      · have := (b.stands f).2; simp_all
    refine ⟨fun _ => rfl, fun h => absurd rfl h, fun h => absurd rfl h, by simp, by simp, by simp, by simp,
      fun h => absurd f0 h, by simp, ?_, bump_capped b.capped ev⟩
    intro e h1 h2 h3
    rcases keptAfter e h1 h2 h3 with rfl | ⟨o, ho, rfl⟩
    · rw [← exactT] at h3; exact absurd h3 (by omega)
    · -- It was named as often as the tracked one or is gone.
      exfalso
      rcases (mem_oneMore hc).mp ho with ⟨hp, lt⟩ | ⟨p, hp, le, lt, rfl⟩
      · have := (b.prevWin o hp).2; omega
      · have := b.prevMore p hp
        have h2 := h.2
        rw [ite_eq_left wt] at h2
        omega
  · rename_i h
    simp only [t', Bool.and_eq_true, decide_eq_true_eq, not_and] at h
    refine ⟨fun h => absurd h tw, by rw [bump_length]; exact b.latest, fun _ => exactT, ?_, ?_, ?_, ?_,
      b.stands, fun e => by have := h e; exact Nat.lt_of_not_le this, keptAfter,
      bump_capped b.capped ev⟩
    all_goals
      intro o ho
      rcases (mem_oneMore hc).mp ho with ⟨hp, lt⟩ | ⟨p, hp, le, lt, rfl⟩
    · exact b.prevWin o hp
    · exact b.prevWin p hp
    · have := b.prevWin o hp; have := b.known
      rw [got o.win (by omega) (by omega), b.prevExact o hp, ite_eq_right (by rw [prev o hp]; omega)]
    · have := b.prevWin p hp; have := b.known
      show p.reports + 1 = _
      rw [got p.win (by omega) (by omega), ite_eq_left ((prev p hp).mpr le), ← b.prevExact p hp]
      omega
    · have := b.prevMore o hp
      show (if w = t.win then _ else _) ≤ _
      have := (b.prevWin o hp).2
      rw [ite_eq_right (by omega)]; assumption
    · have := b.prevMore p hp
      show (if w = t.win then _ else _) ≤ p.reports + 1
      split <;> omega
    · exact b.prevOwed o hp
    · exact lt

theorem namedBy_append (named : List Nat) (e : Nat) (h1 : 1 ≤ e) (h2 : e ≤ named.length) :
    (named ++ [0]).getD (e - 1) 0 = named.getD (e - 1) 0 := by
  simp [List.getD_eq_getElem?_getD, List.getElem?_append_left (show e - 1 < named.length by omega)]

/-- A new window counted an error. -/
theorem Book.counted {t : Track} {named : List Nat} {finding : Nat} (b : Book t named finding) :
    Book
      { win := named.length + 1, reports := 0, ended := false
        previous := if t.win != 0 && t.reports < REPORTS then t.previous ++ [⟨t.win, t.reports⟩]
          else t.previous }
      (named ++ [0]) (named.length + 1) := by
  have r2 : REPORTS = 2 := rfl
  have known := b.known
  have mem : ∀ o ∈ (if t.win != 0 && t.reports < REPORTS then t.previous ++ [⟨t.win, t.reports⟩]
      else t.previous), 0 < o.win ∧ o.win ≤ named.length ∧ o.reports = named.getD (o.win - 1) 0 ∧
        o.reports < REPORTS := by
    intro o ho
    have old : o ∈ t.previous → _ := fun h =>
      (⟨(b.prevWin o h).1, by have := (b.prevWin o h).2; omega, b.prevExact o h, b.prevOwed o h⟩ :
        0 < o.win ∧ o.win ≤ named.length ∧ o.reports = named.getD (o.win - 1) 0 ∧ o.reports < REPORTS)
    split at ho
    · rename_i h
      simp only [bne_iff_ne, ne_eq, Bool.and_eq_true, decide_eq_true_eq] at h
      rcases List.mem_append.mp ho with h' | h'
      · exact old h'
      · simp only [List.mem_singleton] at h'; subst h'
        exact ⟨by simp only; omega, known, b.exact h.1, h.2⟩
    · exact old ho
  refine ⟨fun h => absurd h (by simp), fun _ => by simp, fun _ => by simp [List.getD_eq_getElem?_getD], ?_, ?_,
    fun o _ => Nat.zero_le _, fun o h => (mem o h).2.2.2, fun _ => ⟨rfl, rfl⟩, by simp, ?_, ?_⟩
  · intro o h; have := mem o h; exact ⟨this.1, by simp only; omega⟩
  · intro o h; have := mem o h; rw [namedBy_append _ _ (by omega) this.2.1]; exact this.2.2.1
  · intro e h1 h2 h3
    simp only [List.length_append, List.length_singleton] at h2
    by_cases h : e = named.length + 1
    · exact .inl h.symm
    · rw [namedBy_append _ _ h1 (by omega)] at h3
      right
      rcases b.kept e h1 (by omega) h3 with rfl | ⟨o, ho, rfl⟩
      · refine ⟨⟨t.win, t.reports⟩, ?_, rfl⟩
        rw [← b.exact (by omega)] at h3
        simp only
        rw [ite_eq_left (by simp [h3]; omega)]; simp
      · exact ⟨o, by simp only; split <;> simp [ho], rfl⟩
  · intro i
    have := b.capped i
    simp only [List.getD_eq_getElem?_getD, List.getElem?_append] at *
    split
    · exact this
    · cases i - named.length <;> simp

/-- The finding ended, and fewer than two reports have named it. -/
theorem Book.endedKept {t : Track} {named : List Nat} {finding : Nat} (b : Book t named finding)
    (f : finding ≠ 0) (r : t.reports < REPORTS) : Book { t with ended := true } named 0 := by
  have tw : t.win ≠ 0 := by have := (b.stands f).1; omega
  exact ⟨fun h => absurd h tw, b.latest, b.exact, b.prevWin, b.prevExact, b.prevMore, b.prevOwed,
    fun h => absurd rfl h, fun _ => r, b.kept, b.capped⟩

/-- The finding ended after two reports had named it. -/
theorem Book.endedGone {t : Track} {named : List Nat} {finding : Nat} (b : Book t named finding)
    (f : finding ≠ 0) (r : ¬ t.reports < REPORTS) : Book {} named 0 := by
  have tw : t.win ≠ 0 := by have := (b.stands f).1; omega
  refine ⟨fun _ => rfl, fun h => absurd rfl h, fun h => absurd rfl h, by simp, by simp, by simp, by simp,
    fun h => absurd rfl h, by simp, ?_, b.capped⟩
  intro e h1 h2 h3
  exfalso
  rcases b.kept e h1 h2 h3 with rfl | ⟨o, ho, rfl⟩
  · rw [← b.exact tw] at h3; exact r h3
  · have := b.prevMore o ho; have := b.prevOwed o ho; omega

theorem bump_nil (named : List Nat) : bump named [] = named := by
  apply List.ext_getElem <;> simp [bump]

theorem Inv.older {c : Config} {s : State} (i : Inv c s) : Inv c (older c s) := by
  refine ⟨i.book, ?_, ?_, Nat.min_le_right _ _, Nat.min_le_right _ _⟩
  · show (if _ then _ else _ : Held).win ≤ _; split <;> exact i.heldKnown
  · show (if _ then _ else _ : Held).age ≤ _
    split
    · exact Nat.min_le_right _ _
    · exact i.heldAge

theorem Inv.observe {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) (a : Sample) (r : Bool) :
    Inv c (observe c s a r) := by
  obtain ⟨_, ke, kr, cr, _⟩ := hc
  cases a with
  | counted =>
    refine ⟨?_, ?_, i.heldAge, Nat.le_refl _, i.sinceRate⟩
    · have := i.book.counted
      simpa [PassiveEvents.observe, kr, cr, State.counted] using this
    · simpa [PassiveEvents.observe, kr, cr, State.counted] using Nat.le_succ_of_le i.heldKnown
  | unchanged => exact ⟨i.book, i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩
  | ends =>
    by_cases f : s.finding = 0
    · simp only [PassiveEvents.observe, f, ite_true]
      exact ⟨f ▸ i.book, i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩
    · by_cases r : s.track.reports < REPORTS
      · simp only [PassiveEvents.observe, f, ke, r, ite_false, decide_true, Bool.and_self, ite_true]
        exact ⟨i.book.endedKept f r, i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩
      · simp only [PassiveEvents.observe, f, ke, r, ite_false, decide_false, Bool.and_false,
          Bool.false_eq_true]
        exact ⟨i.book.endedGone f r, i.heldKnown, i.heldAge, Nat.le_refl _, i.sinceRate⟩

/-! ### What a report changes -/

/-- A report of the tracked event, as the change that it makes. -/
theorem acknowledge_eq (c : Config) (s : State) :
    acknowledge c s =
      let t' : Track := { s.track with
        reports := min (s.track.reports + 1) REPORTS
        previous := oneMore c s.track.previous s.track.win }
      let gone := t'.ended && decide (t'.reports ≥ REPORTS)
      { s with sinceEvent := if gone then c.every else 0, track := if gone then {} else t' } := by
  simp only [acknowledge]; split <;> simp_all

/-- The parts that a report leaves alone. -/
structure Frame (s t : State) : Prop where
  held : t.held = s.held
  rebaseline : t.rebaseline = s.rebaseline
  failed : t.failed = s.failed
  finding : t.finding = s.finding
  rate : t.rate = s.rate
  length : t.named.length = s.named.length

/-- What follows a report of the tracked event `w` and of every older one. -/
theorem Inv.acknowledge {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) (w : s.track.win ≠ 0)
    (r : Report) (ev : ∀ e, e ∈ r.events ↔ e = s.track.win ∨ e ∈ wins s.track.previous) :
    Inv c (acknowledge c (write c s r)) := by
  obtain ⟨ws, _, _, cr, _⟩ := hc
  have b := i.book.report cr (w := s.track.win) (ev := r.events) w (Nat.le_refl _)
    (fun o ho => ⟨fun _ => Nat.le_of_lt (i.book.prevWin o ho).2,
      fun _ => (ev _).mpr (.inr (List.mem_map.mpr ⟨o, ho, rfl⟩))⟩)
    (by simp [ev])
  rw [acknowledge_eq]
  simp only [write, ws, ite_true]
  simp only [ite_true] at b
  refine ⟨b, by simpa [bump_length] using i.heldKnown, i.heldAge, ?_, i.sinceRate⟩
  simp only; split <;> omega

theorem acknowledge_frame (c : Config) (s : State) (r : Report) :
    Frame s (acknowledge c (write c s r)) := by
  rw [acknowledge_eq]
  constructor <;> simp [write] <;> split <;> simp [bump_length]

theorem mem_ownEvents {t : Track} (e : Nat) :
    e ∈ t.win :: wins t.previous ↔ e = t.win ∨ e ∈ wins t.previous := List.mem_cons

theorem Inv.passiveReport {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) :
    Inv c (passiveReport c s) := by
  unfold PassiveEvents.passiveReport
  split
  · exact i
  · by_cases t : s.tracked
    · have w : s.track.win ≠ 0 := by simpa [State.tracked] using t
      have := i.acknowledge hc w ⟨.passive, s.track.win :: wins s.track.previous, s.rate⟩
        (fun e => mem_ownEvents e)
      simp only [t, ite_true]
      refine ⟨this.book, this.heldKnown, this.heldAge, this.sinceEvent, ?_⟩
      simp only; split
      · exact Nat.zero_le _
      · exact this.sinceRate
    · simp only [t, Bool.false_eq_true, ite_false, write, hc.1, ite_true, bump_nil]
      refine ⟨i.book, i.heldKnown, i.heldAge, i.sinceEvent, ?_⟩
      simp only; split
      · exact Nat.zero_le _
      · exact i.sinceRate

theorem passiveReport_frame (c : Config) (s : State) : Frame s (passiveReport c s) := by
  unfold passiveReport
  split
  · exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  · by_cases t : s.tracked
    · simp only [t, ite_true]
      have f := acknowledge_frame c s ⟨.passive, s.track.win :: wins s.track.previous, s.rate⟩
      exact ⟨f.held, f.rebaseline, f.failed, f.finding, f.rate, f.length⟩
    · simp only [t, Bool.false_eq_true, ite_false]
      constructor <;> simp [write] <;> split <;> simp [bump_length]

/-- No cause is due after a passive report. -/
theorem passiveReport_notDue {c : Config} (pos : 0 < c.every) (s : State) :
    due c (passiveReport c s) = false := by
  by_cases d : due c s
  · have e0 : (0 == c.every) = false := by simp; omega
    simp only [passiveReport, d, Bool.not_true, Bool.false_eq_true, ite_false]
    by_cases t : s.tracked
    · simp only [t, ite_true, acknowledge_eq]
      have rt : (write c s ⟨.passive, s.track.win :: wins s.track.previous, s.rate⟩).rate = s.rate := by
        simp only [write]; split <;> rfl
      simp only [due, State.tracked, rt]
      split <;> cases s.rate <;> simp [e0]
    · have rt : (write c s ⟨.passive, [], s.rate⟩).rate = s.rate := by
        simp only [write]; split <;> rfl
      have tr : (write c s ⟨.passive, [], s.rate⟩).track = s.track := by
        simp only [write]; split <;> rfl
      simp only [State.tracked, Bool.not_eq_true] at t
      simp only [due, State.tracked, t, rt, tr, Bool.false_eq_true, ite_false, Bool.false_and]
      cases s.rate <;> simp [e0]
  · simp [passiveReport, d]

theorem passiveReport_written (c : Config) (s : State) :
    ∀ r ∈ (passiveReport c s).written, r ∈ s.written ∨ r.kind = .passive := by
  intro r h
  have w : ∀ ev, r ∈ (write c s ⟨.passive, ev, s.rate⟩).written → r ∈ s.written ∨ r.kind = .passive := by
    intro ev h
    simp only [write] at h
    split at h
    · rcases List.mem_append.mp h with h | h
      · exact .inl h
      · simp only [List.mem_singleton] at h; exact .inr (h ▸ rfl)
    · exact .inl h
  simp only [passiveReport] at h
  split at h
  · exact .inl h
  · split at h
    · rw [acknowledge_eq] at h; exact w _ h
    · exact w _ h

theorem Inv.engineReport {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) {win : Nat} (rate : Bool)
    (hw : win ≤ s.named.length) :
    Inv c (engineReport c s win rate) := by
  have ⟨ws, _, _, cr, ch, mw, _⟩ := hc
  have wrap : ∀ t : State, Inv c t → Inv c { t with sinceRate := if rate then 0 else t.sinceRate } :=
    fun t j => ⟨j.book, j.heldKnown, j.heldAge, j.sinceEvent, by
      simp only; split
      · exact Nat.zero_le _
      · exact j.sinceRate⟩
  unfold PassiveEvents.engineReport
  apply wrap
  by_cases w0 : win = 0
  · subst w0
    simp only [bne_self_eq_false, Bool.false_and, Bool.and_false, Bool.or_self, Bool.false_eq_true,
      ite_false, ite_true, List.append_nil, write, ws, bump_nil]
    exact ⟨i.book, i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩
  · by_cases cur : win = s.track.win
    · subst cur
      have wb : (s.track.win != 0) = true := by simpa using w0
      have self : (s.track.win == s.track.win) = true := by simp
      simp only [wb, self, Bool.and_true, Bool.true_or, ite_true, w0, ite_false]
      apply i.acknowledge hc w0
      intro e
      simp only [List.singleton_append, List.mem_cons, List.mem_filter, decide_eq_true_eq]
      constructor
      · rintro (h | h)
        · exact .inl h
        · exact .inr h.1
      · rintro (h | h)
        · exact .inl h
        · obtain ⟨o, ho, rfl⟩ := List.mem_map.mp h
          exact .inr ⟨h, (i.book.prevWin o ho).2⟩
    · have nb : (win == s.track.win) = false := by simpa using cur
      have wb : (win != 0) = true := by simpa using w0
      simp only [wb, nb, cr, ch, mw, Bool.and_false, Bool.not_false, Bool.and_true, Bool.false_or,
        ite_true, w0, ite_false, Bool.not_true, Bool.false_and, Bool.false_eq_true,
        write, ws, Bool.or_self]
      by_cases t0 : s.track.win = 0
      · -- Nothing is tracked, so nothing is owed.
        have e := i.book.none t0
        have b := i.book
        rw [e] at b ⊢
        refine ⟨?_, by simpa [bump_length] using i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩
        refine ⟨fun _ => by simp [oneMore, cr], fun h => absurd rfl h, fun h => absurd rfl h, by simp [oneMore, cr],
          by simp [oneMore, cr], by simp [oneMore, cr], by simp [oneMore, cr], b.stands, by simp, ?_,
          bump_capped b.capped _⟩
        intro e h1 h2 h3
        rw [bump_length] at h2
        rw [bump_get _ _ _ h1 h2] at h3
        have := b.kept e h1 h2 (by have : REPORTS = 2 := rfl; split at h3 <;> omega)
        simp at this; omega
      · have le : win ≤ s.track.win := by rw [i.book.latest t0]; exact hw
        have b := i.book.report cr (w := win) (ev := [win] ++ (wins s.track.previous).filter (· < win)) w0 le
          (by
            intro o ho
            simp only [List.singleton_append, List.mem_cons, List.mem_filter, decide_eq_true_eq]
            constructor
            · omega
            · intro h
              by_cases e : o.win = win
              · exact .inl e
              · exact .inr ⟨List.mem_map.mpr ⟨o, ho, rfl⟩, by omega⟩)
          (by
            simp only [List.singleton_append, List.mem_cons, List.mem_filter, decide_eq_true_eq]
            omega)
        have ne : ¬ (s.track.ended = true ∧ REPORTS ≤ s.track.reports) := by
          rintro ⟨h, h'⟩; have := i.book.ended h; omega
        simp only [cur, ite_false, Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, ne] at b
        exact ⟨b, by simpa [bump_length] using i.heldKnown, i.heldAge, i.sinceEvent, i.sinceRate⟩

theorem engineReport_frame (c : Config) (s : State) (win : Nat) (rate : Bool) :
    Frame s (engineReport c s win rate) := by
  unfold engineReport
  simp only
  split
  · have f := fun r => acknowledge_frame c s r
    constructor <;> simp [(f _).held, (f _).rebaseline, (f _).failed, (f _).finding, (f _).rate, (f _).length]
  · split <;> constructor <;> simp [write] <;> split <;> simp [bump_length]

theorem engineReport_written (c : Config) (s : State) (win : Nat) (rate : Bool) :
    ∀ r ∈ (engineReport c s win rate).written, r ∈ s.written ∨ r.kind = .engine := by
  intro r h
  have w : ∀ ev, r ∈ (write c s ⟨.engine, ev, rate⟩).written → r ∈ s.written ∨ r.kind = .engine := by
    intro ev h
    simp only [write] at h
    split at h
    · rcases List.mem_append.mp h with h | h
      · exact .inl h
      · simp only [List.mem_singleton] at h; exact .inr (h ▸ rfl)
    · exact .inl h
  simp only [engineReport] at h
  split at h
  · rw [acknowledge_eq] at h; exact w _ h
  · split at h <;> exact w _ h

/-! ### One tick -/

/-- What a tick leaves behind, besides the invariant. -/
structure Ticked (c : Config) (t : State) : Prop where
  inv : Inv c t
  notOverdue : NothingOverdue c t
  holdLimited : HoldIsLimited c t
  heldFirst : HeldReportFirst c t

theorem Inv.settle {c : Config} (hc : c.Contract) {s : State} (i : Inv c s) (p : Poll) :
    Inv c (settle c s p) := by
  unfold PassiveEvents.settle
  split
  · exact i
  · have o : Inv c { s with held := {} } :=
      ⟨i.book, Nat.zero_le _, Nat.zero_le _, i.sinceEvent, i.sinceRate⟩
    simp only; split
    · exact o.engineReport hc _ i.heldKnown
    · exact o

theorem settle_written (c : Config) (s : State) (p : Poll) (w : s.written = []) :
    ∀ r ∈ (settle c s p).written, r.kind = .engine := by
  intro r h
  unfold settle at h
  split at h
  · simp [w] at h
  · simp only at h; split at h
    · rcases engineReport_written _ _ _ _ r h with h | h
      · simp [w] at h
      · exact h
    · simp [w] at h

theorem settle_failed (c : Config) (s : State) (p : Poll) : (settle c s p).failed = s.failed := by
  unfold settle
  split
  · rfl
  · simp only; split
    · rw [(engineReport_frame ..).failed]
    · rfl

theorem observe_written (c : Config) (s : State) (a : Sample) (r : Bool) :
    (observe c s a r).written = s.written := by
  cases a <;> simp only [observe] <;> repeat' split
  all_goals rfl

theorem observe_failed (c : Config) (s : State) (a : Sample) (r : Bool) :
    (observe c s a r).failed = s.failed := by
  cases a <;> simp only [observe] <;> repeat' split
  all_goals rfl

theorem tick_ticked {c : Config} (hc : c.Contract) (pos : 0 < c.every) {s : State} (i : Inv c s)
    (sample : Sample) (rate : Bool) (poll : Poll) (starts : Bool) :
    Ticked c (tick c s sample rate poll starts) := by
  have io := (i.older).observe hc sample rate
  have wo : (observe c (older c s) sample rate).written = [] := by rw [observe_written]; rfl
  have fo : (observe c (older c s) sample rate).failed = false := by rw [observe_failed]; rfl
  obtain ⟨_, _, _, _, _, _, lh, hf⟩ := id hc
  simp only [tick]
  generalize observe c (older c s) sample rate = o at io wo fo ⊢
  -- A passive report, where no held report forbids it.
  have passive : ∀ u : State, Inv c u → (∀ r ∈ u.written, r.kind = .engine) →
      (¬ u.held.held ∨ (u.failed ∧ u.held.age ≥ c.holdLimit)) → Ticked c (passiveReport c u) := by
    intro u iu wu hu
    have f := passiveReport_frame c u
    have nd := passiveReport_notDue (c := c) pos u
    refine ⟨iu.passiveReport hc, ?_, ?_, ?_⟩
    · simp [NothingOverdue, nd]
    · simp [HoldIsLimited, nd]
    · intro r _ _
      rw [f.held, f.failed]; exact hu
  split
  · -- The poll failed.
    have iF : Inv c { o with failed := true } :=
      ⟨io.book, io.heldKnown, io.heldAge, io.sinceEvent, io.sinceRate⟩
    simp only [failedPoll, hf, lh, Bool.not_true, Bool.or_false, Bool.true_and]
    split
    · rename_i h
      apply passive _ iF (by simp [wo])
      simpa [or_comm] using h
    · rename_i h
      simp only [Bool.or_eq_true, Bool.not_eq_true', decide_eq_true_eq, not_or,
        Bool.not_eq_false] at h
      exact ⟨iF, fun _ => .inl h.1, fun _ => Nat.lt_of_not_le h.2, by simp [HeldReportFirst, wo]⟩
  · have is := io.settle hc poll
    have ws := settle_written c o poll wo
    have fs : (settle c o poll).failed = false := by rw [settle_failed, fo]
    generalize settle c o poll = u at is ws fs ⊢
    have ir : Inv c { u with rebaseline := false } :=
      ⟨is.book, is.heldKnown, is.heldAge, is.sinceEvent, is.sinceRate⟩
    split
    · -- An engine run: the report that it holds or writes names the finding.
      have fk : u.finding ≤ u.named.length := by
        by_cases f : u.finding = 0
        · omega
        · rw [(is.book.stands f).1]; exact is.book.known
      simp only [engineRun]
      split
      · refine ⟨⟨is.book, fk, Nat.zero_le _, is.sinceEvent, is.sinceRate⟩, fun _ => .inr rfl, ?_, ?_⟩
        · intro h; simp [fs] at h
        · intro r hr k; simp [ws r hr] at k
      · have f := engineReport_frame c { u with rebaseline := true } u.finding u.rate
        refine ⟨Inv.engineReport hc ?_ _ fk, fun _ => .inr (by rw [f.rebaseline]), ?_, ?_⟩
        · exact ⟨is.book, is.heldKnown, is.heldAge, is.sinceEvent, is.sinceRate⟩
        · intro h; rw [f.failed] at h; simp [fs] at h
        · intro r hr k
          rcases engineReport_written _ _ _ _ r hr with h | h
          · simp [ws r h] at k
          · simp [h] at k
    · simp only [hf, Bool.and_true]
      split
      · rename_i h
        exact ⟨ir, fun _ => .inl h, fun h => by simp [fs] at h, fun r hr k => by simp [ws r hr] at k⟩
      · rename_i h
        exact passive _ ir ws (.inl h)

theorem Inv.init (c : Config) : Inv c (init c) := by
  refine ⟨⟨fun _ => rfl, fun h => absurd rfl h, fun h => absurd rfl h, by simp [PassiveEvents.init],
    by simp [PassiveEvents.init], by simp [PassiveEvents.init], by simp [PassiveEvents.init],
    fun h => absurd rfl h, by simp [PassiveEvents.init], ?_, by simp [PassiveEvents.init]⟩,
    Nat.zero_le _, Nat.zero_le _, Nat.le_refl _, Nat.le_refl _⟩
  intro e h1 h2; simp [PassiveEvents.init] at h2; omega

theorem next_eq {c : Config} {s t : State} {a : Action} (h : next c s a = some t) :
    enabled c s a = true ∧ tick c s a.sample a.rate a.poll a.starts = t := by
  simp only [next] at h
  split at h
  · exact ⟨by assumption, by simpa using h⟩
  · simp at h

theorem invariant {c : Config} (hc : c.Contract) (pos : 0 < c.every) :
    (system c).Invariant (Ticked c) := by
  apply Lts.invariant_of_inductive
  · refine ⟨Inv.init c, ?_, ?_, ?_⟩
    · intro _; exact .inr rfl
    · intro h; simp [PassiveEvents.init] at h
    · simp [HeldReportFirst, PassiveEvents.init]
  · intro s a t i h
    obtain ⟨_, rfl⟩ := next_eq h
    exact tick_ticked hc pos i.inv ..

/-- **Safety.** In every reachable state the daemon keeps every error that fewer than two
reports named, counts exactly, and orders and limits the reports as documented. -/
theorem safety {c : Config} (hc : c.Contract) (pos : 0 < c.every) :
    (system c).Invariant (Safety c) := by
  refine (invariant hc pos).mono fun s h => ?_
  have b := h.inv.book
  refine ⟨?_, ⟨?_, ?_⟩, h.notOverdue, h.holdLimited, h.heldFirst, b.ended⟩
  · intro e he lt
    simp only [State.counted, List.mem_range'_1] at he
    rcases b.kept e he.1 (by omega) lt with h | ⟨o, ho, rfl⟩
    · exact .inl h
    · exact .inr (List.mem_map.mpr ⟨o, ho, rfl⟩)
  · intro t; exact b.exact (by simpa [State.tracked] using t)
  · exact b.prevExact

end Hostping.PassiveEvents
