import Hostping.TransitionSystem

/-!
# The streaks across idle-mode runs, discards and restarts

What a run that was not confirmed has seen never counts as evidence, in memory or in the state file.
A streak is the number of consecutive runs that read a link gray; `--flap-window` of them make a
flapping diagnosis. The model follows one link. The contract is in `docs/design.md` ("Flapping",
"Triggers") and `docs/operations.md` ("--state-dir"); the code is `internal/agent/idlehold.go`,
`persist.go`, `daemon.tick` and `internal/state`.

One step is one tick of the daemon's loop, or the end or the start of the daemon.

This file has definitions only. `Properties.lean` says what must hold, `Theorems.lean` that it does.
-/

namespace Hostping.IdleRun

/-- What a run reads of the link. -/
inductive Reading where
  /-- Slow. -/
  | gray
  /-- Fast. -/
  | clean
  /-- The run did not test the link, which says nothing of it. -/
  | untested
  /-- The run failed as a whole. -/
  | runFails
  deriving DecidableEq, Repr, Hashable

/-- What a poll finds. Unknown is not idle. -/
inductive Poll where
  /-- It fails. -/
  | pollFails
  /-- The host is idle. -/
  | hostIdle
  /-- The host is busy. -/
  | hostBusy
  /-- The poll cannot tell. -/
  | hostUnknown
  deriving DecidableEq, Repr, Hashable

/-- What starts a run. -/
inductive Trigger where
  /-- The scheduled idle run. -/
  | idle
  /-- A mutual alarm: in idle mode on an idle host, in busy mode otherwise. -/
  | alarm
  deriving DecidableEq, Repr, Hashable

/-- The report of an idle-mode run that waits for a clean poll (`idleHold`). -/
structure Held where
  /-- There is one. -/
  held : Bool := false
  /-- What started the run. -/
  trigger : Trigger := .idle
  /-- The streak from before the run. -/
  before : Nat := 0
  /-- The report has a flapping diagnosis. -/
  flapping : Bool := false
  /-- Ticks since the run, counted up to `Config.old`. -/
  age : Nat := 0
  deriving DecidableEq, Repr, Hashable

/-- A report that was written. -/
structure Report where
  /-- It was made in idle mode. -/
  idle : Bool
  /-- It has a flapping diagnosis. -/
  flapping : Bool
  deriving DecidableEq, Repr, Hashable

/-- The size of an instance, the assumptions, and the mechanisms of the contract. Every mechanism
is on in the contract. Without any one of them a property is violated, which `Counterexamples.lean`
proves. -/
structure Config where
  /-- `--flap-window`. -/
  flap : Nat
  /-- `--idle-interval` in ticks. -/
  interval : Nat
  /-- The daemon can end without writing its state. -/
  crashes : Bool := false
  /-- Writing the state file can fail. -/
  savesFail : Bool := false
  /-- The report of an idle-mode run waits for a clean poll. -/
  hold : Bool := true
  /-- The poll right after the run is no clean poll. -/
  skipBaseline : Bool := true
  /-- A discard restores the streak from before the run. -/
  rollBack : Bool := true
  /-- So does the end of the daemon for a held run. -/
  stopRollsBack : Bool := true
  /-- That run still counts for the idle cadence. -/
  stopCountsRun : Bool := true
  /-- A file of an earlier boot is not restored. -/
  checkBoot : Bool := true
  /-- Nor is one whose last run is more than `flap` intervals old. -/
  checkAge : Bool := true
  /-- A clean poll only confirms a run when the host is idle. -/
  checkIdle : Bool := true
  deriving DecidableEq, Repr

namespace Config

/-- How old the last run of a file may be (`persister.maxAge`). -/
def maxAge (c : Config) : Nat := c.flap * c.interval

/-- The age that is too old to matter. It also stands for "never". -/
def old (c : Config) : Nat := c.maxAge + 1

end Config

/-- The content of the state file (`state.File`). -/
structure File where
  /-- It exists. -/
  exist : Bool := false
  /-- It was written in this boot. -/
  thisBoot : Bool := true
  /-- The streak. -/
  streak : Nat := 0
  /-- The age of the last run that counted for the streak. -/
  updated : Nat
  /-- The age of the last scheduled idle run. -/
  lastIdle : Nat
  deriving DecidableEq, Repr, Hashable

/-- The state of the daemon and of its disk, then what happened, which only the properties read. -/
structure State where
  /-- The daemon runs. -/
  up : Bool := true
  /-- The streak in the engine, counted up to `Config.flap`. -/
  streak : Nat := 0
  /-- The held report. -/
  held : Held := {}
  /-- The next poll that succeeds only takes a baseline. -/
  rebaseline : Bool := true
  /-- The monitor's idle cadence: ticks since the last attempt, up to `Config.interval`. -/
  sinceIdle : Nat
  /-- The file as the daemon would write it. -/
  cur : File
  /-- It is worth writing at the end. -/
  dirty : Bool := false
  /-- The file on disk. -/
  file : File
  /-- History: the streak of the confirmed runs alone, across restarts. -/
  evidence : Nat := 0
  /-- History: what the last held run read. -/
  heldReading : Reading := .untested
  /-- History: the reports of this step. -/
  written : List Report := []
  /-- History: ticks since the last scheduled idle run that measured, in any process. -/
  sinceRun : Nat
  /-- History: a scheduled idle run came before its interval was over. -/
  early : Bool := false
  /-- History: an idle-mode report was written though no clean poll after it found the host idle. -/
  misjudged : Bool := false
  /-- History: how old the last run in the file was that this step restored. -/
  restored : Option Nat := none
  deriving DecidableEq, Repr, Hashable

/-- What the environment chooses for one step. -/
inductive Action where
  /-- One tick of the loop. `alarm`: a mutual alarm asks for a run. `reading`: what a run reads, if
  one starts. `saveOk`: the state file can be written. -/
  | tick (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool)
  /-- The daemon stops in an orderly way. -/
  | stop (saveOk : Bool)
  /-- It is killed. -/
  | crash
  /-- It starts again, after a reboot or not. -/
  | start (reboot : Bool)
  /-- One tick passes while it is down. -/
  | down
  deriving DecidableEq, Repr, Hashable

variable (c : Config)

/-- There is no file, or nothing in it. -/
def noFile : File := { updated := c.old, lastIdle := c.old }

/-- The first start of the daemon. -/
def init : State :=
  { sinceIdle := c.interval, cur := noFile c, file := noFile c, sinceRun := c.interval }

/-- The streak after one more run. -/
def count (streak : Nat) : Reading → Nat
  | .gray => min (streak + 1) c.flap
  | .clean => 0
  | .untested => streak
  | .runFails => streak

/-- Write the state file (`persister.save`). -/
def save (s : State) (ok : Bool) : State :=
  { s with dirty := true, file := if ok then { s.cur with exist := true, thisBoot := true } else s.file }

/-- The runs in a file get older. -/
def olderFile (f : File) : File :=
  { f with updated := min (f.updated + 1) c.old, lastIdle := min (f.lastIdle + 1) c.old }

/-- One tick passes. -/
def older (s : State) : State :=
  { s with
    sinceIdle := min (s.sinceIdle + 1) c.interval
    sinceRun := min (s.sinceRun + 1) c.interval
    held := if s.held.held then { s.held with age := min (s.held.age + 1) c.old } else s.held
    cur := olderFile c s.cur
    file := olderFile c s.file
    written := []
    restored := none }

/-- The held report at the first clean poll after the run: `idleHold.resolve`, then
`persister.idleResolved`. -/
def settle (s : State) (poll : Poll) (saveOk : Bool) : State :=
  if !s.held.held ∨ (c.skipBaseline ∧ s.rebaseline) then s
  else
    let h := s.held
    let confirmed := poll = .hostIdle ∨ !c.checkIdle
    let streak := if confirmed ∨ !c.rollBack then s.streak else h.before
    save { s with
      held := {}
      streak
      -- Of the property, not of the daemon.
      evidence := if poll = .hostIdle ∧ !s.rebaseline then count c s.evidence s.heldReading else s.evidence
      written := if confirmed then s.written ++ [⟨true, h.flapping⟩] else s.written
      cur := { s.cur with
        streak
        updated := if confirmed then h.age else s.cur.updated
        lastIdle := if h.trigger = .idle then h.age else s.cur.lastIdle } } saveOk

/-- The engine run of this poll. It takes no time here. A busy-mode run is written at once, and
saved only when it changed the streak (`persister.otherRun`). -/
def engineRun (s : State) (trigger : Trigger) (idle : Bool) (reading : Reading) (saveOk : Bool) : State :=
  let streak := count c s.streak reading
  let flapping : Bool := reading = .gray ∧ streak ≥ c.flap
  let started :=
    if trigger = .idle then
      { s with
        sinceIdle := 0
        early := s.early || decide (s.sinceRun < c.interval)
        sinceRun := if reading = .runFails then s.sinceRun else 0 }
    else s
  let r := { started with rebaseline := true, streak }
  if reading = .runFails then r
  else if idle ∧ c.hold then
    { r with held := { held := true, trigger, before := s.streak, flapping, age := 0 }, heldReading := reading }
  else
    let out := { r with evidence := count c s.evidence reading, written := r.written ++ [⟨idle, flapping⟩] }
    if reading = .gray ∨ (reading = .clean ∧ s.streak > 0) then
      save { out with cur := { out.cur with streak, updated := 0 } } saveOk
    else out

/-- One tick of the daemon (`daemon.tick`). -/
def tick (s : State) (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool) : State :=
  let o := older c s
  if poll = .pollFails then o
  else
    let settled := settle c o poll saveOk
    -- No verdict and no run on a baseline.
    if o.rebaseline then { settled with rebaseline := false }
    else if alarm then engineRun c settled .alarm (poll = .hostIdle) reading saveOk
    else if poll = .hostIdle ∧ o.sinceIdle ≥ c.interval then engineRun c settled .idle true reading saveOk
    else settled

/-- The tick with the history of `misjudged`: without a hold, or with a verdict from the wrong poll,
a report claims an idle host that no clean poll has shown. -/
def judgedTick (s : State) (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool) : State :=
  let t := tick c s poll alarm reading saveOk
  let proven := if s.held.held ∧ !s.rebaseline ∧ poll = .hostIdle then 1 else 0
  { t with misjudged := s.misjudged || decide ((t.written.filter (·.idle)).length > proven) }

/-- A stop and a start take no time. -/
def newStep (s : State) : State := { s with written := [], restored := none }

/-- What is lost with the process. -/
def ended (s : State) : State :=
  { s with
    up := false, streak := 0, held := {}, rebaseline := true, sinceIdle := c.interval
    cur := noFile c, dirty := false }

/-- The daemon stops: a held run is not confirmed any more, but it did run
(`persister.shutdown`). -/
def stop (s : State) (saveOk : Bool) : State :=
  let o := newStep s
  let closing := { o with cur := { o.cur with
    streak := if o.held.held ∧ c.stopRollsBack then o.held.before else o.streak
    lastIdle := if o.held.held ∧ o.held.trigger = .idle ∧ c.stopCountsRun then o.held.age else o.cur.lastIdle } }
  ended c (if o.dirty ∨ o.held.held then save closing saveOk else closing)

/-- The daemon is killed. -/
def crash (s : State) : State := ended c (newStep s)

/-- The daemon starts and restores the file if it is usable (`persister.restore`,
`state.Store.Load`). -/
def start (s : State) (reboot : Bool) : State :=
  let o := newStep s
  let f := if reboot ∧ o.file.exist then { o.file with thisBoot := false } else o.file
  let last := min f.updated f.lastIdle
  let usable := f.exist ∧ (c.checkBoot → f.thisBoot) ∧ last < c.old
  -- The first idle run after a reboot is not held back.
  let fresh := { o with up := true, file := f, sinceRun := if reboot then c.interval else o.sinceRun }
  if usable ∨ (!c.checkAge ∧ f.exist ∧ f.thisBoot) then
    { fresh with
      streak := f.streak, sinceIdle := min f.lastIdle c.interval, cur := f, dirty := true, restored := some last
      -- The links retrain on a reboot, so the runs before it are no evidence.
      evidence := if reboot then 0 else o.evidence }
  -- A daemon that starts from nothing starts its count over.
  else { fresh with evidence := 0 }

/-- What the environment may choose. -/
def Allowed (s : State) : Action → Prop
  | .tick _ _ _ saveOk => s.up ∧ (saveOk ∨ c.savesFail)
  | .stop saveOk => s.up ∧ (saveOk ∨ c.savesFail)
  | .crash => s.up ∧ c.crashes
  | .start _ => s.up = false
  | .down => s.up = false

instance (s : State) (a : Action) : Decidable (Allowed c s a) := by
  cases a <;> unfold Allowed <;> infer_instance

/-- The state after an allowed action. -/
def apply (s : State) : Action → State
  | .tick poll alarm reading saveOk => judgedTick c s poll alarm reading saveOk
  | .stop saveOk => stop c s saveOk
  | .crash => crash c s
  | .start reboot => start c s reboot
  | .down => older c s

/-- The transition system. -/
@[reducible] def system : TransitionSystem where
  State := State
  Action := Action
  init := init c
  step s a := if Allowed c s a then some (apply c s a) else none

end Hostping.IdleRun
