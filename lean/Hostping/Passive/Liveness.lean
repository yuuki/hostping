import Hostping.Passive.Proofs

/-!
The proofs of the liveness theorems. Read `Theorems.lean` for what is proved.

An event that is still owed a report is named again within a bounded number of ticks that are not
stopped by a run or a failed poll: until then `sinceEvent` only grows, and once it is at its limit
the next such tick writes the report.
-/

namespace Hostping.Passive

variable {c : Config}

/-- From `s` to `t`, the reports of event `e` do not get fewer, and the pace is only reset by a
report that names it. -/
structure Mono (c : Config) (e : Nat) (s t : State) : Prop where
  /-- Events are not taken back. -/
  counted : s.counted ≤ t.counted
  /-- Nor are reports. -/
  named : s.namedBy e ≤ t.namedBy e
  /-- The pace is only reset by a report of the event. -/
  pace : s.namedBy e < c.reports → t.namedBy e = s.namedBy e → s.sinceEvent ≤ t.sinceEvent

theorem Mono.refl (e : Nat) (s : State) : Mono c e s s := ⟨by omega, by omega, fun _ _ => by omega⟩

theorem Mono.trans {e : Nat} {s t u : State} (h : Mono c e s t) (h' : Mono c e t u) : Mono c e s u := by
  obtain ⟨_, _, _⟩ := h; obtain ⟨_, _, _⟩ := h'
  constructor <;> grind

theorem Mono.same {e : Nat} {s t : State} (h1 : t.named = s.named) (h2 : s.sinceEvent ≤ t.sinceEvent) :
    Mono c e s t := by
  have h3 : t.counted = s.counted := by simp [State.counted, h1]
  have h4 : t.namedBy e = s.namedBy e := by simp [State.namedBy, h1]
  constructor <;> omega

/-- An event that is owed a report is the tracked one or came before it. -/
theorem Inv.owes_le {s : State} (h : Inv c s) {e : Nat} (ho : Owes s e) : e ≤ s.track.win := by
  rcases ho with h1 | h1
  · omega
  · obtain ⟨o, ho, rfl⟩ := mem_wins.1 h1; have := h.older o ho; omega

theorem acknowledge_named (s : State) : (acknowledge c s).named = s.named := by
  unfold acknowledge; dsimp only; split <;> rfl

theorem mono_engineReport (hc : c.Contract) {s : State} (h : Inv c s) (win : Nat) (rate : Bool) {e : Nat} (h1 : 1 ≤ e)
    (h2 : e ≤ s.counted) : Mono c e s (engineReport c s win rate) := by
  have hcap := h.capped e h1 h2
  have hown := h.kept e h2 h1
  have hmem : ∀ e, e ∈ wins s.track.previous → e < s.track.win := by
    intro e he; obtain ⟨o, ho, rfl⟩ := mem_wins.1 he; exact (h.older o ho).2
  generalize hr : (⟨.engine, (if (win ≠ 0 ∧ win = s.track.win) ∨ (win ≠ 0 ∧ win ≠ s.track.win ∧ c.countHeld ∧ c.countReplaced)
    then (wins s.track.previous).filter (· < win) else []) ++ (if win = 0 then [] else [win]), rate⟩ : Report) = r
  have hn := namedBy_write hc.writesSucceed (r := r) h1 h2
  have hk := counted_write (c := c) s r
  have hf := write_frame (c := c) s r
  generalize ht : engineReport c s win rate = t
  have h3 : t.named = (write c s r).named := by
    subst ht; unfold engineReport; dsimp only; rw [hr]
    grind [acknowledge_named]
  have h4 : t.sinceEvent < s.sinceEvent → win ≠ 0 ∧ win = s.track.win := by
    subst ht; unfold engineReport acknowledge; simp only [hc.matchWindow]; rw [hr]; grind
  have h5 : t.counted = s.counted := by simp only [State.counted, h3] at hk ⊢; exact hk
  have h6 : t.namedBy e = (write c s r).namedBy e := by simp [State.namedBy, h3]
  refine ⟨by omega, by rw [h6, hn]; split <;> omega, ?_⟩
  intro hlt heq
  rw [h6, hn] at heq
  have hno : e ∉ r.events := by intro hin; simp [hin] at heq; omega
  apply Nat.le_of_not_lt
  intro hlow
  obtain ⟨h7, h8⟩ := h4 hlow
  apply hno
  subst hr
  rcases hown hlt with h9 | h9
  · simp [← h9, h8]; grind
  · have := hmem e h9; simp [h7, h9]; grind

theorem mono_passiveReport (hc : c.Contract) {s : State} (h : Inv c s) {e : Nat} (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Mono c e s (passiveReport c s) ∧
    (s.namedBy e < c.reports → s.sinceEvent = c.every → s.namedBy e < (passiveReport c s).namedBy e) := by
  by_cases hd : Due c s
  · have hcap := h.capped e h1 h2
    have hown := h.kept e h2 h1
    have hle := h.owes_le (e := e)
    generalize hr : (⟨.passive, if s.track.win ≠ 0 then wins s.track.previous ++ [s.track.win] else [], s.rate⟩ : Report) = r
    have hn := namedBy_write hc.writesSucceed (r := r) h1 h2
    have hk := counted_write (c := c) s r
    generalize ht : passiveReport c s = t
    have h3 : t.named = (write c s r).named := by
      subst ht; unfold passiveReport; simp only [hd, ite_true]; rw [hr]
      grind [acknowledge_named]
    have h5 : t.counted = s.counted := by simp only [State.counted, h3] at hk ⊢; exact hk
    have h6 : t.namedBy e = (write c s r).namedBy e := by simp [State.namedBy, h3]
    have h7 : s.namedBy e < c.reports → s.namedBy e < t.namedBy e := by
      intro hlt
      have hin : e ∈ r.events := by
        have := hle (hown hlt)
        have h0 : s.track.win ≠ 0 := by omega
        subst hr; rcases hown hlt with h9 | h9 <;> simp [h0, h9] <;> omega
      rw [h6, hn]; simp [hin]; omega
    exact ⟨⟨by omega, by rw [h6, hn]; split <;> omega, fun hlt heq => by have := h7 hlt; omega⟩, fun hlt _ => h7 hlt⟩
  · refine ⟨by simpa [passiveReport, hd] using Mono.refl e s, fun hlt hs => absurd (.inl ⟨?_, hs⟩) hd⟩
    have := h.owes_le (h.kept e h2 h1 hlt); omega

theorem mono_observe {s : State} (hs : s.sinceEvent ≤ c.every) (sample : Sample) (rate : Bool) {e : Nat} (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Mono c e s (observe c s sample rate) := by
  have h3 : e - 1 < s.named.length := by unfold State.counted at h2; omega
  unfold observe
  cases sample with
  | unchanged => exact .same rfl (Nat.le_refl _)
  | ends => dsimp only; split <;> exact .same rfl (by simp [hs])
  | counted =>
    constructor
    · simp [State.counted]
    · simp [State.namedBy, List.getElem?_append, h3]
    · intros; exact hs

theorem mono_settle (hc : c.Contract) {s : State} (h : Inv c s) (idle : Bool) {e : Nat} (h1 : 1 ≤ e)
    (h2 : e ≤ s.counted) : Mono c e s (settle c s idle) := by
  have h' : Inv c { s with held := {} } := h.congr rfl rfl rfl (by simp) h.sinceEvent h.sinceRate
  unfold settle
  dsimp only
  split
  · split
    · exact Mono.trans (t := { s with held := {} }) (.same rfl (Nat.le_refl _)) (mono_engineReport hc h' _ _ h1 h2)
    · exact .same rfl (Nat.le_refl _)
  · exact .refl ..

/-- One tick: reports are not taken back, and `sinceEvent` grows unless a report names the event. -/
theorem mono_tick (hc : c.Contract) {s t : State} {a : Action} (h : Inv c s) (hs : (system c).step s a = some t) {e : Nat}
    (h1 : 1 ≤ e) (h2 : e ≤ s.counted) :
    Mono c e (older c s) t ∧
    (s.rebaseline = false → a.poll ≠ .fails → a.starts = false → s.namedBy e < c.reports → c.every ≤ s.sinceEvent + 1 →
      s.namedBy e < t.namedBy e) := by
  simp only [system, Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  have ho := inv_older h
  have hi := inv_observe hc ho a.sample a.rate ha.2.1
  have hm := mono_observe ho.sinceEvent a.sample a.rate h1 (show e ≤ (older c s).counted from h2)
  have h2o : e ≤ (observe c (older c s) a.sample a.rate).counted := Nat.le_trans h2 hm.counted
  have hreb : (observe c (older c s) a.sample a.rate).rebaseline = s.rebaseline := by
    unfold observe older; grind
  unfold tick
  dsimp only
  generalize observe c (older c s) a.sample a.rate = o at hi hm h2o hreb ⊢
  have hclean : ∀ idle, Mono c e o (cleanPoll c o idle a.starts) ∧
      (o.rebaseline = false → a.starts = false → o.namedBy e < c.reports → o.sinceEvent = c.every →
        o.namedBy e < (cleanPoll c o idle a.starts).namedBy e) := by
    intro idle
    have hs1 := inv_settle hc hi idle
    have hm1 := mono_settle hc hi idle h1 h2o
    have h2s : e ≤ (settle c o idle).counted := Nat.le_trans h2o hm1.counted
    have hheld : o.rebaseline = false → (settle c o idle).held.held = false := by
      intro hb; have := engineReport_held (c := c) { o with held := {} }; unfold settle; grind
    unfold cleanPoll
    dsimp only
    generalize settle c o idle = x at hs1 hm1 h2s hheld
    have hready : Inv c { x with rebaseline := false } := hs1.congr rfl rfl rfl hs1.held hs1.sinceEvent hs1.sinceRate
    have hp := mono_passiveReport hc hready h1 h2s
    have hm2 : Mono c e o { x with rebaseline := false } := hm1.trans (.same rfl (Nat.le_refl _))
    split
    · rename_i hst
      refine ⟨hm1.trans ?_, fun _ h => by simp [h] at hst⟩
      unfold engineRun
      dsimp only
      split
      · exact .same rfl (Nat.le_refl _)
      · exact Mono.trans (t := { x with rebaseline := true }) (.same rfl (Nat.le_refl _)) (mono_engineReport hc
          (s := { x with rebaseline := true }) (hs1.congr rfl rfl rfl hs1.held hs1.sinceEvent hs1.sinceRate) _ _ h1 h2s)
    · split
      · rename_i hheld'
        exact ⟨hm2, fun h => by simp [hheld h] at hheld'⟩
      · refine ⟨hm2.trans hp.1, fun _ _ hlt hev => ?_⟩
        by_cases heq : x.namedBy e = o.namedBy e
        · have := hm1.pace hlt heq
          have := hp.2 (by show x.namedBy e < _; omega) (by have := hs1.sinceEvent; show x.sinceEvent = _; omega)
          have h3 : ({ x with rebaseline := false } : State).namedBy e = x.namedBy e := rfl
          omega
        · have := hm1.named; have := hp.1.named
          have h3 : ({ x with rebaseline := false } : State).namedBy e = x.namedBy e := rfl
          omega
  have hfin : ∀ idle, Mono c e (older c s) (cleanPoll c o idle a.starts) ∧
      (s.rebaseline = false → a.starts = false → s.namedBy e < c.reports → c.every ≤ s.sinceEvent + 1 →
        s.namedBy e < (cleanPoll c o idle a.starts).namedBy e) := by
    intro idle
    refine ⟨hm.trans (hclean idle).1, fun hb hst hlt hev => ?_⟩
    have hsame : (older c s).namedBy e = s.namedBy e := rfl
    have hfull : (older c s).sinceEvent = c.every := by simp [older]; omega
    by_cases heq : o.namedBy e = s.namedBy e
    · have := hm.pace hlt heq
      have := (hclean idle).2 (by rw [hreb, hb]) hst (by omega) (by have := hi.sinceEvent; omega)
      omega
    · have := hm.named; have := (hclean idle).1.named; omega
  split
  · rename_i hpoll
    refine ⟨hm.trans ?_, fun _ h => absurd hpoll h⟩
    have hf : Inv c { o with failed := true } := hi.congr rfl rfl rfl hi.held hi.sinceEvent hi.sinceRate
    have hsame : Mono c e o { o with failed := true } := .same rfl (Nat.le_refl _)
    unfold failedPoll
    dsimp only
    split
    · exact hsame.trans (mono_passiveReport hc hf h1 h2o).1
    · exact hsame
  · exact ⟨(hfin true).1, fun hb _ => (hfin true).2 hb⟩
  · exact ⟨(hfin false).1, fun hb _ => (hfin false).2 hb⟩

/-- A step of an execution: it stutters, or it is a tick. -/
theorem mono_steps (hc : c.Contract) (x : (system c).Execution) {ev n : Nat} (h1 : 1 ≤ ev) (h2 : ev ≤ (x.state n).counted)
    (k : Nat) : Mono c ev (x.state n) (x.state (n + k)) := by
  induction k with
  | zero => exact .refl ..
  | succ k ih =>
    refine ih.trans ?_
    have hinv := inv_reachable hc (x.reachable (n + k))
    rcases x.steps (n + k) with h | ⟨a, h⟩
    · rw [← Nat.add_assoc, h]; exact .refl ..
    · have := (mono_tick hc hinv h h1 (Nat.le_trans h2 ih.counted)).1
      have hs := hinv.sinceEvent
      exact Mono.trans (t := older c (x.state (n + k))) (.same rfl (by simp [older]; omega)) this

/-- If a measure of the state only falls, unless a report names the event, and falls again and again,
then every event is named often enough. -/
theorem named_of_measure (hc : c.Contract) (x : (system c).Execution) (d : State → Nat) (N : Nat) (Q : Nat → Prop)
    (often : ∀ n, ∃ m, n ≤ m ∧ Q m)
    (step : ∀ m ev, N ≤ m → 1 ≤ ev → ev ≤ (x.state m).counted → (x.state m).namedBy ev < c.reports →
      (x.state (m + 1)).namedBy ev = (x.state m).namedBy ev →
      d (x.state (m + 1)) ≤ d (x.state m) ∧ (Q m → d (x.state (m + 1)) < d (x.state m))) : EveryEventNamed x := by
  intro ev h1
  suffices h : ∀ n, N ≤ n → ev ≤ (x.state n).counted → ∃ m, n ≤ m ∧ c.reports ≤ (x.state m).namedBy ev by
    intro n h2
    obtain ⟨m, h3, h4⟩ := h (n + N) (by omega) (Nat.le_trans h2 (mono_steps hc x h1 h2 N).counted)
    exact ⟨m, by omega, h4⟩
  intro n hN h2
  -- Lexicographic: the reports that are missing, then the measure, then the steps until it falls.
  generalize hk : c.reports - (x.state n).namedBy ev = k
  generalize hd : d (x.state n) = e
  obtain ⟨m, hm, hq⟩ := often n
  generalize hl : m - n = l
  induction k using Nat.strongRecOn generalizing n m e l with
  | ind k ihk =>
    induction e using Nat.strongRecOn generalizing n m l with
    | ind e ihe =>
      induction l generalizing n with
      | zero =>
        by_cases hlt : (x.state n).namedBy ev < c.reports
        · have hmono := mono_steps hc x h1 h2 1
          have h3 := Nat.le_trans h2 hmono.counted
          obtain ⟨m', hm', hq'⟩ := often (n + 1)
          have hnm : m = n := by omega
          subst hnm
          have : ∃ i, m + 1 ≤ i ∧ c.reports ≤ (x.state i).namedBy ev := by
            by_cases heq : (x.state (m + 1)).namedBy ev = (x.state m).namedBy ev
            · have := (step m ev hN h1 h2 hlt heq).2 hq
              exact ihe _ (by omega) (m + 1) (by omega) h3 (by omega) rfl m' hm' hq' _ rfl
            · have := hmono.named
              exact ihk _ (by omega) (m + 1) (by omega) h3 rfl _ rfl m' hm' hq' _ rfl
          obtain ⟨i, h4, h5⟩ := this
          exact ⟨i, by omega, h5⟩
        · exact ⟨n, Nat.le_refl _, by omega⟩
      | succ l ihl =>
        by_cases hlt : (x.state n).namedBy ev < c.reports
        · have hmono := mono_steps hc x h1 h2 1
          have h3 := Nat.le_trans h2 hmono.counted
          have : ∃ i, n + 1 ≤ i ∧ c.reports ≤ (x.state i).namedBy ev := by
            by_cases heq : (x.state (n + 1)).namedBy ev = (x.state n).namedBy ev
            · have := (step n ev hN h1 h2 hlt heq).1
              by_cases hsame : d (x.state (n + 1)) = e
              · exact ihl (n + 1) (by omega) h3 (by omega) hsame (by omega) (by omega)
              · exact ihe _ (by omega) (n + 1) (by omega) h3 (by omega) rfl m (by omega) hq _ rfl
            · have := hmono.named
              exact ihk _ (by omega) (n + 1) (by omega) h3 rfl _ rfl m (by omega) hq _ rfl
          obtain ⟨i, h4, h5⟩ := this
          exact ⟨i, by omega, h5⟩
        · exact ⟨n, Nat.le_refl _, by omega⟩

/-! ### Which ticks are possible, and what they leave -/

theorem step_eq {s t : State} {a : Action} (hs : (system c).step s a = some t) : Allowed c s a ∧ t = tick c s a := by
  simp only [system, Option.ite_none_right_eq_some, Option.some.injEq] at hs
  exact ⟨hs.1, hs.2.symm⟩

/-- A tick without a new sample is always possible. -/
theorem step_of_allowed (s : State) (a : Action) (h1 : a.sample = .unchanged)
    (h2 : a.starts = true → a.poll ≠ .fails ∧ s.rebaseline = false) : (system c).step s a = some (tick c s a) := by
  have : Allowed c s a := ⟨by simp [h1], by simp [h1], by simpa using h2⟩
  simp [system, this]

theorem observe_frame (s : State) (a : Action) :
    (observe c (older c s) a.sample a.rate).rate = a.rate ∧ (observe c (older c s) a.sample a.rate).failed = false ∧
    (observe c (older c s) a.sample a.rate).rebaseline = s.rebaseline ∧
    (observe c (older c s) a.sample a.rate).held = (older c s).held := by
  unfold observe older; grind

/-- What a tick does to the parts of the state that no report touches. -/
theorem tick_frame (s : State) (a : Action) :
    (tick c s a).rate = a.rate ∧ ((tick c s a).failed = true ↔ a.poll = .fails) ∧
    (a.poll = .fails → (tick c s a).held = (older c s).held) ∧
    (a.poll ≠ .fails → (tick c s a).rebaseline = a.starts) := by
  have he := engineReport_held (c := c)
  have hp := passiveReport_held (c := c)
  have hset := settle_frame (c := c)
  have ho := observe_frame (c := c) s a
  unfold tick
  generalize observe c (older c s) a.sample a.rate = o at ho
  unfold failedPoll cleanPoll engineRun
  grind

/-- Flipping the rate of the other link changes the state, so such a tick is no stutter. -/
theorem tick_ne (s : State) (a : Action) (h : a.rate = !s.rate) : tick c s a ≠ s := by
  intro heq; have := (tick_frame (c := c) s a).1; rw [heq, h] at this; simp at this

/-- A tick that fails writes the passive report that is due unless a held report is fresh. -/
theorem failed_tick (hc : c.Contract) {s : State} {a : Action} (h : Inv c s) (ha : Allowed c s a) (hf : a.poll = .fails)
    {e : Nat} (h1 : 1 ≤ e) (h2 : e ≤ s.counted) (hlt : s.namedBy e < c.reports) (hev : c.every ≤ s.sinceEvent + 1)
    (hh : s.held.held = false ∨ c.holdLimit ≤ s.held.age + 1) : s.namedBy e < (tick c s a).namedBy e := by
  have ho := inv_older h
  have hi := inv_observe hc ho a.sample a.rate ha.2.1
  have hm := mono_observe ho.sinceEvent a.sample a.rate h1 (show e ≤ (older c s).counted from h2)
  have hheld := (observe_frame (c := c) s a).2.2.2
  have h2o : e ≤ (observe c (older c s) a.sample a.rate).counted := Nat.le_trans h2 hm.counted
  have hsame : (older c s).namedBy e = s.namedBy e := rfl
  have hfull : (older c s).sinceEvent = c.every := by simp [older]; omega
  unfold tick
  simp only [hf]
  generalize observe c (older c s) a.sample a.rate = o at hi hm h2o hheld ⊢
  have hf' : Inv c { o with failed := true } := hi.congr rfl rfl rfl hi.held hi.sinceEvent hi.sinceRate
  have hp := mono_passiveReport hc hf' h1 h2o
  have hcond : (!o.held.held) = true ∨ (!c.holdFirst) = true ∨ (c.limitHold = true ∧ o.held.age ≥ c.holdLimit) := by
    rw [hheld]; simp only [older, hc.limitHold]; grind
  unfold failedPoll
  simp only [hcond, ite_true]
  have hn : ({ o with failed := true } : State).namedBy e = o.namedBy e := rfl
  have h3 := hp.1.named; have h4 := hm.named
  by_cases heq : o.namedBy e = s.namedBy e
  · have := hm.pace (by omega) (by omega)
    have := hp.2 (by omega) (by have := hi.sinceEvent; show o.sinceEvent = _; omega)
    omega
  · omega

/-! ### The theorems -/

theorem good_enabled (s : State) : TransitionSystem.Enabled (GoodTick c) s :=
  ⟨_, ⟨⟨.unchanged, !s.rate, .hostBusy, false⟩, by simp, step_of_allowed _ _ rfl (by simp)⟩, tick_ne _ _ rfl⟩

theorem quiet_enabled (s : State) (h : s.rebaseline = false) : TransitionSystem.Enabled (QuietTick c) s :=
  ⟨_, ⟨⟨.unchanged, !s.rate, .hostBusy, false⟩, h, by simp, rfl, step_of_allowed _ _ rfl (by simp)⟩, tick_ne _ _ rfl⟩

theorem every_event_named (hc : c.Contract) (x : (system c).Execution) (h1 : PollsSucceed x) (h2 : RunsPause x) :
    EveryEventNamed x := by
  have hgood : ∀ n, ∃ m, n ≤ m ∧ x.Takes (GoodTick c) m := fun n => h1 n fun m _ => good_enabled _
  have hquiet := h2 fun n => by
    obtain ⟨m, hm, ⟨a, hp, hs⟩, -⟩ := hgood n
    obtain ⟨ha, ht⟩ := step_eq hs
    by_cases hst : a.starts = true
    · exact ⟨m, hm, quiet_enabled _ (by simpa using (ha.2.2 hst).2)⟩
    · refine ⟨m + 1, by omega, quiet_enabled _ ?_⟩
      have := (tick_frame (c := c) (x.state m) a).2.2.2 hp
      rw [← ht] at this; simpa [this] using hst
  refine named_of_measure hc x (fun s => c.every - s.sinceEvent) 0 _ hquiet ?_
  intro m ev _ h1 h2 hlt heq
  have hinv := inv_reachable hc (x.reachable m)
  refine ⟨?_, fun hq => ?_⟩
  · have := (mono_steps hc x h1 h2 1).pace hlt heq; omega
  · obtain ⟨⟨a, hb, hp, hst, hs⟩, -⟩ := hq
    have ht := mono_tick hc hinv hs h1 h2
    have hpace := ht.1.pace hlt heq
    have : ¬ c.every ≤ (x.state m).sinceEvent + 1 := fun h => by have := ht.2 hb hp hst hlt h; omega
    simp only [older] at hpace
    omega

theorem named_when_polls_fail (hc : c.Contract) (x : (system c).Execution) (h1 : LoopRuns x) (h2 : PollsFail x) :
    EveryEventNamed x := by
  have hloop : ∀ n, ∃ m, n ≤ m ∧ x.Takes (system c).Next m := fun n => h1 n fun m _ => by
    obtain ⟨t, ⟨a, -, hs⟩, hne⟩ := good_enabled (c := c) (x.state m)
    exact ⟨t, ⟨a, hs⟩, hne⟩
  obtain ⟨N, hN⟩ := h2
  let wait (s : State) := if s.held.held then c.holdLimit - s.held.age else 0
  refine named_of_measure hc x (fun s => (c.every - s.sinceEvent) + wait s) N _ hloop ?_
  intro m ev hm h1 h2 hlt heq
  have hinv := inv_reachable hc (x.reachable m)
  -- Every step from here on is a tick whose poll fails.
  have hstep : ∀ a, (system c).step (x.state m) a = some (x.state (m + 1)) →
      (c.every - (x.state (m + 1)).sinceEvent) + wait (x.state (m + 1)) <
      (c.every - (x.state m).sinceEvent) + wait (x.state m) := by
    intro a hs
    obtain ⟨ha, ht⟩ := step_eq hs
    have hfr := tick_frame (c := c) (x.state m) a
    rw [← ht] at hfr
    have hf := hfr.2.1.1 (hN (m + 1) (by omega))
    have hheld := hfr.2.2.1 hf
    have hpace := (mono_tick hc hinv hs h1 h2).1.pace hlt heq
    have hnot := fun h3 h4 => failed_tick hc hinv ha hf h1 h2 hlt h3 h4
    rw [← ht, heq] at hnot
    simp only [older] at hpace
    have hw : wait (x.state (m + 1)) = if (x.state m).held.held then c.holdLimit - min ((x.state m).held.age + 1) c.holdLimit else 0 := by
      simp only [wait, hheld, older]; grind
    rw [hw]
    simp only [wait]
    grind
  refine ⟨?_, fun ⟨⟨a, hs⟩, _⟩ => hstep a hs⟩
  rcases x.steps m with h | ⟨a, hs⟩
  · rw [h]; exact Nat.le_refl _
  · exact Nat.le_of_lt (hstep a hs)

end Hostping.Passive
