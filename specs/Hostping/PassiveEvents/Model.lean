import Hostping.Lts

/-!
# The reports of uncorrectable PCIe link errors

Every window that counted an error is named by at least two reports, whatever the
polls, the engine runs and the next errors do in between.

The model states the contract of `docs/design.md` ("What is reported" under "Passive
PCIe link monitoring"). The code is `internal/agent/passive.go` and `daemon.tick`.

A step is one tick of the daemon's loop: a monitor poll with its passive PCIe
reading, the held idle-mode report that the poll settles, and then either an engine
run or the passive report that is due. What the poll finds is the action.

An event is a number: `n` is the n-th window that counted an uncorrectable error on the
watched link, and 0 is "none".
-/

namespace Hostping.PassiveEvents

/-- An event that a newer one replaced before two reports had named it. -/
structure Owed where
  win : Nat
  reports : Nat
  deriving DecidableEq, Repr, Hashable

/-- What the daemon keeps of the link's last event (`passiveEvent`). -/
structure Track where
  win : Nat := 0
  /-- The reports that named it. -/
  reports : Nat := 0
  /-- Its finding has ended. -/
  ended : Bool := false
  /-- The older events that are still owed a report, oldest first. -/
  previous : List Owed := []
  deriving DecidableEq, Repr, Hashable

/-- The report of an idle-mode run that waits for a clean poll (`idleHold`): the
findings that the run was handed, and the ticks since the run. -/
structure Held where
  held : Bool := false
  win : Nat := 0
  rate : Bool := false
  age : Nat := 0
  deriving DecidableEq, Repr, Hashable

inductive Kind where
  | passive | engine
  deriving DecidableEq, Repr, Hashable

/-- A report that was written, by the causes it names. -/
structure Report where
  kind : Kind
  events : List Nat
  rate : Bool
  deriving DecidableEq, Repr, Hashable

/-- What a passive sample says about the link's finding. -/
inductive Sample where
  /-- A new window counted an error. -/
  | counted
  | unchanged
  /-- The finding has ended. -/
  | ends
  deriving DecidableEq, Repr

inductive Poll where
  | fails | hostIdle | hostBusy
  deriving DecidableEq, Repr

structure State where
  /-- The event whose finding stands. -/
  finding : Nat := 0
  /-- Another link's error rate stands over its budget. -/
  rate : Bool := false
  track : Track := {}
  /-- Ticks since a report named the tracked event, up to `every`: that is "due", or none. -/
  sinceEvent : Nat
  /-- The same for the rate. -/
  sinceRate : Nat
  held : Held := {}
  /-- The next poll that succeeds only takes a baseline. -/
  rebaseline : Bool := true
  -- What happened, for the properties.
  /-- The reports that named each event, counted up to `REPORTS`. Event `e` is entry
  `e - 1`, so the events so far are 1 to the length. -/
  named : List Nat := []
  /-- The reports of this tick. -/
  written : List Report := []
  /-- This tick's poll failed. -/
  failed : Bool := false
  deriving DecidableEq, Repr, Hashable

/-- The parameters. The defaults of the mechanisms are the contract; without any one
of them a property is violated (`Witnesses.lean`). -/
structure Config where
  /-- How many errors can come; `none` is no limit. -/
  events : Option Nat := none
  /-- `--idle-interval` in ticks. -/
  every : Nat
  /-- `passiveHoldLimit` in ticks. -/
  holdLimit : Nat
  /-- An assumption: every report that is due is written. -/
  writesSucceed : Bool := true
  /-- An event whose finding ended stays until two reports named it, -/
  keepEnded : Bool := true
  /-- and so does one that a newer event replaced. -/
  keepReplaced : Bool := true
  /-- A replaced event is repeated until two reports named it, not once. -/
  countReplaced : Bool := true
  /-- The report of a run that was held while a newer event came counts for the events
  that it names. -/
  countHeld : Bool := true
  /-- An engine run's report only counts for the event it was handed. -/
  matchWindow : Bool := true
  /-- A held report stops the passive ones only for `holdLimit`, -/
  limitHold : Bool := true
  /-- and it does stop them until then. -/
  holdFirst : Bool := true
  deriving DecidableEq, Repr

/-- The mechanisms and the assumption are all in place. Every theorem about the
contract has this hypothesis and leaves the sizes open. -/
def Config.Contract (c : Config) : Prop :=
  c.writesSucceed ∧ c.keepEnded ∧ c.keepReplaced ∧ c.countReplaced ∧ c.countHeld ∧
  c.matchWindow ∧ c.limitHold ∧ c.holdFirst

instance (c : Config) : Decidable c.Contract := by unfold Config.Contract; infer_instance

/-- The reports that have to name an event (`passiveEventReports`). -/
def REPORTS : Nat := 2

/-- The events so far are 1 to this number. -/
def State.counted (s : State) : Nat := s.named.length

/-- How many reports named `e`, up to `REPORTS`. -/
def State.namedBy (s : State) (e : Nat) : Nat := s.named.getD (e - 1) 0

def State.tracked (s : State) : Bool := s.track.win != 0

def wins (l : List Owed) : List Nat := l.map (·.win)

/-- One report more has named the events up to `win` that are still owed. -/
def oneMore (c : Config) (l : List Owed) (win : Nat) : List Owed :=
  if !c.countReplaced then []
  else l.filterMap fun o =>
    if o.win > win then some o
    else if o.reports + 1 ≥ REPORTS then none
    else some { o with reports := o.reports + 1 }

/-- The passive reading of a poll (`passiveWatch.observe`): a new event starts a pair
of reports of its own, and is due at once. -/
def observe (c : Config) (s : State) (sample : Sample) (rate : Bool) : State :=
  let t := s.track
  let read := match sample with
    | .counted =>
      let win := s.counted + 1
      let last : Owed := ⟨t.win, t.reports⟩
      let kept :=
        if !c.keepReplaced then []
        else if t.win != 0 && t.reports < REPORTS then
          if c.countReplaced then t.previous ++ [last] else [last]
        else t.previous
      { s with finding := win, named := s.named ++ [0], sinceEvent := c.every,
               track := { win, reports := 0, ended := false, previous := kept } }
    | .unchanged => s
    | .ends =>
      if s.finding = 0 then s
      else if c.keepEnded && t.reports < REPORTS then
        { s with finding := 0, track := { t with ended := true } }
      else { s with finding := 0, track := {}, sinceEvent := c.every }
  { read with rate }

/-- Counts a report for every event in `events`. -/
def bump (named : List Nat) (events : List Nat) : List Nat :=
  named.mapIdx fun i n => if (i + 1) ∈ events then min (n + 1) REPORTS else n

def write (c : Config) (s : State) (r : Report) : State :=
  if c.writesSucceed then { s with written := s.written ++ [r], named := bump s.named r.events }
  else s

/-- A report named the tracked event, and with it those still owed
(`passiveWatch.emitted`). -/
def acknowledge (c : Config) (s : State) : State :=
  let t := { s.track with
    reports := min (s.track.reports + 1) REPORTS
    previous := oneMore c s.track.previous s.track.win }
  if t.ended && t.reports ≥ REPORTS then { s with sinceEvent := c.every, track := {} }
  else { s with sinceEvent := 0, track := t }

/-- An engine run's report: it was handed the findings `win` and `rate`. It also names
the events before `win` that are still owed, and counts for `win` and for those. -/
def engineReport (c : Config) (s : State) (win : Nat) (rate : Bool) : State :=
  let current := win != 0 && win == s.track.win
  let late := win != 0 && !current && c.countHeld && c.countReplaced
  let owed := if current || late then (wins s.track.previous).filter (· < win) else []
  let events := (if win = 0 then [] else [win]) ++ owed
  let out := write c s ⟨.engine, events, rate⟩
  let acked :=
    if current || (!c.matchWindow && win != 0 && s.track.win != 0) then acknowledge c out
    else if late then
      { out with track := { out.track with previous := oneMore c out.track.previous win } }
    else out
  { acked with sinceRate := if rate then 0 else acked.sinceRate }

/-- A cause that a passive report would name is due. -/
def due (c : Config) (s : State) : Bool :=
  (s.tracked && s.sinceEvent == c.every) || (s.rate && s.sinceRate == c.every)

/-- The passive report of this poll, if one is due (`daemon.reportPassive`). It names
every cause. -/
def passiveReport (c : Config) (s : State) : State :=
  if !due c s then s
  else
    let events := if s.tracked then s.track.win :: wins s.track.previous else []
    let out := write c s ⟨.passive, events, s.rate⟩
    let acked := if s.tracked then acknowledge c out else out
    { acked with sinceRate := if s.rate then 0 else acked.sinceRate }

/-- One tick passes. -/
def older (c : Config) (s : State) : State :=
  { s with
    sinceEvent := min (s.sinceEvent + 1) c.every
    sinceRate := min (s.sinceRate + 1) c.every
    held := if s.held.held then { s.held with age := min (s.held.age + 1) c.holdLimit } else s.held
    written := []
    failed := false }

/-- The first clean poll after an idle-mode run confirms its report or drops it
(`idleHold.resolve`). -/
def settle (c : Config) (s : State) (poll : Poll) : State :=
  if !s.held.held || s.rebaseline then s
  else
    let opened := { s with held := {} }
    if poll = .hostIdle then engineReport c opened s.held.win s.held.rate else opened

/-- A poll that fails settles nothing and starts no run. -/
def failedPoll (c : Config) (s : State) : State :=
  let f := { s with failed := true }
  if !s.held.held || !c.holdFirst || (c.limitHold && s.held.age ≥ c.holdLimit) then passiveReport c f
  else f

/-- The run takes no time here. On an idle host its report is held; a busy-mode run
expects load, so its report is written at once. -/
def engineRun (c : Config) (s : State) (poll : Poll) : State :=
  let r := { s with rebaseline := true }
  if poll = .hostIdle then { r with held := ⟨true, s.finding, s.rate, 0⟩ }
  else engineReport c r s.finding s.rate

def tick (c : Config) (s : State) (sample : Sample) (rate : Bool) (poll : Poll) (starts : Bool) : State :=
  let o := observe c (older c s) sample rate
  if poll = .fails then failedPoll c o
  else
    let settled := settle c o poll
    let ready := { settled with rebaseline := false }
    if starts then engineRun c ready poll
    else if settled.held.held && c.holdFirst then ready
    else passiveReport c ready

/-- What a tick finds, and whether it starts an engine run. -/
structure Action where
  sample : Sample
  rate : Bool
  poll : Poll
  starts : Bool
  deriving DecidableEq, Repr

/-- A finding ends only if it stands; a run needs a poll that is no baseline. -/
def enabled (c : Config) (s : State) (a : Action) : Bool :=
  (a.sample != .counted || c.events.all (s.counted < ·)) &&
  (a.sample != .ends || s.finding != 0) &&
  (!a.starts || (a.poll != .fails && !s.rebaseline))

def init (c : Config) : State := { sinceEvent := c.every, sinceRate := c.every }

def next (c : Config) (s : State) (a : Action) : Option State :=
  if enabled c s a then some (tick c s a.sample a.rate a.poll a.starts) else none

abbrev system (c : Config) : Lts := ⟨State, Action, init c, next c⟩

end Hostping.PassiveEvents
