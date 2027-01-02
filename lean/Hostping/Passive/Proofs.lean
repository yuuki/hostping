import Hostping.Passive.Properties

/-!
The inductive invariant behind the safety theorems. Read `Theorems.lean` for what is proved.
-/

namespace Hostping.Passive

variable {c : Config}

/-- What holds of the bookkeeping at every moment of a tick. -/
structure Inv (c : Config) (s : State) : Prop where
  /-- The owed events came before the tracked one. -/
  older : ∀ o ∈ s.track.previous, 1 ≤ o.win ∧ o.win < s.track.win
  /-- The daemon knows how many reports named them. -/
  exact : ∀ o ∈ s.track.previous, o.reports = s.namedBy o.win
  /-- Too few did. -/
  owed : ∀ o ∈ s.track.previous, o.reports < c.reports
  /-- Every report of the tracked event also named them. -/
  ahead : ∀ o ∈ s.track.previous, s.track.reports ≤ o.reports
  /-- The tracked event is the last one, if any. -/
  last : s.track.win = 0 ∨ s.track.win = s.counted
  /-- The finding is of the tracked event. -/
  finding : s.finding ≠ 0 → s.finding = s.track.win
  /-- The daemon knows how many reports named it. -/
  count : s.track.win ≠ 0 → s.track.reports = s.namedBy s.track.win
  /-- A track without an event is empty. -/
  empty : s.track.win = 0 → s.track = {}
  /-- Nothing is forgotten. -/
  kept : NoEventForgotten c s
  /-- See `EndedIsDropped`. -/
  ended : s.track.ended → s.track.reports < c.reports
  /-- An ended finding stands no more. -/
  over : s.track.ended → s.finding = 0
  /-- A held report is of an event that happened. -/
  held : s.held.win ≤ s.counted
  /-- The pace is counted up to its limit. -/
  sinceEvent : s.sinceEvent ≤ c.every
  /-- So is that of the rate. -/
  sinceRate : s.sinceRate ≤ c.every
  /-- So are the reports. -/
  reports : s.track.reports ≤ c.reports
  /-- So is the history. -/
  capped : ∀ e, 1 ≤ e → e ≤ s.counted → s.namedBy e ≤ c.reports

theorem counted_write (s : State) (r : Report) : (write c s r).counted = s.counted := by
  unfold write State.counted; split <;> simp

/-- A report counts once for every event that it names, and for no other. -/
theorem namedBy_write (hw : c.writesSucceed = true) {s : State} {r : Report} {e : Nat} (h1 : 1 ≤ e)
    (h2 : e ≤ s.counted) :
    (write c s r).namedBy e = if e ∈ r.events then min (s.namedBy e + 1) c.reports else s.namedBy e := by
  have h : e - 1 < s.named.length := by unfold State.counted at h2; omega
  have h' : e - 1 + 1 = e := by omega
  simp [write, hw, State.namedBy, List.getD, h, h']

theorem mem_wins {l : List Owed} {e : Nat} : e ∈ wins l ↔ ∃ o ∈ l, o.win = e := by simp [wins]

theorem mem_oneMore (hc : c.countReplaced = true) {l : List Owed} {win : Nat} {o : Owed} :
    o ∈ oneMore c l win ↔
      (o ∈ l ∧ win < o.win) ∨ ∃ p ∈ l, p.win ≤ win ∧ p.reports + 1 < c.reports ∧ o = { p with reports := p.reports + 1 } := by
  simp only [oneMore, hc, ite_true, List.mem_filterMap]
  constructor
  · rintro ⟨p, hp, h⟩; grind
  · rintro (⟨h1, h2⟩ | ⟨p, hp, h1, h2, rfl⟩)
    · exact ⟨o, h1, by grind⟩
    · exact ⟨p, hp, by grind⟩

/-- Once enough reports named the tracked event, no earlier one is owed a report. -/
theorem Inv.previous_nil {s : State} (h : Inv c s) (hr : c.reports ≤ s.track.reports) : s.track.previous = [] := by
  cases hp : s.track.previous with
  | nil => rfl
  | cons o l =>
    have := h.owed o (by simp [hp]); have := h.ahead o (by simp [hp]); omega

theorem inv_init : Inv c (init c) := by
  constructor <;> simp [init, State.counted, NoEventForgotten]
  omega

/-- The invariant reads only this much of the state. -/
theorem Inv.congr' {s t : State} (h : Inv c s) (h1 : t.finding = s.finding) (h2 : t.track = s.track)
    (hc : t.counted = s.counted) (hn : ∀ e, 1 ≤ e → e ≤ s.counted → t.namedBy e = s.namedBy e)
    (h4 : t.held.win ≤ s.counted) (h5 : t.sinceEvent ≤ c.every) (h6 : t.sinceRate ≤ c.every) : Inv c t := by
  have := h.kept
  constructor <;> simp only [NoEventForgotten, Owes] at * <;> grind [Inv]

/-- The invariant reads only this much of the state. -/
theorem Inv.congr {s t : State} (h : Inv c s) (h1 : t.finding = s.finding) (h2 : t.track = s.track)
    (h3 : t.named = s.named) (h4 : t.held.win ≤ s.counted) (h5 : t.sinceEvent ≤ c.every)
    (h6 : t.sinceRate ≤ c.every) : Inv c t :=
  h.congr' h1 h2 (by simp [State.counted, h3]) (by simp [State.namedBy, h3]) h4 h5 h6

theorem inv_older {s : State} (h : Inv c s) : Inv c (older c s) := by
  have := h.held
  apply h.congr <;> simp [older] <;> grind

theorem inv_observe (hc : c.Contract) {s : State} (h : Inv c s) (sample : Sample) (rate : Bool)
    (ha : sample = .ends → s.finding ≠ 0) : Inv c (observe c s sample rate) := by
  have hr := hc.reports
  have hk := h.kept
  cases sample with
  | unchanged => exact h.congr rfl rfl rfl h.held h.sinceEvent h.sinceRate
  | ends =>
    have hne := ha rfl
    unfold observe; simp only [hc.keepEnded, true_and]
    split
    · constructor <;> simp only [NoEventForgotten, Owes, State.counted, State.namedBy] at * <;> grind [Inv, State.counted, State.namedBy]
    · have hp := h.previous_nil (by omega)
      constructor <;> simp only [NoEventForgotten, Owes, State.counted, State.namedBy, wins] at * <;> grind [Inv, State.counted, State.namedBy]
  | counted =>
    generalize ht : observe c s .counted rate = t
    have hcount : t.counted = s.counted + 1 := by subst ht; simp [State.counted, observe]
    have hn : ∀ e, 1 ≤ e → t.namedBy e = if e ≤ s.counted then s.namedBy e else 0 := by
      intro e he; subst ht; simp only [observe, State.namedBy, State.counted, List.getD]; grind
    have hprev : t.track.previous =
        if s.track.win ≠ 0 ∧ s.track.reports < c.reports then s.track.previous ++ [⟨s.track.win, s.track.reports⟩]
        else s.track.previous := by subst ht; simp [observe, replace, hc.keepReplaced, hc.countReplaced]
    have hnil : ¬ s.track.reports < c.reports → s.track.previous = [] := fun h' => h.previous_nil (by omega)
    have h1 : t.track.win = s.counted + 1 := by subst ht; rfl
    have h2 : t.track.reports = 0 := by subst ht; rfl
    have h3 : t.track.ended = false := by subst ht; rfl
    have h4 : t.finding = s.counted + 1 := by subst ht; rfl
    have h5 : t.held = s.held := by subst ht; rfl
    have h6 : t.sinceEvent = c.every := by subst ht; rfl
    have h7 : t.sinceRate = s.sinceRate := by subst ht; rfl
    clear ht
    have hkept : NoEventForgotten c t := by
      intro e he h1e hlt
      rw [hn e h1e] at hlt
      by_cases hes : e ≤ s.counted
      · right
        rw [mem_wins]
        rcases hk e hes h1e (by simpa [hes] using hlt) with hw | hw
        · exact ⟨⟨s.track.win, s.track.reports⟩, by grind [Inv], hw⟩
        · obtain ⟨o, ho, rfl⟩ := mem_wins.1 hw
          exact ⟨o, by grind, rfl⟩
      · left; omega
    constructor
    case kept => exact hkept
    all_goals grind [Inv]

/-- The track after a report of the tracked event. -/
theorem inv_acknowledge (hc : c.Contract) {s t : State} (h : Inv c s) (hw : s.track.win ≠ 0)
    (h1 : t.finding = s.finding) (h2 : t.track = s.track) (hcount : t.counted = s.counted)
    (h4 : t.held = s.held) (h6 : t.sinceRate ≤ c.every)
    (hn : ∀ e, 1 ≤ e → e ≤ s.counted → t.namedBy e =
      if e = s.track.win ∨ e ∈ wins s.track.previous then min (s.namedBy e + 1) c.reports else s.namedBy e) :
    Inv c (acknowledge c t) := by
  have hk := h.kept
  have hr := hc.reports
  have hall : ∀ o ∈ s.track.previous, o.win ≤ s.track.win := fun o ho => by have := h.older o ho; omega
  have hp : ∀ o, o ∈ oneMore c s.track.previous s.track.win ↔
      ∃ p ∈ s.track.previous, p.reports + 1 < c.reports ∧ o = { p with reports := p.reports + 1 } := by
    intro o; rw [mem_oneMore hc.countReplaced]; grind
  have hwins : ∀ o ∈ s.track.previous, o.win ∈ wins s.track.previous := fun o ho => mem_wins.2 ⟨o, ho, rfl⟩
  generalize hu : acknowledge c t = u
  have hcu : u.counted = s.counted := by subst hu; unfold acknowledge; dsimp only; split <;> exact hcount
  have hnu : ∀ e, u.namedBy e = t.namedBy e := by intro e; subst hu; unfold acknowledge; dsimp only; split <;> rfl
  have hfu : u.finding = s.finding := by subst hu; unfold acknowledge; dsimp only; split <;> exact h1
  have hhu : u.held = s.held := by subst hu; unfold acknowledge; dsimp only; split <;> exact h4
  have hsu : u.sinceRate ≤ c.every := by subst hu; unfold acknowledge; dsimp only; split <;> exact h6
  have heu : u.sinceEvent ≤ c.every := by subst hu; unfold acknowledge; dsimp only; split <;> simp
  have htu : u.track = if s.track.ended = true ∧ c.reports ≤ s.track.reports + 1 then {} else
      { s.track with reports := min (s.track.reports + 1) c.reports, previous := oneMore c s.track.previous s.track.win } := by
    subst hu; unfold acknowledge; simp only [h2]; grind
  clear hu
  have hcapped : ∀ e, 1 ≤ e → e ≤ u.counted → u.namedBy e ≤ c.reports := by
    intro e h1e he
    rw [hnu, hn e h1e (by omega)]
    have := h.capped e h1e (by omega)
    split <;> omega
  split at htu
  · have hkept : NoEventForgotten c u := by
      intro e he h1e hlt
      rw [hnu, hn e h1e (by omega)] at hlt
      have hlt' : s.namedBy e < c.reports := by split at hlt <;> omega
      have hcount := h.count hw
      rcases hk e (by omega) h1e hlt' with hw | hw
      · simp [← hw] at hlt; omega
      · obtain ⟨o, ho, rfl⟩ := mem_wins.1 hw
        have := h.exact o ho; have := h.ahead o ho
        simp [hw] at hlt; omega
    constructor
    case kept => exact hkept
    case capped => exact hcapped
    all_goals grind [Inv]
  · have hkept : NoEventForgotten c u := by
      intro e he h1e hlt
      rw [hnu, hn e h1e (by omega)] at hlt
      rcases hk e (by omega) h1e (by grind) with hw | hw
      · left; simpa [htu] using hw
      · right
        obtain ⟨o, ho, rfl⟩ := mem_wins.1 hw
        have h1 := h.exact o ho
        rw [htu, mem_wins]
        exact ⟨{ o with reports := o.reports + 1 }, (hp _).2 ⟨o, ho, by grind, rfl⟩, rfl⟩
    have hex : ∀ o ∈ s.track.previous, t.namedBy o.win = min (s.namedBy o.win + 1) c.reports := by
      intro o ho; rw [hn o.win (h.older o ho).1 (by have := h.older o ho; have := h.last; omega)]; simp [hwins o ho]
    constructor
    case kept => exact hkept
    case capped => exact hcapped
    all_goals grind [Inv]

/-- The track after a report of an event that a newer one replaced. -/
theorem inv_late (hc : c.Contract) {s t : State} (h : Inv c s) {win : Nat} (hle : win ≤ s.counted)
    (hne : win ≠ s.track.win) (h1 : t.finding = s.finding)
    (h2 : t.track = { s.track with previous := oneMore c s.track.previous win })
    (hcount : t.counted = s.counted) (h4 : t.held = s.held) (h5 : t.sinceEvent ≤ c.every) (h6 : t.sinceRate ≤ c.every)
    (hn : ∀ e, 1 ≤ e → e ≤ s.counted → t.namedBy e =
      if e = win ∨ (e ∈ wins s.track.previous ∧ e < win) then min (s.namedBy e + 1) c.reports else s.namedBy e) :
    Inv c t := by
  have hk := h.kept
  have hr := hc.reports
  have hp := fun o => mem_oneMore hc.countReplaced (l := s.track.previous) (win := win) (o := o)
  have hwins : ∀ o ∈ s.track.previous, o.win ∈ wins s.track.previous := fun o ho => mem_wins.2 ⟨o, ho, rfl⟩
  have hex : ∀ o ∈ s.track.previous, t.namedBy o.win =
      if o.win ≤ win then min (s.namedBy o.win + 1) c.reports else s.namedBy o.win := by
    intro o ho; rw [hn o.win (h.older o ho).1 (by have := h.older o ho; have := h.last; omega)]
    simp only [hwins o ho, true_and]; grind
  have hkept : NoEventForgotten c t := by
    intro e he h1e hlt
    rw [hn e h1e (by omega)] at hlt
    rcases hk e (by omega) h1e (by grind) with hw | hw
    · left; simpa [h2] using hw
    · right
      obtain ⟨o, ho, rfl⟩ := mem_wins.1 hw
      have h1 := h.exact o ho
      rw [h2, mem_wins]
      by_cases hlate : win < o.win
      · exact ⟨o, (hp _).2 (.inl ⟨ho, hlate⟩), rfl⟩
      · exact ⟨{ o with reports := o.reports + 1 }, (hp _).2 (.inr ⟨o, ho, by grind, by grind, rfl⟩), rfl⟩
  constructor
  case kept => exact hkept
  case empty =>
    intro h0
    have h3 := h.empty (by simpa [h2] using h0)
    simp [h2, h3, oneMore]
  all_goals grind [Inv]

/-- A report changes nothing but the history. -/
theorem write_frame (s : State) (r : Report) :
    (write c s r).finding = s.finding ∧ (write c s r).track = s.track ∧ (write c s r).held = s.held ∧
    (write c s r).sinceEvent = s.sinceEvent ∧ (write c s r).sinceRate = s.sinceRate ∧
    (write c s r).rebaseline = s.rebaseline ∧ (write c s r).failed = s.failed ∧ (write c s r).rate = s.rate := by
  unfold write; split <;> simp

theorem inv_resetRate {s : State} (h : Inv c s) (rate : Bool) :
    Inv c (if rate = true then { s with sinceRate := 0 } else s) := by
  split
  · exact h.congr rfl rfl rfl h.held h.sinceEvent (by simp)
  · exact h

/-- The report of an engine run keeps the invariant, also when it was held while a newer event came. -/
theorem inv_engineReport (hc : c.Contract) {s : State} (h : Inv c s) {win : Nat} (rate : Bool)
    (hwin : win ≤ s.counted) : Inv c (engineReport c s win rate) := by
  unfold engineReport
  simp only [hc.countHeld, hc.countReplaced, hc.matchWindow]
  apply inv_resetRate
  have hlast := h.last
  have hmem : ∀ e, e ∈ wins s.track.previous → e < s.track.win := by
    intro e he; obtain ⟨o, ho, rfl⟩ := mem_wins.1 he; exact (h.older o ho).2
  have hnamed (r : Report) (e : Nat) (h1 : 1 ≤ e) (h2 : e ≤ s.counted) := namedBy_write (c := c) hc.writesSucceed (r := r) h1 h2
  by_cases h0 : win = 0
  · simp only [h0]
    obtain ⟨f1, f2, f3, f4, f5, -⟩ := write_frame (c := c) s ⟨.engine, [], rate⟩
    simpa using h.congr' f1 f2 (counted_write ..) (by intro e h1 h2; simp [hnamed _ e h1 h2])
      (f3 ▸ h.held) (f4 ▸ h.sinceEvent) (f5 ▸ h.sinceRate)
  · by_cases h1 : win = s.track.win
    · have hne : s.track.win ≠ 0 := by omega
      obtain ⟨f1, f2, f3, f4, f5, -⟩ := write_frame (c := c) s ⟨.engine, (wins s.track.previous).filter (· < s.track.win) ++ [s.track.win], rate⟩
      simpa [h1, hne] using inv_acknowledge hc h hne f1 f2 (counted_write ..) f3 (f5 ▸ h.sinceRate)
        (by intro e h1 h2; rw [hnamed _ e h1 h2]; simp; grind)
    · obtain ⟨f1, f2, f3, f4, f5, -⟩ := write_frame (c := c) s ⟨.engine, (wins s.track.previous).filter (· < win) ++ [win], rate⟩
      simp [h0, h1]
      refine inv_late hc h hwin h1 f1 (by simp [f2]) (counted_write ..) f3 (f4 ▸ h.sinceEvent) (f5 ▸ h.sinceRate) ?_
      intro e h1 h2
      refine (hnamed _ e h1 h2).trans ?_
      simp; grind

theorem inv_passiveReport (hc : c.Contract) {s : State} (h : Inv c s) : Inv c (passiveReport c s) := by
  unfold passiveReport
  split
  · dsimp only
    apply inv_resetRate
    by_cases h0 : s.track.win = 0
    · obtain ⟨f1, f2, f3, f4, f5, -⟩ := write_frame (c := c) s ⟨.passive, [], s.rate⟩
      simpa [h0] using h.congr' f1 f2 (counted_write ..)
        (by intro e h1 h2; simp [namedBy_write hc.writesSucceed h1 h2]) (f3 ▸ h.held) (f4 ▸ h.sinceEvent) (f5 ▸ h.sinceRate)
    · obtain ⟨f1, f2, f3, f4, f5, -⟩ := write_frame (c := c) s ⟨.passive, wins s.track.previous ++ [s.track.win], s.rate⟩
      simpa [h0] using inv_acknowledge hc h h0 f1 f2 (counted_write ..) f3 (f5 ▸ h.sinceRate)
        (by intro e h1 h2; rw [namedBy_write hc.writesSucceed h1 h2]; simp; grind)
  · exact h

theorem inv_settle (hc : c.Contract) {s : State} (h : Inv c s) (idle : Bool) : Inv c (settle c s idle) := by
  unfold settle
  split
  · have h' : Inv c { s with held := {} } := h.congr rfl rfl rfl (by simp) h.sinceEvent h.sinceRate
    dsimp only; split
    · exact inv_engineReport hc h' _ h.held
    · exact h'
  · exact h

theorem inv_cleanPoll (hc : c.Contract) {s : State} (h : Inv c s) (idle starts : Bool) :
    Inv c (cleanPoll c s idle starts) := by
  have h1 := inv_settle hc h idle
  have hready : Inv c { settle c s idle with rebaseline := false } := h1.congr rfl rfl rfl h1.held h1.sinceEvent h1.sinceRate
  have hf : ∀ {t : State}, Inv c t → t.finding ≤ t.counted := by
    intro t ht; have := ht.finding; have := ht.last; omega
  unfold cleanPoll
  dsimp only
  split
  · unfold engineRun
    dsimp only
    have h2 : Inv c { settle c s idle with rebaseline := true } := h1.congr rfl rfl rfl h1.held h1.sinceEvent h1.sinceRate
    split
    · exact h1.congr rfl rfl rfl (hf h1) h1.sinceEvent h1.sinceRate
    · exact inv_engineReport hc h2 _ (hf h1)
  · split
    · exact hready
    · exact inv_passiveReport hc hready

theorem inv_failedPoll (hc : c.Contract) {s : State} (h : Inv c s) : Inv c (failedPoll c s) := by
  have h1 : Inv c { s with failed := true } := h.congr rfl rfl rfl h.held h.sinceEvent h.sinceRate
  unfold failedPoll
  dsimp only; split
  · exact inv_passiveReport hc h1
  · exact h1

/-- One tick keeps the invariant. -/
theorem inv_step (hc : c.Contract) {s t : State} {a : Action} (h : Inv c s) (hs : (system c).step s a = some t) :
    Inv c t := by
  simp only [system, Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  have h1 := inv_observe hc (inv_older h) a.sample a.rate ha.2.1
  unfold tick
  dsimp only; split
  · exact inv_failedPoll hc h1
  · exact inv_cleanPoll hc h1 ..
  · exact inv_cleanPoll hc h1 ..

/-- The invariant holds in every reachable state. -/
theorem inv_reachable (hc : c.Contract) {s : State} (h : (system c).Reachable s) : Inv c s :=
  (system c).invariant (I := Inv c) inv_init (fun _ _ _ hi hs => inv_step hc hi hs) h

/-! ## The properties that look at one tick -/

theorem engineReport_held (s : State) (win : Nat) (rate : Bool) :
    (engineReport c s win rate).held = s.held ∧ (engineReport c s win rate).failed = s.failed ∧
    (engineReport c s win rate).rebaseline = s.rebaseline ∧ (engineReport c s win rate).rate = s.rate ∧
    ∀ r ∈ (engineReport c s win rate).written, r ∈ s.written ∨ r.kind = .engine := by
  unfold engineReport acknowledge write
  dsimp only
  grind

theorem passiveReport_held (s : State) :
    (passiveReport c s).held = s.held ∧ (passiveReport c s).failed = s.failed ∧
    (passiveReport c s).rebaseline = s.rebaseline ∧ (passiveReport c s).rate = s.rate := by
  unfold passiveReport acknowledge write
  dsimp only
  grind

/-- After its report, nothing is due. -/
theorem not_due_passiveReport (he : 0 < c.every) (s : State) : ¬ Due c (passiveReport c s) := by
  by_cases hd : Due c s
  · unfold passiveReport acknowledge write Due
    grind
  · simp [passiveReport, hd]

theorem settle_frame (s : State) (idle : Bool) :
    (settle c s idle).failed = s.failed ∧ (settle c s idle).rate = s.rate ∧ ∀ r ∈ (settle c s idle).written, r ∈ s.written ∨ r.kind = .engine := by
  have he := engineReport_held (c := c)
  unfold settle
  grind

/-- The properties of the reports of a tick hold after every tick. -/
theorem tick_properties (hc : c.Contract) (s : State) (a : Action) :
    NothingOverdue c (tick c s a) ∧ HoldIsLimited c (tick c s a) ∧ HeldReportFirst c (tick c s a) := by
  have hnd := not_due_passiveReport (c := c) hc.every
  have hp := passiveReport_held (c := c)
  have ho : (observe c (older c s) a.sample a.rate).written = [] := by
    unfold observe older; grind
  generalize hs : observe c (older c s) a.sample a.rate = o at ho
  unfold tick
  simp only [hs]
  split
  · unfold failedPoll
    simp only [hc.holdFirst, hc.limitHold]
    split
    · rename_i hcond
      refine ⟨fun h => absurd h (hnd _), fun h => absurd h (hnd _), fun r _ _ => ?_⟩
      have := hp { o with failed := true }
      simp only [this]
      grind
    · refine ⟨?_, ?_, ?_⟩
      · intro _; left; grind
      · intro _ _; grind
      · intro r hr; simp [ho] at hr
  all_goals
    have hfail : o.failed = false := by subst hs; unfold observe older; grind
    have he := engineReport_held (c := c)
    have hset := settle_frame (c := c) o
    unfold cleanPoll engineRun
    simp only [hc.holdFirst]
    refine ⟨?_, ?_, ?_⟩
    · intro hdue; grind
    · intro _ hf; grind
    · intro r hr hk; grind

end Hostping.Passive
