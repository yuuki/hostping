import Hostping.LtsProofs
import Hostping.IdleRun.Properties

/-! # Safety of the streaks across idle-mode runs and restarts

For any `--flap-window` and `--idle-interval`. Only the idle cadence needs a window of at
least one run, and a daemon that is never killed. -/

namespace Hostping.IdleRun

/-- The inductive invariant, also when the daemon can be killed. -/
structure Inv (c : Config) (s : State) : Prop where
  streak : s.up = true → s.held.held = false → s.streak = s.evidence
  down : s.up = false → s.streak = 0
  heldUp : s.held.held = true → s.up = true
  heldBefore : s.held.held = true → s.held.before = s.evidence
  heldStreak : s.held.held = true → s.streak = count c s.evidence s.heldReading
  heldFlapping : s.held.held = true → s.held.flapping = true → c.flap ≤ count c s.evidence s.heldReading
  heldAge : s.held.age ≤ c.old
  curUpdated : s.cur.updated ≤ c.old
  curIdle : s.cur.lastIdle ≤ c.old
  fileUpdated : s.file.updated ≤ c.old
  fileIdle : s.file.lastIdle ≤ c.old
  file : s.file.present = true → s.file.thisBoot = true →
    s.file.streak = s.evidence ∨ min s.file.updated s.file.lastIdle = c.old
  judged : s.misjudged = false
  written : ∀ r ∈ s.written, r.flapping = true → c.flap ≤ s.evidence
  restored : ∀ age ∈ s.restored, age ≤ c.maxAge

/-- And for the idle cadence, when the daemon is never killed. -/
structure Cadence (c : Config) (s : State) : Prop where
  kept : s.early = false
  run : s.sinceRun ≤ c.interval
  idle : s.up = true → s.sinceIdle ≤ s.sinceRun
  down : s.up = false → s.sinceIdle = c.interval ∧ s.cur.lastIdle = c.old
  heldIdle : s.held.held = true → s.held.trigger = .idle → min s.held.age c.interval ≤ s.sinceRun
  cur : s.up = true → ¬ (s.held.held = true ∧ s.held.trigger = .idle) →
    min s.cur.lastIdle c.interval ≤ s.sinceRun
  /-- The file on disk, when no later write is due. -/
  file : s.up = false ∨ (s.dirty = false ∧ s.held.held = false) →
    if s.file.present ∧ s.file.thisBoot then min s.file.lastIdle c.interval ≤ s.sinceRun
    else s.sinceRun = c.interval

variable {c : Config} {s : State}

theorem Inv.older (i : Inv c s) : Inv c (older c s) := by
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  constructor <;> simp only [IdleRun.older, olderFile] <;> grind

theorem Inv.settle (hc : c.Contract) (i : Inv c s) (w : s.written = []) (p : Poll) : Inv c (settle c s p true) := by
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  obtain ⟨_, _, hs, hr, _, _, _, _, hi⟩ := hc
  unfold IdleRun.settle
  split
  · constructor <;> assumption
  · constructor <;> simp only [save] <;> grind

theorem Inv.engineRun (hc : c.Contract) (i : Inv c s) (up : s.up = true) (nh : s.held.held = false)
    (t : Trigger) (idle : Bool) (w : idle = true ∨ s.written = []) (r : Reading) :
    Inv c (engineRun c s t idle r true) := by
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  obtain ⟨_, hh, _⟩ := hc
  have e := h1 up nh
  unfold IdleRun.engineRun
  cases t <;> cases r <;> cases idle <;> simp only [save, count] <;> constructor <;> grind [count]

theorem Inv.ended {c : Config} {s : State} (i : Inv c s) : Inv c (ended c s) := by
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  constructor <;> simp only [IdleRun.ended, noFile] <;> grind

theorem Inv.newStep {c : Config} {s : State} (i : Inv c s) : Inv c (newStep s) := by
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  constructor <;> simp only [IdleRun.newStep] <;> grind

/-! ### What a settled report leaves behind -/

theorem settle_up (p : Poll) (ok : Bool) : (settle c s p ok).up = s.up := by
  unfold settle; split <;> simp [save]

theorem settle_cleared (r : s.rebaseline = false) (p : Poll) (ok : Bool) :
    (settle c s p ok).held.held = false := by
  unfold settle; simp only [r, Bool.and_false, Bool.or_false]
  split
  · simp_all
  · simp [save]

/-- A report was written only on an idle host, and by a clean poll. -/
theorem settle_written (hc : c.Contract) (w : s.written = []) (p : Poll) (ok : Bool) :
    (settle c s p ok).written = [] ∨
      (p = .hostIdle ∧ s.held.held = true ∧ s.rebaseline = false ∧
        (settle c s p ok).written = [⟨true, s.held.flapping⟩]) := by
  obtain ⟨_, _, hs, _, _, _, _, _, hi⟩ := hc
  unfold settle; simp only [hs, hi, save, w]
  grind

theorem engineRun_written (hc : c.Contract) (t : Trigger) (idle : Bool) (r : Reading) (ok : Bool) :
    (engineRun c s t idle r ok).written.countP (·.idle) = s.written.countP (·.idle) := by
  obtain ⟨_, hh, _⟩ := hc
  unfold engineRun
  cases t <;> cases r <;> cases idle <;> simp [save, hh] <;> split <;> simp

theorem Inv.tick (hc : c.Contract) (i : Inv c s) (up : s.up = true) (p : Poll) (alarm : Bool) (r : Reading) :
    Inv c (tick c s p alarm r true) ∧
      (tick c s p alarm r true).written.countP (·.idle)
        ≤ if s.held.held && !s.rebaseline && p == .hostIdle then 1 else 0 := by
  have io := i.older
  have wo : (IdleRun.older c s).written = [] := rfl
  have uo : (IdleRun.older c s).up = true := up
  have ro : (IdleRun.older c s).rebaseline = s.rebaseline := rfl
  have ho : (IdleRun.older c s).held.held = s.held.held := by unfold IdleRun.older; simp only; split <;> simp_all
  simp only [IdleRun.tick]
  generalize IdleRun.older c s = o at *
  have is := io.settle hc wo p
  have us := (settle_up (c := c) (s := o) p true).trans uo
  have ws := settle_written (c := c) hc wo p true
  split
  · exact ⟨io, by simp [wo]⟩
  · split
    · rename_i rb
      refine ⟨?_, ?_⟩
      · obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := is
        constructor <;> assumption
      · rcases ws with h | h
        · simp [h]
        · simp [h.2.2.1] at rb
    · rename_i rb
      have cs := settle_cleared (c := c) (s := o) (by simpa using rb) p true
      have cnt : (IdleRun.settle c o p true).written.countP (·.idle)
          ≤ if s.held.held && !s.rebaseline && p == .hostIdle then 1 else 0 := by
        rcases ws with h | h
        · simp [h]
        · rw [h.2.2.2, h.1]; simp [← ho, h.2.1, ← ro, h.2.2.1]
      split
      · refine ⟨is.engineRun hc us cs _ _ ?_ _, by rw [engineRun_written hc]; exact cnt⟩
        rcases ws with h | h
        · exact .inr h
        · exact .inl (by simp [h.1])
      · split
        · exact ⟨is.engineRun hc us cs _ _ (.inl rfl) _, by rw [engineRun_written hc]; exact cnt⟩
        · exact ⟨is, cnt⟩

theorem Inv.stop (hc : c.Contract) (i : Inv c s) (up : s.up = true) : Inv c (stop c s true) := by
  have j := i.newStep
  have uo : (IdleRun.newStep s).up = true := up
  simp only [IdleRun.stop]
  generalize IdleRun.newStep s = o at *
  apply Inv.ended
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := j
  obtain ⟨_, _, _, _, hs, _⟩ := hc
  split <;> constructor <;> simp only [save] <;> grind

/-- What holds of a daemon that is down. -/
theorem Inv.start (hc : c.Contract) (i : Inv c s) (down : s.up = false) (reboot : Bool) :
    Inv c (start c s reboot) := by
  have nh : s.held.held = false := by
    cases h : s.held.held
    · rfl
    · have := i.heldUp h; simp_all
  obtain ⟨h1, h0, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := i
  obtain ⟨_, _, _, _, _, _, hb, ha, _⟩ := hc
  have old : c.old = c.maxAge + 1 := rfl
  cases reboot <;> simp only [IdleRun.start, IdleRun.newStep, hb, ha] <;> constructor <;> grind

theorem Inv.init (c : Config) : Inv c (init c) := by
  constructor <;> simp [IdleRun.init, noFile]

theorem Inv.next (hc : c.Contract) (i : Inv c s) {a : Action} {t : State} (h : next c s a = some t) :
    Inv c t := by
  have sf := hc.1
  cases a with
  | tick p alarm r ok =>
    simp only [IdleRun.next, sf, Bool.or_false] at h
    split at h
    · rename_i g
      simp only [Bool.and_eq_true] at g
      obtain ⟨up, rfl⟩ := g
      simp only [Option.some.injEq] at h
      subst h
      have ⟨j, cnt⟩ := i.tick hc up p alarm r
      have jd := i.judged
      refine ⟨j.streak, j.down, j.heldUp, j.heldBefore, j.heldStreak, j.heldFlapping, j.heldAge, j.curUpdated,
        j.curIdle, j.fileUpdated, j.fileIdle, j.file, ?_, j.written, j.restored⟩
      simp only [judgedTick, jd, Bool.false_or, decide_eq_false_iff_not, Nat.not_lt]
      exact cnt
    · simp at h
  | stop ok =>
    simp only [IdleRun.next, sf, Bool.or_false] at h
    split at h
    · rename_i g
      simp only [Bool.and_eq_true] at g
      obtain ⟨up, rfl⟩ := g
      simp only [Option.some.injEq] at h
      exact h ▸ i.stop hc up
    · simp at h
  | crash =>
    simp only [IdleRun.next] at h
    split at h
    · simp only [Option.some.injEq] at h; exact h ▸ i.newStep.ended
    · simp at h
  | start reboot =>
    simp only [IdleRun.next] at h
    split at h
    · simp only [Option.some.injEq] at h
      exact h ▸ i.start hc (by simp_all) reboot
    · simp at h
  | stayDown =>
    simp only [IdleRun.next] at h
    split at h
    · simp only [Option.some.injEq] at h; exact h ▸ i.older
    · simp at h

theorem invariant (hc : c.Contract) : (system c).Invariant (Inv c) :=
  Lts.invariant_of_inductive _ (Inv.init c) fun _ _ _ i h => i.next hc h

/-- **Safety**, for every `--flap-window` and `--idle-interval`, also for a daemon that can
be killed at any time. -/
theorem safety (hc : c.Contract) : (system c).Invariant (Safety c) := by
  refine (invariant hc).mono fun s i => ?_
  have eq : OnlyConfirmedRunsCount s := by
    intro up
    unfold settledStreak
    split
    · exact i.heldBefore (by assumption)
    · exact i.streak up (by simp_all)
  exact ⟨eq, fun up => Nat.le_of_eq (eq up), fun h => i.file h.1 h.2.1, i.written, by simp [IdleReportsAreConfirmed, i.judged],
    i.restored⟩

/-! ## The idle cadence -/

theorem Cadence.init (c : Config) : Cadence c (init c) := by
  have : c.interval ≤ c.interval := Nat.le_refl _
  constructor <;> simp [IdleRun.init, noFile] <;> omega

theorem Cadence.older (i : Cadence c s) : Cadence c (older c s) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i
  constructor <;> simp only [IdleRun.older, olderFile] <;> grind

theorem Cadence.settle (i : Cadence c s) (up : s.up = true) (p : Poll) :
    Cadence c (settle c s p true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i
  unfold IdleRun.settle
  split
  · constructor <;> assumption
  · constructor <;> simp only [save] <;> grind

theorem Cadence.engineRun (hc : c.Contract) (i : Cadence c s) (up : s.up = true) (nh : s.held.held = false)
    (t : Trigger) (idle : Bool) (due : t = .idle → idle = true ∧ c.interval ≤ s.sinceIdle) (r : Reading) :
    Cadence c (engineRun c s t idle r true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i
  have hh := hc.2.1
  unfold IdleRun.engineRun
  cases t <;> cases r <;> cases idle <;> simp only [save, count] <;> constructor <;> grind

theorem Cadence.tick (hc : c.Contract) (i : Cadence c s) (up : s.up = true) (p : Poll) (alarm : Bool)
    (r : Reading) : Cadence c (tick c s p alarm r true) := by
  have io := i.older
  have uo : (IdleRun.older c s).up = true := up
  simp only [IdleRun.tick]
  generalize IdleRun.older c s = o at *
  have is := io.settle uo p
  have us := (settle_up (c := c) (s := o) p true).trans uo
  have si : (IdleRun.settle c o p true).sinceIdle = o.sinceIdle := by
    unfold IdleRun.settle; split <;> simp [save]
  split
  · exact io
  · split
    · obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := is
      constructor <;> assumption
    · rename_i rb
      have cs := settle_cleared (c := c) (s := o) (by simpa using rb) p true
      split
      · exact is.engineRun hc us cs _ _ (by simp) _
      · split
        · rename_i h
          exact is.engineRun hc us cs _ _ (fun _ => ⟨rfl, by rw [si]; exact h.2⟩) _
        · exact is

theorem Cadence.stop (hc : c.Contract) (i : Cadence c s) (up : s.up = true) : Cadence c (stop c s true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i
  obtain ⟨_, _, _, _, _, hs, _⟩ := hc
  constructor <;> simp only [IdleRun.stop, IdleRun.ended, IdleRun.newStep, noFile, save] <;> grind

theorem Cadence.start (hc : c.Contract) (pos : 0 < c.flap) (v : Inv c s) (i : Cadence c s) (down : s.up = false)
    (reboot : Bool) : Cadence c (start c s reboot) := by
  have nh : s.held.held = false := by
    cases h : s.held.held
    · rfl
    · have := v.heldUp h; simp_all
  have old : c.interval < c.old := Nat.lt_succ_of_le (Nat.le_mul_of_pos_left _ pos)
  have vi := v.fileIdle; have vu := v.fileUpdated
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i
  obtain ⟨_, _, _, _, _, _, hb, ha, _⟩ := hc
  cases reboot <;> simp only [IdleRun.start, IdleRun.newStep, hb, ha] <;> constructor <;> grind

/-- **The idle cadence.** A daemon that always stops in an orderly way never starts a scheduled
idle run before its interval is over, whatever its restarts. -/
theorem idleCadenceKept (hc : c.Contract) (alive : c.crashes = false) (pos : 0 < c.flap) :
    (system c).Invariant IdleCadenceKept := by
  have both : (system c).Invariant (fun s => Inv c s ∧ Cadence c s) := by
    apply Lts.invariant_of_inductive
    · exact ⟨Inv.init c, Cadence.init c⟩
    · intro s a t ⟨v, i⟩ h
      refine ⟨v.next hc h, ?_⟩
      have sf := hc.1
      cases a <;> simp only [IdleRun.next, sf, alive, Bool.or_false, Bool.and_false, Bool.false_eq_true,
        ite_false, reduceCtorEq] at h
      all_goals
        split at h
        rotate_left
        · simp at h
        rename_i g
        simp only [Option.some.injEq] at h
        subst h
      · simp only [Bool.and_eq_true] at g
        obtain ⟨up, rfl⟩ := g
        obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := i.tick hc up _ _ _
        constructor <;> assumption
      · simp only [Bool.and_eq_true] at g
        obtain ⟨up, rfl⟩ := g
        exact i.stop hc up
      · exact i.start hc pos v (by simp_all) _
      · exact i.older
  exact both.mono fun s h => by simp [IdleCadenceKept, h.2.kept]

end Hostping.IdleRun
