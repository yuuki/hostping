import Hostping.TransitionSystem

/-!
# The reports of uncorrectable PCIe link errors

Every window that counted an uncorrectable error is an *event*, and the daemon has to name it in
two reports, whatever the polls, the engine runs and the next errors do in between. The contract is
in `docs/design.md` ("What is reported"); the code is `internal/agent/passive.go` and `daemon.tick`.

One step is one tick of the daemon's loop: a monitor poll with its passive PCIe reading, the held
idle-mode report that the poll settles, and then either an engine run or the passive report that is
due. What the poll finds is the choice of the environment (`Action`).

This file has definitions only. `Properties.lean` says what must hold, `Theorems.lean` that it does.
-/

namespace Hostping.Passive

/-! An event is the number of the window that counted the error, from 1. 0 is "none". -/

/-- An event that a newer one replaced before enough reports had named it. -/
structure Owed where
  /-- The event. -/
  win : Nat
  /-- How many reports have named it. -/
  reports : Nat
  deriving DecidableEq, Repr, Hashable

/-- What the daemon keeps of the link's last event (`passiveEvent`). -/
structure Track where
  /-- The event, 0 for none. -/
  win : Nat := 0
  /-- How many reports have named it, counted up to `Config.reports`. -/
  reports : Nat := 0
  /-- Its finding has ended. -/
  ended : Bool := false
  /-- The earlier events that are still owed a report, oldest first. -/
  previous : List Owed := []
  deriving DecidableEq, Repr, Hashable

/-- The report of an idle-mode run that waits for a clean poll (`idleHold`): the findings that the
run was handed, and the ticks since the run. -/
structure Held where
  /-- There is one. -/
  held : Bool := false
  /-- The event whose finding stood when the run started. -/
  win : Nat := 0
  /-- The error rate of the other link stood. -/
  rate : Bool := false
  /-- Ticks since the run, counted up to `Config.holdLimit`. -/
  age : Nat := 0
  deriving DecidableEq, Repr, Hashable

/-- Who wrote a report. -/
inductive ReportKind where
  /-- The passive report of a tick without a run. -/
  | passive
  /-- The report of an engine run. -/
  | engine
  deriving DecidableEq, Repr, Hashable

/-- A report that was written, by the causes it names. -/
structure Report where
  /-- Who wrote it. -/
  kind : ReportKind
  /-- The events it names. -/
  events : List Nat
  /-- It names the error rate of the other link. -/
  rate : Bool
  deriving DecidableEq, Repr, Hashable

/-- What a passive sample says about the link's finding. -/
inductive Sample where
  /-- A new window counted an error. -/
  | counted
  /-- Nothing new. -/
  | unchanged
  /-- The finding has ended. -/
  | ends
  deriving DecidableEq, Repr, Hashable

/-- What the monitor poll finds. -/
inductive Poll where
  /-- It fails. -/
  | fails
  /-- It succeeds on an idle host. -/
  | hostIdle
  /-- It succeeds on a host that is not idle. -/
  | hostBusy
  deriving DecidableEq, Repr, Hashable

/-- The size of an instance, one assumption, and the mechanisms of the contract. Every mechanism is
on in the contract (`Config.Contract`). Without any one of them a property is violated, which
`Counterexamples.lean` proves. -/
structure Config where
  /-- `--idle-interval` in ticks. -/
  every : Nat
  /-- `passiveHoldLimit` in ticks. -/
  holdLimit : Nat
  /-- How many reports have to name an event (`passiveEventReports`). -/
  reports : Nat := 2
  /-- The most events of an execution, for the finite instances. `none`: no bound. -/
  maxEvents : Option Nat := none
  /-- Assumption: every report that is due is written. A passive report that fails to be written
  counts as named and is not retried. -/
  writesSucceed : Bool := true
  /-- An event whose finding ended stays until enough reports named it. -/
  keepEnded : Bool := true
  /-- So does one that a newer event replaced. -/
  keepReplaced : Bool := true
  /-- A replaced event is repeated until enough reports named it, not once. -/
  countReplaced : Bool := true
  /-- The report of a run that was held while a newer event came counts for the events it names. -/
  countHeld : Bool := true
  /-- The report of an engine run only counts for the event it was handed. -/
  matchWindow : Bool := true
  /-- A held report stops the passive ones only up to `holdLimit`. -/
  limitHold : Bool := true
  /-- It does stop them until then. -/
  holdFirst : Bool := true
  deriving DecidableEq, Repr

/-- The state of the daemon, then what happened, which only the properties read. -/
structure State where
  /-- The event whose finding stands in the passive reading. -/
  finding : Nat := 0
  /-- Another link's error rate stands over its budget. -/
  rate : Bool := false
  /-- The daemon's bookkeeping of the last event. -/
  track : Track := {}
  /-- Ticks since a report named the tracked event, up to `Config.every`, which is "due" or "none". -/
  sinceEvent : Nat
  /-- The same for the rate. -/
  sinceRate : Nat
  /-- The held report. -/
  held : Held := {}
  /-- The next poll that succeeds only takes a baseline. -/
  rebaseline : Bool := true
  /-- History: how many reports named each event, counted up to `Config.reports`. Event `e` is at
  index `e - 1`, so the length is the number of events so far. -/
  named : List Nat := []
  /-- History: the reports of this tick. -/
  written : List Report := []
  /-- History: the poll of this tick failed. -/
  failed : Bool := false
  deriving DecidableEq, Repr, Hashable

namespace State

/-- The events so far are 1 to `counted`. -/
def counted (s : State) : Nat := s.named.length

/-- How many reports named an event. -/
def namedBy (s : State) (e : Nat) : Nat := s.named.getD (e - 1) 0

end State

/-- What the environment chooses for one tick. -/
structure Action where
  /-- The passive sample of the watched link. -/
  sample : Sample
  /-- The error rate of the other link stands. -/
  rate : Bool
  /-- The result of the poll. -/
  poll : Poll
  /-- An engine run starts. -/
  starts : Bool
  deriving DecidableEq, Repr, Hashable

variable (c : Config)

/-- The daemon just started. -/
def init : State := { sinceEvent := c.every, sinceRate := c.every }

/-- The events in a list of owed ones. -/
def wins (l : List Owed) : List Nat := l.map (·.win)

/-- One report more has named the owed events up to `win`. -/
def oneMore (l : List Owed) (win : Nat) : List Owed :=
  if c.countReplaced then
    l.filterMap fun o =>
      if o.win > win then some o
      else if o.reports + 1 ≥ c.reports then none
      else some { o with reports := o.reports + 1 }
  else []

/-- The owed events once a newer one replaces the tracked one. -/
def replace (t : Track) : List Owed :=
  if !c.keepReplaced then []
  else if t.win ≠ 0 ∧ t.reports < c.reports then
    if c.countReplaced then t.previous ++ [⟨t.win, t.reports⟩] else [⟨t.win, t.reports⟩]
  else t.previous

/-- The passive reading of a poll (`passiveWatch.observe`). A new event starts reports of its own
and is due at once. -/
def observe (s : State) (sample : Sample) (rate : Bool) : State :=
  match sample with
  | .counted =>
    { s with
      rate, finding := s.counted + 1, named := s.named ++ [0], sinceEvent := c.every
      track := { win := s.counted + 1, previous := replace c s.track } }
  | .unchanged => { s with rate }
  | .ends =>
    if c.keepEnded ∧ s.track.reports < c.reports then
      { s with rate, finding := 0, track := { s.track with ended := true } }
    else { s with rate, finding := 0, track := {}, sinceEvent := c.every }

/-- A report reaches its outputs. -/
def write (s : State) (r : Report) : State :=
  if c.writesSucceed then
    { s with
      written := s.written ++ [r]
      named := s.named.mapIdx fun i n => if i + 1 ∈ r.events then min (n + 1) c.reports else n }
  else s

/-- A report named the tracked event, and with it those still owed (`passiveWatch.emitted`). -/
def acknowledge (s : State) : State :=
  let t := { s.track with
    reports := min (s.track.reports + 1) c.reports, previous := oneMore c s.track.previous s.track.win }
  if t.ended ∧ t.reports ≥ c.reports then { s with sinceEvent := c.every, track := {} }
  else { s with sinceEvent := 0, track := t }

/-- The report of an engine run that was handed the findings `win` and `rate`. It also names the
events before `win` that are still owed, and counts for `win` and for those. -/
def engineReport (s : State) (win : Nat) (rate : Bool) : State :=
  let current := win ≠ 0 ∧ win = s.track.win
  let late := win ≠ 0 ∧ win ≠ s.track.win ∧ c.countHeld ∧ c.countReplaced
  let owed := if current ∨ late then (wins s.track.previous).filter (· < win) else []
  let out := write c s ⟨.engine, owed ++ (if win = 0 then [] else [win]), rate⟩
  let acked :=
    if current ∨ (!c.matchWindow ∧ win ≠ 0 ∧ s.track.win ≠ 0) then acknowledge c out
    else if late then { out with track := { out.track with previous := oneMore c out.track.previous win } }
    else out
  if rate then { acked with sinceRate := 0 } else acked

/-- A cause that a passive report would name is due. -/
def Due (s : State) : Prop :=
  (s.track.win ≠ 0 ∧ s.sinceEvent = c.every) ∨ (s.rate ∧ s.sinceRate = c.every)

instance (s : State) : Decidable (Due c s) := by unfold Due; infer_instance

/-- The passive report of this poll, if one is due. It names every cause. -/
def passiveReport (s : State) : State :=
  if Due c s then
    let events := if s.track.win ≠ 0 then wins s.track.previous ++ [s.track.win] else []
    let out := write c s ⟨.passive, events, s.rate⟩
    let acked := if s.track.win ≠ 0 then acknowledge c out else out
    if s.rate then { acked with sinceRate := 0 } else acked
  else s

/-- One tick passes. -/
def older (s : State) : State :=
  { s with
    sinceEvent := min (s.sinceEvent + 1) c.every
    sinceRate := min (s.sinceRate + 1) c.every
    held := if s.held.held then { s.held with age := min (s.held.age + 1) c.holdLimit } else s.held
    written := []
    failed := false }

/-- The first clean poll after an idle-mode run confirms its report or drops it
(`idleHold.resolve`). The poll right after the run is no clean one. -/
def settle (s : State) (idle : Bool) : State :=
  if s.held.held ∧ !s.rebaseline then
    let dropped := { s with held := {} }
    if idle then engineReport c dropped s.held.win s.held.rate else dropped
  else s

/-- A poll that fails settles nothing and starts no run. -/
def failedPoll (s : State) : State :=
  let f := { s with failed := true }
  if !s.held.held ∨ !c.holdFirst ∨ (c.limitHold ∧ s.held.age ≥ c.holdLimit) then passiveReport c f else f

/-- The run takes no time here. On an idle host its report is held. A busy-mode run expects load,
so its report is written at once. -/
def engineRun (s : State) (idle : Bool) : State :=
  let r := { s with rebaseline := true }
  if idle then { r with held := { held := true, win := s.finding, rate := s.rate, age := 0 } }
  else engineReport c r s.finding s.rate

/-- A poll that succeeds. -/
def cleanPoll (s : State) (idle starts : Bool) : State :=
  let ready := { settle c s idle with rebaseline := false }
  if starts then engineRun c ready idle
  else if ready.held.held ∧ c.holdFirst then ready
  else passiveReport c ready

/-- One tick of the daemon (`daemon.tick`). -/
def tick (s : State) (a : Action) : State :=
  let o := observe c (older c s) a.sample a.rate
  match a.poll with
  | .fails => failedPoll c o
  | .hostIdle => cleanPoll c o true a.starts
  | .hostBusy => cleanPoll c o false a.starts

/-- What the environment may choose. An engine run needs a poll that succeeds and is no baseline;
the daemon decides that, so the replay of the traces checks it. -/
def Allowed (s : State) (a : Action) : Prop :=
  (a.sample = .counted → ∀ m ∈ c.maxEvents, s.counted < m) ∧
  (a.sample = .ends → s.finding ≠ 0) ∧
  (a.starts → a.poll ≠ .fails ∧ !s.rebaseline)

instance (s : State) (a : Action) : Decidable (Allowed c s a) := by unfold Allowed; infer_instance

/-- The transition system. -/
@[reducible] def system : TransitionSystem where
  State := State
  Action := Action
  init := init c
  step s a := if Allowed c s a then some (tick c s a) else none

end Hostping.Passive
