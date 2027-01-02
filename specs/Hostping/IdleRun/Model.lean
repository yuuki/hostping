import Hostping.Lts

/-!
# The streaks of the daemon across idle-mode runs, discards and restarts

What a run that was not confirmed has seen never counts as evidence, in memory or in the
state file.

A streak is the number of consecutive runs that read a link gray; `--flap-window` of them
make a flapping diagnosis. The model follows one link. It states the contract of
`docs/design.md` ("Flapping", "Triggers") and `docs/operations.md` (`--state-dir`). The code
is `internal/agent/idlehold.go`, `persist.go`, `daemon.tick` and `internal/state`.

A step is one tick of the daemon's loop, or the end or the start of the daemon.
-/

namespace Hostping.IdleRun

/-- What a run reads of the link. A run that did not test it says nothing; a run can also
fail as a whole. -/
inductive Reading where
  | gray | clean | untested | runFails
  deriving DecidableEq, Repr, Hashable

/-- What a poll says. Unknown is not idle. -/
inductive Poll where
  | pollFails | hostIdle | hostBusy | hostUnknown
  deriving DecidableEq, Repr

/-- `idle`: the scheduled idle run. `alarm`: a mutual alarm, in idle mode on an idle host
and in busy mode otherwise, also when a GPU could not be read. -/
inductive Trigger where
  | idle | alarm
  deriving DecidableEq, Repr, Hashable

/-- The report of an idle-mode run that waits for a clean poll, with the streak from before
the run. -/
structure Held where
  held : Bool := false
  trigger : Trigger := .idle
  before : Nat := 0
  flapping : Bool := false
  age : Nat := 0
  deriving DecidableEq, Repr, Hashable

/-- A report that was written. -/
structure Report where
  idle : Bool
  flapping : Bool
  deriving DecidableEq, Repr, Hashable

/-- `--state-dir`: the streak, the age of the last run in it, and that of the last scheduled
idle run. The age `Config.old` is "none", or too old to matter. -/
structure File where
  present : Bool := false
  thisBoot : Bool := true
  streak : Nat := 0
  updated : Nat
  lastIdle : Nat
  deriving DecidableEq, Repr, Hashable

structure State where
  up : Bool := true
  /-- The engine's streak, counted up to `flap`. -/
  streak : Nat := 0
  held : Held := {}
  /-- The next poll that succeeds only takes a baseline. -/
  rebaseline : Bool := true
  /-- The monitor's idle cadence: ticks since the last attempt. -/
  sinceIdle : Nat
  /-- The file as the daemon would write it. -/
  cur : File
  /-- `cur` is worth writing at the end. -/
  dirty : Bool := false
  /-- The file on disk. -/
  file : File
  -- What happened, for the properties.
  /-- The streak of the confirmed runs alone, across restarts. -/
  evidence : Nat := 0
  /-- What the last held run read. -/
  heldReading : Reading := .untested
  /-- The reports of this step. -/
  written : List Report := []
  /-- Ticks since the last scheduled idle run that measured, in any process. -/
  sinceRun : Nat
  /-- A scheduled idle run came before its interval was over. -/
  early : Bool := false
  /-- An idle-mode report was written though the host was not idle after it. -/
  misjudged : Bool := false
  /-- How old the last run in the restored file was; `none` in any other step. -/
  restored : Option Nat := none
  deriving DecidableEq, Repr, Hashable

/-- The parameters. The defaults are the contract; without any one of the mechanisms a
property is violated (`Witnesses.lean`). -/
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
  /-- A discard restores the streak from before the run, -/
  rollBack : Bool := true
  /-- and so does the end of the daemon for a held run, -/
  stopRollsBack : Bool := true
  /-- which still counts for the idle cadence. -/
  stopCountsRun : Bool := true
  /-- A file of an earlier boot is not restored, -/
  checkBoot : Bool := true
  /-- nor one whose last run is more than `flap` intervals old. -/
  checkAge : Bool := true
  /-- A clean poll only confirms a run when the host is idle. -/
  checkIdle : Bool := true
  deriving DecidableEq, Repr

/-- Every mechanism is in place and the state file can be written. Whether the daemon can be
killed is left open. -/
def Config.Contract (c : Config) : Prop :=
  c.savesFail = false ∧ c.hold ∧ c.skipBaseline ∧ c.rollBack ∧ c.stopRollsBack ∧ c.stopCountsRun ∧
  c.checkBoot ∧ c.checkAge ∧ c.checkIdle

instance (c : Config) : Decidable c.Contract := by unfold Config.Contract; infer_instance

/-- The age up to which a file counts (`persister.maxAge`). -/
def Config.maxAge (c : Config) : Nat := c.flap * c.interval
def Config.old (c : Config) : Nat := c.maxAge + 1

def noFile (c : Config) : File := { updated := c.old, lastIdle := c.old }

/-- The streak after a run. -/
def count (c : Config) (streak : Nat) : Reading → Nat
  | .gray => min (streak + 1) c.flap
  | .clean => 0
  | .untested | .runFails => streak

/-- `persister.save`. -/
def save (s : State) (ok : Bool) : State :=
  { s with dirty := true, file := if ok then { s.cur with present := true, thisBoot := true } else s.file }

def olderFile (c : Config) (f : File) : File :=
  { f with updated := min (f.updated + 1) c.old, lastIdle := min (f.lastIdle + 1) c.old }

/-- One tick passes. -/
def older (c : Config) (s : State) : State :=
  { s with
    sinceIdle := min (s.sinceIdle + 1) c.interval
    sinceRun := min (s.sinceRun + 1) c.interval
    held := if s.held.held then { s.held with age := min (s.held.age + 1) c.old } else s.held
    cur := olderFile c s.cur
    file := olderFile c s.file
    written := []
    restored := none }

/-- A stop and a start take no time. -/
def newStep (s : State) : State := { s with written := [], restored := none }

/-- The held report at the first clean poll after the run (`idleHold.resolve`,
`persister.idleResolved`). -/
def settle (c : Config) (s : State) (poll : Poll) (saveOk : Bool) : State :=
  if !s.held.held || (c.skipBaseline && s.rebaseline) then s
  else
    let h := s.held
    let confirmed := poll == .hostIdle || !c.checkIdle
    -- Of the property, not of the daemon.
    let idleAfter := poll == .hostIdle && !s.rebaseline
    let streak := if confirmed || !c.rollBack then s.streak else h.before
    save { s with
      held := {}
      streak
      evidence := if idleAfter then count c s.evidence s.heldReading else s.evidence
      written := if confirmed then s.written ++ [⟨true, h.flapping⟩] else s.written
      cur := { s.cur with
        streak
        updated := if confirmed then h.age else s.cur.updated
        lastIdle := if h.trigger = .idle then h.age else s.cur.lastIdle } } saveOk

/-- The engine run of this poll; it takes no time here. -/
def engineRun (c : Config) (s : State) (trigger : Trigger) (idle : Bool) (reading : Reading) (saveOk : Bool) :
    State :=
  let streak := count c s.streak reading
  let flapping := reading == .gray && streak ≥ c.flap
  let started := if trigger = .alarm then s else
    { s with
      sinceIdle := 0
      early := s.early || s.sinceRun < c.interval
      sinceRun := if reading = .runFails then s.sinceRun else 0 }
  let r := { started with rebaseline := true, streak }
  if reading = .runFails then r
  else if idle && c.hold then
    { r with held := ⟨true, trigger, s.streak, flapping, 0⟩, heldReading := reading }
  else
    let out := { r with evidence := count c s.evidence reading, written := r.written ++ [⟨idle, flapping⟩] }
    -- Written only when the run changed the streak (`persister.otherRun`).
    if reading = .gray ∨ (reading = .clean ∧ s.streak > 0) then
      save { out with cur := { out.cur with streak, updated := 0 } } saveOk
    else out

def tick (c : Config) (s : State) (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool) : State :=
  let o := older c s
  if poll = .pollFails then o
  else if o.rebaseline then
    -- No verdict and no run.
    { settle c o poll saveOk with rebaseline := false }
  else
    let settled := settle c o poll saveOk
    if alarm then engineRun c settled .alarm (poll == .hostIdle) reading saveOk
    else if poll = .hostIdle ∧ o.sinceIdle ≥ c.interval then engineRun c settled .idle true reading saveOk
    else settled

/-- A tick, with the verdict of `misjudged`: without a hold, or with a verdict from the wrong
poll, a report claims an idle host that no clean poll has shown. -/
def judgedTick (c : Config) (s : State) (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool) : State :=
  let t := tick c s poll alarm reading saveOk
  let proven := if s.held.held && !s.rebaseline && poll == .hostIdle then 1 else 0
  { t with misjudged := s.misjudged || t.written.countP (·.idle) > proven }

/-- What is lost with the process. -/
def ended (c : Config) (s : State) : State :=
  { s with up := false, streak := 0, held := {}, rebaseline := true, sinceIdle := c.interval,
           cur := noFile c, dirty := false }

/-- The daemon stops: a held run is not confirmed any more, but it did run
(`persister.shutdown`). -/
def stop (c : Config) (s : State) (saveOk : Bool) : State :=
  let o := newStep s
  let h := o.held
  let streak := if h.held && c.stopRollsBack then h.before else o.streak
  let last := if h.held && h.trigger == .idle && c.stopCountsRun then h.age else o.cur.lastIdle
  let closing := { o with cur := { o.cur with streak, lastIdle := last } }
  ended c (if o.dirty || h.held then save closing saveOk else closing)

def crash (c : Config) (s : State) : State := ended c (newStep s)

/-- The daemon starts (`persister.restore`, `state.Store.Load`). -/
def start (c : Config) (s : State) (reboot : Bool) : State :=
  let o := newStep s
  let f := if reboot && o.file.present then { o.file with thisBoot := false } else o.file
  let last := min f.updated f.lastIdle
  let usable := f.present && (!c.checkBoot || f.thisBoot) && last < c.old
  -- The first idle run after a reboot is not held back.
  let fresh := { o with up := true, file := f, sinceRun := if reboot then c.interval else o.sinceRun }
  -- The links retrain on a reboot, so the runs before it are no evidence.
  let evidence := if reboot then 0 else o.evidence
  if usable || (!c.checkAge && f.present && f.thisBoot) then
    { fresh with streak := f.streak, sinceIdle := min f.lastIdle c.interval, cur := f, dirty := true,
                 restored := some last, evidence }
  -- A daemon that starts from nothing starts its count over.
  else { fresh with evidence := 0 }

inductive Action where
  | tick (poll : Poll) (alarm : Bool) (reading : Reading) (saveOk : Bool)
  | stop (saveOk : Bool)
  | crash
  | start (reboot : Bool)
  | stayDown
  deriving DecidableEq, Repr

def init (c : Config) : State :=
  { sinceIdle := c.interval, cur := noFile c, file := noFile c, sinceRun := c.interval }

def next (c : Config) (s : State) : Action → Option State
  | .tick poll alarm reading saveOk =>
    if s.up && (saveOk || c.savesFail) then some (judgedTick c s poll alarm reading saveOk) else none
  | .stop saveOk => if s.up && (saveOk || c.savesFail) then some (stop c s saveOk) else none
  | .crash => if s.up && c.crashes then some (crash c s) else none
  | .start reboot => if !s.up then some (start c s reboot) else none
  | .stayDown => if !s.up then some (older c s) else none

abbrev system (c : Config) : Lts := ⟨State, Action, init c, next c⟩

end Hostping.IdleRun
