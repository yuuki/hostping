import Hostping.IdleRun.Properties

/-!
The inductive invariants behind the theorems. Read `Theorems.lean` for what is proved.

A tick is three steps in a row: time passes (`older`), the held report is settled (`settle`), and a
run starts (`engineRun`). There is one lemma for each of them.
-/

namespace Hostping.IdleRun

variable {c : Config}

/-! ## The streaks -/

/-- The streaks in memory and on disk are those of the confirmed runs. -/
structure Inv (c : Config) (s : State) : Prop where
  /-- The streak in memory, without the held run. -/
  settled : s.up = true → settledStreak s = s.evidence
  /-- The held run made the streak that is in memory. -/
  held : s.held.held = true → s.streak = count c s.held.before s.heldReading
  /-- A diagnosis in the held report needs the whole window. -/
  flapping : s.held.held = true → s.held.flapping = true → s.heldReading = .gray ∧ c.flap ≤ s.streak
  /-- Nothing is held while the daemon is down. -/
  down : s.up = false → s.held.held = false
  /-- The file holds the streak of the confirmed runs, also while the daemon is down, or it is too
  old to be restored. -/
  file : s.file.exist = true → s.file.thisBoot = true →
    s.file.streak = s.evidence ∨ c.old ≤ min s.file.updated s.file.lastIdle
  /-- See `RestoredIsRecent`. -/
  restored : RestoredIsRecent c s
  /-- See `FlappingIsProven`. -/
  proven : FlappingIsProven c s

theorem inv_older {s : State} (h : Inv c s) : Inv c (older c s) := by
  obtain ⟨h1, h2, h3, h4, h5, -, -⟩ := h
  constructor <;> simp only [older, olderFile, settledStreak, RestoredIsRecent, FlappingIsProven] at * <;> grind

theorem inv_settle (hc : c.Contract) {s : State} (h : Inv c s) (hw : s.written = []) (hu : s.up = true) (poll : Poll) :
    Inv c (settle c s poll true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  have := hc.skipBaseline; have := hc.rollBack; have := hc.checkIdle
  unfold settle
  split
  · exact ⟨h1, h2, h3, h4, h5, h6, h7⟩
  · constructor <;> simp only [save, settledStreak, RestoredIsRecent, FlappingIsProven] at * <;> grind

/-- What `settle` leaves for the run that follows. -/
theorem settle_frame (hc : c.Contract) (s : State) (poll : Poll) (hr : s.rebaseline = false) :
    (settle c s poll true).held.held = false ∧ (settle c s poll true).up = s.up ∧
    (poll ≠ .hostIdle → (settle c s poll true).written = s.written) := by
  have := hc.checkIdle
  unfold settle; split <;> simp_all [save]

theorem inv_engineRun (hc : c.Contract) {s : State} (h : Inv c s) (hh : s.held.held = false) (hu : s.up = true)
    (trigger : Trigger) (idle : Bool) (reading : Reading) (hw : idle = false → s.written = []) :
    Inv c (engineRun c s trigger idle reading true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  have := hc.hold
  cases trigger <;> cases idle <;> cases reading <;>
    constructor <;> simp only [engineRun, save, settledStreak, RestoredIsRecent, FlappingIsProven, count] at * <;> grind

theorem inv_tick (hc : c.Contract) {s : State} (h : Inv c s) (hu : s.up = true) (poll : Poll) (alarm : Bool)
    (reading : Reading) : Inv c (tick c s poll alarm reading true) := by
  have h1 := inv_older h
  have h2 := inv_settle hc h1 rfl hu poll
  have h3 := settle_frame hc (older c s) poll
  unfold tick
  split
  · exact h1
  · dsimp only
    split
    · obtain ⟨k1, k2, k3, k4, k5, k6, k7⟩ := h2
      exact ⟨k1, k2, k3, k4, k5, k6, k7⟩
    · rename_i hr
      obtain ⟨e1, e2, e3⟩ := h3 (by simpa using hr)
      split
      · exact inv_engineRun hc h2 e1 (e2.trans hu) _ _ _ (fun hi => e3 (by simpa using hi))
      · split
        · exact inv_engineRun hc h2 e1 (e2.trans hu) _ _ _ (by simp)
        · exact h2

theorem inv_stop (hc : c.Contract) {s : State} (h : Inv c s) (hu : s.up = true) : Inv c (stop c s true) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  have := hc.stopRollsBack
  constructor <;>
    simp only [stop, ended, newStep, save, settledStreak, RestoredIsRecent, FlappingIsProven, noFile] at * <;> grind

theorem inv_crash {s : State} (h : Inv c s) : Inv c (crash c s) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  constructor <;> simp only [crash, ended, newStep, settledStreak, RestoredIsRecent, FlappingIsProven] at * <;> grind

/-- `start` in the contract, without the mechanisms that can be off. -/
theorem start_eq (hc : c.Contract) (s : State) (reboot : Bool) :
    start c s reboot =
      let f := if reboot ∧ s.file.exist then { s.file with thisBoot := false } else s.file
      let last := min f.updated f.lastIdle
      let fresh := { s with
        written := [], restored := none, up := true, file := f, sinceRun := if reboot then c.interval else s.sinceRun }
      if f.exist ∧ f.thisBoot ∧ last < c.old then
        { fresh with
          streak := f.streak, sinceIdle := min f.lastIdle c.interval, cur := f, dirty := true, restored := some last
          evidence := if reboot then 0 else s.evidence }
      else { fresh with evidence := 0 } := by
  have := hc.checkBoot; have := hc.checkAge
  simp only [start, newStep]; cases reboot <;> grind

/-- The daemon is down, so its memory is empty. -/
def Blank (c : Config) (s : State) : Prop :=
  s.up = false → s.streak = 0 ∧ s.sinceIdle = c.interval ∧ s.cur.lastIdle = c.old ∧ s.dirty = false

theorem inv_start (hc : c.Contract) {s : State} (h : Inv c s) (hb : Blank c s) (hu : s.up = false) (reboot : Bool) :
    Inv c (start c s reboot) := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := h
  have h8 := (hb hu).1
  have h9 := h4 hu
  rw [start_eq hc]
  cases reboot <;> dsimp only <;> split <;>
    constructor <;> simp only [settledStreak, RestoredIsRecent, FlappingIsProven, Config.old] at * <;> grind

theorem blank_step {s t : State} {a : Action} (h : Blank c s) (hs : (system c).step s a = some t) : Blank c t := by
  simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  cases a with
  | tick poll alarm reading saveOk =>
    have hu : (tick c s poll alarm reading saveOk).up = true := by
      have h1 : (older c s).up = true := ha.1
      have h2 : (settle c (older c s) poll saveOk).up = true := by unfold settle; split <;> simpa [save] using h1
      have h3 : ∀ r u i g, (engineRun c r u i g saveOk).up = r.up := by
        intro r u i g; cases u <;> cases g <;> simp only [engineRun] <;> grind [save]
      unfold tick; grind
    intro hd; simp [apply, judgedTick, hu] at hd
  | stop saveOk => intro _; simp [apply, stop, ended, noFile]
  | crash => intro _; simp [apply, crash, ended, noFile]
  | start reboot =>
    intro hd; revert hd
    simp only [apply, start]; grind
  | down =>
    intro hd
    obtain ⟨h1, h2, h3, h4⟩ := h hd
    simp [apply, older, olderFile, h1, h2, h3, h4] <;> omega

theorem inv_reachable (hc : c.Contract) {s : State} (h : (system c).Reachable s) : Inv c s ∧ Blank c s := by
  refine (system c).invariant (I := fun s => Inv c s ∧ Blank c s) ?_ ?_ h
  · refine ⟨?_, by simp [Blank, init]⟩
    constructor <;> simp [init, settledStreak, noFile, RestoredIsRecent, FlappingIsProven]
  · intro s a t ⟨h1, h2⟩ hs
    refine ⟨?_, blank_step h2 hs⟩
    simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
    obtain ⟨ha, rfl⟩ := hs
    have hv := hc.saves
    cases a with
    | tick poll alarm reading saveOk =>
      obtain ⟨hu, ho⟩ := ha
      obtain rfl : saveOk = true := by simpa [hv] using ho
      obtain ⟨k1, k2, k3, k4, k5, k6, k7⟩ := inv_tick hc h1 hu poll alarm reading
      exact ⟨k1, k2, k3, k4, k5, k6, k7⟩
    | stop saveOk =>
      obtain ⟨hu, ho⟩ := ha
      obtain rfl : saveOk = true := by simpa [hv] using ho
      exact inv_stop hc h1 hu
    | crash => exact inv_crash h1
    | start reboot => exact inv_start hc h1 h2 ha reboot
    | down => exact inv_older h1

/-- Nothing is older than what stands for "never". -/
structure Aged (c : Config) (s : State) : Prop where
  /-- The held run. -/
  held : s.held.age ≤ c.old
  /-- The runs the daemon would write. -/
  cur : s.cur.updated ≤ c.old ∧ s.cur.lastIdle ≤ c.old
  /-- The runs on disk. -/
  file : s.file.updated ≤ c.old ∧ s.file.lastIdle ≤ c.old

theorem aged_settle {s : State} (h : Aged c s) (poll : Poll) (ok : Bool) : Aged c (settle c s poll ok) := by
  obtain ⟨h1, h2, h3⟩ := h
  unfold settle; split
  · exact ⟨h1, h2, h3⟩
  · constructor <;> simp only [save] at * <;> grind

theorem aged_engineRun {s : State} (h : Aged c s) (trigger : Trigger) (idle : Bool) (reading : Reading) (ok : Bool) :
    Aged c (engineRun c s trigger idle reading ok) := by
  obtain ⟨h1, h2, h3⟩ := h
  cases trigger <;> constructor <;> simp only [engineRun, save] at * <;> grind

theorem aged_step {s t : State} {a : Action} (h : Aged c s) (hs : (system c).step s a = some t) : Aged c t := by
  simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  have ho : Aged c (older c s) := by
    obtain ⟨h1, h2, h3⟩ := h
    constructor <;> simp only [older, olderFile] at * <;> grind
  cases a with
  | tick poll alarm reading saveOk =>
    have h2 := aged_settle ho poll saveOk
    suffices hg : Aged c (tick c s poll alarm reading saveOk) from ⟨hg.held, hg.cur, hg.file⟩
    unfold tick
    split
    · exact ho
    · dsimp only
      split
      · exact ⟨h2.held, h2.cur, h2.file⟩
      · split
        · exact aged_engineRun h2 _ _ _ _
        · split
          · exact aged_engineRun h2 _ _ _ _
          · exact h2
  | stop saveOk =>
    obtain ⟨h1, h2, h3⟩ := h
    constructor <;> simp only [apply, stop, ended, newStep, save, noFile] at * <;> grind
  | crash => exact ⟨Nat.zero_le _, ⟨Nat.le_refl _, Nat.le_refl _⟩, h.file⟩
  | start reboot =>
    obtain ⟨h1, h2, h3⟩ := h
    constructor <;> simp only [apply, start, newStep] at * <;> grind
  | down => exact ho

theorem file_age {s : State} (h : (system c).Reachable s) : min s.file.updated s.file.lastIdle ≤ c.old := by
  have := ((system c).invariant (I := Aged c) (by constructor <;> simp [init, noFile]) (fun _ _ _ h hs => aged_step h hs) h).file
  omega

/-! ## The verdict on a report -/

theorem judged_step (hc : c.Contract) {s t : State} {a : Action} (h : s.misjudged = false)
    (hs : (system c).step s a = some t) : t.misjudged = false := by
  simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  have k1 := hc.hold; have k2 := hc.skipBaseline; have k3 := hc.checkIdle
  cases a with
  | tick poll alarm reading saveOk =>
    have h1 : ((settle c (older c s) poll saveOk).written.filter (·.idle)).length ≤
        if s.held.held ∧ !s.rebaseline ∧ poll = .hostIdle then 1 else 0 := by
      unfold settle; split
      · simp [older]
      · simp only [older, save] at *; grind
    have h2 : ∀ r u i g, ((engineRun c r u i g saveOk).written.filter (·.idle)).length =
        (r.written.filter (·.idle)).length := by
      intro r u i g; cases u <;> cases i <;> cases g <;> simp only [engineRun, save] <;> grind
    have h3 : ((tick c s poll alarm reading saveOk).written.filter (·.idle)).length ≤
        if s.held.held ∧ !s.rebaseline ∧ poll = .hostIdle then 1 else 0 := by
      unfold tick
      split
      · simp [older]
      · dsimp only; split
        · exact h1
        · split
          · rw [h2]; exact h1
          · split
            · rw [h2]; exact h1
            · exact h1
    simp only [apply, judgedTick, h, Bool.false_or, decide_eq_false_iff_not, Nat.not_lt]
    exact h3
  | stop saveOk => simp only [apply, stop, ended, newStep, save]; grind
  | crash => exact h
  | start reboot => simp only [apply, start, newStep]; grind
  | down => exact h

/-! ## The idle cadence -/

theorem Config.interval_le (h : 0 < c.flap) : c.interval < c.old :=
  Nat.lt_succ_of_le (Nat.le_mul_of_pos_left _ h)

/-- What a file says of the last scheduled idle run is not older than that run. -/
def FileKeeps (c : Config) (s : State) : Prop :=
  if s.file.exist ∧ s.file.thisBoot then min s.file.lastIdle c.interval ≤ s.sinceRun else c.interval ≤ s.sinceRun

/-- The daemon waits at least as long as the last run that measured asks for. -/
structure Cadence (c : Config) (s : State) : Prop where
  /-- In memory. -/
  memory : s.up = true → s.sinceIdle ≤ s.sinceRun
  /-- What the daemon would write at its end. -/
  cur : s.up = true → min (if s.held.held ∧ s.held.trigger = .idle then s.held.age else s.cur.lastIdle) c.interval ≤ s.sinceRun
  /-- What it wrote, if it would not write at its end. -/
  file : s.dirty = false → s.held.held = false → FileKeeps c s
  /-- The requirement. -/
  early : s.early = false

theorem cadence_older (hf : 0 < c.flap) {s : State} (h : Cadence c s) : Cadence c (older c s) := by
  have := c.interval_le hf
  obtain ⟨h1, h2, h3, h4⟩ := h
  constructor <;> simp only [older, olderFile, FileKeeps] at * <;> grind

theorem cadence_settle {s : State} (h : Cadence c s) (poll : Poll) : Cadence c (settle c s poll true) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  unfold settle; split
  · exact ⟨h1, h2, h3, h4⟩
  · constructor <;> simp only [save, FileKeeps] at * <;> grind

theorem settle_sinceIdle (s : State) (poll : Poll) : (settle c s poll true).sinceIdle = s.sinceIdle := by
  unfold settle; split <;> rfl

theorem cadence_engineRun (hc : c.Contract) {s : State} (h : Cadence c s) (hu : s.up = true)
    (hh : s.held.held = false) (trigger : Trigger) (idle : Bool) (reading : Reading)
    (ht : trigger = .idle → idle = true ∧ c.interval ≤ s.sinceIdle) :
    Cadence c (engineRun c s trigger idle reading true) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  have := hc.hold
  cases trigger <;> cases idle <;> cases reading <;>
    constructor <;> simp only [engineRun, save, FileKeeps] at * <;> grind

theorem cadence_step (hc : c.Contract) (hk : c.crashes = false) {s t : State} {a : Action} (h : Cadence c s)
    (hi : Inv c s) (hb : Blank c s) (hs : (system c).step s a = some t) : Cadence c t := by
  have hf := c.interval_le hc.flap
  simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
  obtain ⟨ha, rfl⟩ := hs
  have hv := hc.saves
  have ho := cadence_older hc.flap h
  cases a with
  | tick poll alarm reading saveOk =>
    obtain ⟨hu, hw⟩ := ha
    obtain rfl : saveOk = true := by simpa [hv] using hw
    have h2 := cadence_settle ho poll
    have h3 := settle_frame hc (older c s) poll
    have h4 := settle_sinceIdle (c := c) (older c s) poll
    suffices hg : Cadence c (tick c s poll alarm reading true) by
      obtain ⟨k1, k2, k3, k4⟩ := hg; exact ⟨k1, k2, k3, k4⟩
    unfold tick
    split
    · exact ho
    · dsimp only
      split
      · obtain ⟨k1, k2, k3, k4⟩ := h2; exact ⟨k1, k2, k3, k4⟩
      · rename_i hr
        obtain ⟨e1, e2, -⟩ := h3 (by simpa using hr)
        split
        · exact cadence_engineRun hc h2 (e2.trans hu) e1 _ _ _ (by simp)
        · split
          · rename_i hw; exact cadence_engineRun hc h2 (e2.trans hu) e1 _ _ _ (fun _ => ⟨rfl, h4 ▸ hw.2⟩)
          · exact h2
  | stop saveOk =>
    obtain ⟨hu, hw⟩ := ha
    obtain rfl : saveOk = true := by simpa [hv] using hw
    obtain ⟨h1, h2, h3, h4⟩ := h
    have := hc.stopCountsRun
    constructor <;> simp only [apply, stop, ended, newStep, save, noFile, FileKeeps] at * <;> grind
  | crash => simp [Allowed, hk] at ha
  | start reboot =>
    obtain ⟨h1, h2, h3, h4⟩ := h
    obtain ⟨b1, b2, b3, b4⟩ := hb ha
    have b5 := hi.down ha
    have h3 := h3 b4 b5
    simp only [apply]; rw [start_eq hc]
    cases reboot <;> dsimp only <;> split <;> constructor <;> simp only [FileKeeps] at * <;> grind
  | down => exact ho

theorem cadence_reachable (hc : c.Contract) (hk : c.crashes = false) {s : State} (h : (system c).Reachable s) :
    Cadence c s := by
  have hi := c.interval_le hc.flap
  refine ((system c).invariant (I := fun s => Cadence c s ∧ (system c).Reachable s) ?_ ?_ h).1
  · exact ⟨by constructor <;> simp [init, noFile, FileKeeps] <;> omega, .init⟩
  · intro s a t ⟨h1, h2⟩ hs
    exact ⟨cadence_step hc hk h1 (inv_reachable hc h2).1 (inv_reachable hc h2).2 hs, .step a h2 hs⟩

/-! ## Liveness -/

/-- While a report stays held, a step leaves the daemon up, never goes back to waiting for a
baseline, and settles the report if it is a clean tick after the baseline. -/
theorem held_step (hc : c.Contract) {s t : State} {a : Action} (hs : (system c).step s a = some t)
    (h1 : s.held.held = true) (h2 : t.held.held = true) (h3 : t.held.age ≠ 0) :
    (s.rebaseline = false → t.rebaseline = false) ∧
    (CleanTick c s t → s.rebaseline = true ∧ t.rebaseline = false) := by
  have k1 := hc.hold; have k2 := hc.skipBaseline
  have key : ∀ poll alarm reading saveOk, (tick c s poll alarm reading saveOk).held.held = true →
      (tick c s poll alarm reading saveOk).held.age ≠ 0 →
      (s.rebaseline = false → (tick c s poll alarm reading saveOk).rebaseline = false) ∧
      (poll ≠ .pollFails → s.rebaseline = true ∧ (tick c s poll alarm reading saveOk).rebaseline = false) := by
    intro poll alarm reading saveOk
    have e1 : ∀ r u i g, r.held.held = false → (engineRun c r u i g saveOk).held.held = true →
        (engineRun c r u i g saveOk).held.age = 0 := by
      intro r u i g; cases u <;> cases i <;> cases g <;> simp only [engineRun, save] <;> grind
    have e2 : s.rebaseline = false → (settle c (older c s) poll saveOk).held.held = false := by
      intro hr; unfold settle; split <;> simp_all [older, save]
    unfold tick
    have e3 : (older c s).rebaseline = s.rebaseline := rfl
    grind
  refine ⟨fun hr => ?_, fun ⟨poll, alarm, reading, hp, hs'⟩ => ?_⟩
  · simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs
    obtain ⟨ha, rfl⟩ := hs
    cases a with
    | tick poll alarm reading saveOk => exact (key poll alarm reading saveOk h2 h3).1 hr
    | stop saveOk => simp [apply, stop, ended] at h2
    | crash => simp [apply, crash, ended] at h2
    | start reboot => simp only [apply, start, newStep]; grind
    | down => exact hr
  · simp only [Option.ite_none_right_eq_some, Option.some.injEq] at hs'
    obtain ⟨ha, rfl⟩ := hs'
    exact (key poll alarm reading true h2 h3).2 hp

/-- A clean tick is possible while a report is held, and it changes the state. -/
theorem held_enabled (hc : c.Contract) {s : State} (h : Inv c s) (h1 : s.held.held = true) (h2 : s.held.age ≠ 0) :
    TransitionSystem.Enabled (CleanTick c) s := by
  have hu : s.up = true := by
    cases hu : s.up with
    | true => rfl
    | false => simp [h.down hu] at h1
  have hs : (system c).step s (.tick .hostBusy false .clean true) = some (apply c s (.tick .hostBusy false .clean true)) :=
    ite_eq_left ⟨hu, .inl rfl⟩
  have hk : CleanTick c s (apply c s (.tick .hostBusy false .clean true)) := ⟨_, _, _, by simp, hs⟩
  refine ⟨_, hk, fun he => ?_⟩
  rw [he] at hs hk
  have := (held_step hc hs h1 h1 h2).2 hk
  simp [this.1] at this

theorem held_settled (hc : c.Contract) (x : (system c).Execution) (hp : PollsSucceed x) : HeldIsSettled x := by
  intro n hn
  apply Classical.byContradiction
  intro hno
  have hh : ∀ m, n ≤ m → (x.state m).held.held = true ∧ (x.state m).held.age ≠ 0 := by
    intro m hm
    have := fun h => hno ⟨m, hm, h⟩
    grind
  have hfair := hp fun k => ⟨max k n, by omega,
    held_enabled hc (inv_reachable hc (x.reachable _)).1 (hh _ (by omega)).1 (hh _ (by omega)).2⟩
  obtain ⟨m, hm, hk, -⟩ := hfair n
  have hs : ∀ {k}, CleanTick c (x.state k) (x.state (k + 1)) → ∃ a, (system c).step (x.state k) a = some (x.state (k + 1)) :=
    fun ⟨_, _, _, _, h⟩ => ⟨_, h⟩
  have h1 : ∀ d, (x.state (m + 1 + d)).rebaseline = false := by
    intro d
    induction d with
    | zero =>
      obtain ⟨a, ha⟩ := hs hk
      exact ((held_step hc ha (hh m hm).1 (hh _ (by omega)).1 (hh _ (by omega)).2).2 hk).2
    | succ d ih =>
      rcases x.steps (m + 1 + d) with he | ⟨a, ha⟩
      · exact he ▸ ih
      · exact (held_step hc ha (hh _ (by omega)).1 (hh _ (by omega)).1 (hh _ (by omega)).2).1 ih
  obtain ⟨k, hk1, hk2, -⟩ := hfair (m + 1)
  obtain ⟨a, ha⟩ := hs hk2
  have h2 := ((held_step hc ha (hh _ (by omega)).1 (hh _ (by omega)).1 (hh _ (by omega)).2).2 hk2).1
  have h3 := h1 (k - (m + 1))
  rw [show m + 1 + (k - (m + 1)) = k by omega] at h3
  simp [h3] at h2

end Hostping.IdleRun
