// The reports of uncorrectable PCIe link errors: every window that counted one is
// named by at least two reports, whatever the polls, the engine runs and the
// next errors do in between.
//
// The model states the contract of docs/design.md ("What is reported"
// under "Passive PCIe link monitoring"), not the code of internal/agent. The code
// is compared with it by internal/agent/passive_mbt_test.go. README.md in this
// directory explains the properties, the assumptions and how to run the checks;
// checks.json lists every check with its expected outcome.
//
// A step is one tick of the daemon's loop: a monitor poll with its passive PCIe
// reading, the held idle-mode report that the poll settles, and then either an
// engine run or the passive report that is due. What the poll finds is
// nondeterministic.

module passive_events {

  // ------------------------------------------------------------------ types

  // The n-th window that counted an uncorrectable error on the watched link. 0 is
  // "none".
  type Event = int

  // An event that a newer one replaced before two reports had named it.
  type Owed = { win: Event, reports: int }

  // What the daemon keeps of the link's last event: how many reports named it,
  // whether its finding has ended, and the older events that are still owed.
  type Track = { win: Event, reports: int, ended: bool, previous: List[Owed] }

  // The report of an idle-mode run that waits for a clean poll: the findings that
  // the run was handed, and the ticks since the run.
  type Held = { held: bool, win: Event, rate: bool, age: int }

  type Kind = Passive | Engine
  // A report that was written, by the causes it names.
  type Report = { kind: Kind, events: Set[Event], rate: bool }

  // What a passive sample says about the link's finding: a new window counted an
  // error, nothing new, or the finding has ended.
  type Sample = Counted | Unchanged | Ends
  type Poll = Fails | HostIdle | HostBusy

  type State = {
    // The passive reading.
    finding: Event,          // the event whose finding stands
    rate: bool,              // another link's error rate stands over its budget
    // The daemon.
    track: Track,
    sinceEvent: int,         // ticks since a report named the tracked event; EVERY is "due", or none
    sinceRate: int,          // the same for the rate
    held: Held,
    rebaseline: bool,        // the next poll that succeeds only takes a baseline
    // What happened, for the properties.
    counted: Event,          // the events so far are 1 to counted
    named: Event -> int,     // the reports that named an event, counted up to REPORTS
    written: List[Report],   // the reports of this tick
    failed: bool,            // this tick's poll failed
  }

  // -------------------------------------------------------------- constants

  // The size of the instance: the events, and --idle-interval and the limit of a
  // held report (passiveHoldLimit) in ticks.
  const EVENTS: int
  const EVERY: int
  const HOLD_LIMIT: int

  // Every report that is due is written. An assumption: a passive report that fails to
  // be written counts as named, and is not retried. (The report of an engine run that
  // fails to be written does not count; the model does not tell the two apart.)
  const WRITES_SUCCEED: bool

  // Mechanisms of the contract. Each is true in the contract; without any one of
  // them a property is violated.
  const KEEP_ENDED: bool       // an event whose finding ended stays until two reports named it
  const KEEP_REPLACED: bool    // and so does one that a newer event replaced
  // A replaced event is repeated until two reports named it, not once.
  const COUNT_REPLACED: bool
  // The report of a run that was held while a newer event came counts for the events
  // that it names.
  const COUNT_HELD: bool
  const MATCH_WINDOW: bool     // an engine run's report only counts for the event it was handed
  const LIMIT_HOLD: bool       // a held report stops the passive ones only for HOLD_LIMIT
  const HOLD_FIRST: bool       // it does stop them until then

  // ------------------------------------------------------------- the daemon

  pure val REPORTS = 2   // that have to name an event (passiveEventReports)
  pure val NO_TRACK: Track = { win: 0, reports: 0, ended: false, previous: [] }
  pure val NO_HELD: Held = { held: false, win: 0, rate: false, age: 0 }

  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def winsOf(l: List[Owed]): Set[Event] = l.foldl(Set(), (acc, o) => acc.union(Set(o.win)))

  // One report more has named the events up to win that are still owed.
  pure def oneMore(l: List[Owed], win: Event): List[Owed] =
    if (not(COUNT_REPLACED)) []
    else l.foldl([], (acc, o) =>
      if (o.win > win) acc.append(o)
      else if (o.reports + 1 >= REPORTS) acc
      else acc.append({ ...o, reports: o.reports + 1 }))

  // The passive reading of a poll: a new event starts a pair of reports of its
  // own, and is due at once.
  pure def observe(s: State, sample: Sample, rate: bool): State = {
    val t = s.track
    val read = match sample {
      | Counted => {
          val win = s.counted + 1
          val kept = if (not(KEEP_REPLACED)) []
            else if (t.win != 0 and t.reports < REPORTS) {
              val last = { win: t.win, reports: t.reports }
              if (COUNT_REPLACED) t.previous.append(last) else [last]
            } else t.previous
          { ...s, finding: win, counted: win, sinceEvent: EVERY,
            track: { win: win, reports: 0, ended: false, previous: kept } }
        }
      | Unchanged => s
      | Ends =>
          if (s.finding == 0) s
          else if (KEEP_ENDED and t.reports < REPORTS) { ...s, finding: 0, track: { ...t, ended: true } }
          else { ...s, finding: 0, track: NO_TRACK, sinceEvent: EVERY }
    }
    { ...read, rate: rate }
  }

  pure def write(s: State, r: Report): State = {
    ...s, written: if (WRITES_SUCCEED) s.written.append(r) else s.written,
    named: if (not(WRITES_SUCCEED)) s.named
      else s.named.keys().mapBy(e => if (r.events.contains(e)) min(s.named.get(e) + 1, REPORTS) else s.named.get(e)),
  }

  // A report that names the tracked event, and with it those still owed.
  pure def acknowledge(s: State): State = {
    val t = { ...s.track, reports: min(s.track.reports + 1, REPORTS), previous: oneMore(s.track.previous, s.track.win) }
    if (t.ended and t.reports >= REPORTS) { ...s, sinceEvent: EVERY, track: NO_TRACK }
    else { ...s, sinceEvent: 0, track: t }
  }

  // An engine run's report: it was handed the findings win and rate. It also names the
  // events before win that are still owed, and counts for win and for those.
  pure def engineReport(s: State, win: Event, rate: bool): State = {
    val current = win != 0 and win == s.track.win
    val late = win != 0 and not(current) and COUNT_HELD and COUNT_REPLACED
    val owed = if (current or late) winsOf(s.track.previous).filter(e => e < win) else Set()
    val events = Set(win).union(owed).exclude(Set(0))
    val out = s.write({ kind: Engine, events: events, rate: rate })
    val acked = if (current or (not(MATCH_WINDOW) and win != 0 and s.track.win != 0)) acknowledge(out)
      else if (late) { ...out, track: { ...out.track, previous: oneMore(out.track.previous, win) } }
      else out
    { ...acked, sinceRate: if (rate) 0 else acked.sinceRate }
  }

  pure def tracked(s: State): bool = s.track.win != 0
  // A cause that a passive report would name is due.
  pure def due(s: State): bool =
    or { s.tracked() and s.sinceEvent == EVERY, s.rate and s.sinceRate == EVERY }

  // The passive report of this poll, if one is due. It names every cause.
  pure def passiveReport(s: State): State =
    if (not(due(s))) s
    else {
      val events = if (s.tracked()) Set(s.track.win).union(winsOf(s.track.previous)) else Set()
      val out = s.write({ kind: Passive, events: events, rate: s.rate })
      val acked = if (s.tracked()) acknowledge(out) else out
      { ...acked, sinceRate: if (s.rate) 0 else acked.sinceRate }
    }

  pure def older(s: State): State = { ...s,
    sinceEvent: min(s.sinceEvent + 1, EVERY), sinceRate: min(s.sinceRate + 1, EVERY),
    held: if (s.held.held) { ...s.held, age: min(s.held.age + 1, HOLD_LIMIT) } else s.held,
    written: [], failed: false }

  // The first clean poll after an idle-mode run confirms its report or drops it.
  pure def settle(s: State, poll: Poll): State =
    if (not(s.held.held) or s.rebaseline) s
    else {
      val open = { ...s, held: NO_HELD }
      if (poll == HostIdle) engineReport(open, s.held.win, s.held.rate) else open
    }

  // A poll that fails settles nothing and starts no run.
  pure def failedPoll(s: State): State = {
    val f = { ...s, failed: true }
    if (not(s.held.held) or not(HOLD_FIRST) or (LIMIT_HOLD and s.held.age >= HOLD_LIMIT)) passiveReport(f) else f
  }

  // The run takes no time here. On an idle host its report is held; a busy-mode
  // run expects load, so its report is written at once.
  pure def engineRun(s: State, poll: Poll): State = {
    val r = { ...s, rebaseline: true }
    if (poll == HostIdle) { ...r, held: { held: true, win: s.finding, rate: s.rate, age: 0 } }
    else engineReport(r, s.finding, s.rate)
  }

  pure def tick(s: State, sample: Sample, rate: bool, poll: Poll, starts: bool): State = {
    val o = s.older().observe(sample, rate)
    if (poll == Fails) failedPoll(o)
    else {
      val settled = settle(o, poll)
      val ready = { ...settled, rebaseline: false }
      if (starts) engineRun(ready, poll)
      else if (settled.held.held and HOLD_FIRST) ready
      else passiveReport(ready)
    }
  }

  // ------------------------------------------------------------------ steps

  var s: State

  action init = s' = {
    finding: 0, rate: false, track: NO_TRACK, sinceEvent: EVERY, sinceRate: EVERY,
    held: NO_HELD, rebaseline: true, counted: 0, named: 1.to(EVENTS).mapBy(_ => 0),
    written: [], failed: false,
  }

  // A run needs a poll that is no baseline.
  action daemonTick(sample: Sample, rate: bool, poll: Poll, starts: bool): bool = all {
    sample == Counted implies s.counted < EVENTS,
    sample == Ends implies s.finding != 0,
    starts implies (poll != Fails and not(s.rebaseline)),
    s' = s.tick(sample, rate, poll, starts),
  }

  pure val SAMPLES: Set[Sample] = Set(Counted, Unchanged, Ends)

  action step = {
    nondet sample = oneOf(SAMPLES)
    nondet rate = oneOf(Set(true, false))
    nondet poll = oneOf(Set(Fails, HostIdle, HostBusy))
    nondet starts = oneOf(Set(true, false))
    daemonTick(sample, rate, poll, starts)
  }

  // The same steps for random sampling, which drops a step that is not enabled.
  // Not used by the model checker.
  action sampleStep = {
    nondet sample = oneOf(SAMPLES.filter(x => and { x == Counted implies s.counted < EVENTS, x == Ends implies s.finding != 0 }))
    nondet rate = oneOf(Set(true, false))
    nondet poll = oneOf(Set(Fails, HostIdle, HostBusy))
    nondet starts = oneOf(if (poll == Fails or s.rebaseline) Set(false) else Set(true, false))
    daemonTick(sample, rate, poll, starts)
  }

  // ----------------------------------------------------------------- safety

  pure def owes(s: State, e: Event): bool = s.track.win == e or winsOf(s.track.previous).contains(e)

  // An event that fewer than two reports named is not forgotten.
  val NoEventForgotten: bool = 1.to(s.counted).forall(e => s.named.get(e) < REPORTS implies s.owes(e))

  // The daemon counts every report that named an event, and no other. So an event
  // that is repeated after a newer one came is named by two reports, not by more.
  val CountsAreExact: bool = and {
    s.tracked() implies s.track.reports == s.named.get(s.track.win),
    s.track.previous.foldl(true, (ok, o) => ok and o.reports == s.named.get(o.win)),
  }

  // A cause that is due waits for nothing but a held report, or for the next poll
  // when this one started an engine run.
  val NothingOverdue: bool = s.due() implies (s.held.held or s.rebaseline)
  // And when the polls fail, for no longer than HOLD_LIMIT.
  val HoldIsLimited: bool = (s.due() and s.failed) implies s.held.age < HOLD_LIMIT

  // A passive report never comes while a held report may still name its causes.
  val HeldReportFirst: bool = s.written.foldl(true, (ok, r) =>
    ok and (r.kind == Passive implies (not(s.held.held) or (s.failed and s.held.age >= HOLD_LIMIT))))

  // An event whose finding ended is dropped once two reports named it.
  val EndedIsDropped: bool = s.track.ended implies s.track.reports < REPORTS

  // --------------------------------------------------------------- liveness

  action quiet(sample: Sample, rate: bool): bool = all { not(s.rebaseline), any {
    daemonTick(sample, rate, HostIdle, false), daemonTick(sample, rate, HostBusy, false) } }
  action quietTick = {
    nondet sample = oneOf(SAMPLES)
    nondet rate = oneOf(Set(true, false))
    quiet(sample, rate)
  }
  action goodTick = {
    nondet sample = oneOf(SAMPLES)
    nondet rate = oneOf(Set(true, false))
    nondet poll = oneOf(Set(HostIdle, HostBusy))
    nondet starts = oneOf(Set(true, false))
    daemonTick(sample, rate, poll, starts)
  }

  // Polls succeed again and again:
  temporal PollsSucceed: bool = goodTick.weakFair(s)
  // Clean polls that start no run come again and again. The cooldowns and
  // --idle-interval see to it.
  temporal RunsPause: bool = quietTick.strongFair(s)
  // The loop goes on:
  temporal LoopRuns: bool = step.weakFair(s)

  temporal NamedTwice: bool = 1.to(EVENTS).forall(e =>
    always(s.counted >= e implies eventually(s.named.get(e) >= REPORTS)))

  temporal EveryEventNamedTwice: bool = (PollsSucceed and RunsPause) implies NamedTwice
  temporal NamedTwiceWhenPollsFail: bool = (LoopRuns and eventually(always(s.failed))) implies NamedTwice
  temporal NamedTwiceWithoutPause: bool = PollsSucceed implies NamedTwice

  // -------------------------------------------------------------- witnesses
  //
  // Each says that a situation never occurs, and must be violated.

  val NeverTwoOwed: bool = s.track.previous.length() < 2
  val NeverStaleHeld: bool = not(s.held.held and s.held.win != 0 and s.held.win != s.track.win)
  val NeverBothKinds: bool = s.written.length() < 2
  val NeverAllNamed: bool = not(s.counted == EVENTS and s.named.keys().forall(e => s.named.get(e) >= REPORTS))
}

// ----------------------------------------------------------------- instances

module contract {
  import passive_events(EVENTS = 3, EVERY = 3, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

// The contract at the size that the liveness checks can handle.
module small {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

// The contract with more events than the model checker could explore, for the
// model-based test.
module replayed {
  import passive_events(EVENTS = 12, EVERY = 4, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

// The contract without an assumption: reports that are due cannot be written.
module lost_writes {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = false,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

// Each of the following is the contract without one mechanism.

module ended_dropped {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = false, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

module replaced_dropped {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = false, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

// A replaced event is repeated by one report only, as the daemon did up to 0.4.0.
module replaced_repeated_once {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = false, COUNT_HELD = true, MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}

module any_window {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true, MATCH_WINDOW = false,
    LIMIT_HOLD = true, HOLD_FIRST = true).*
}

module endless_hold {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = false, HOLD_FIRST = true).*
}

module passive_first {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = true,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = false).*
}

module held_not_counted {
  import passive_events(EVENTS = 2, EVERY = 2, HOLD_LIMIT = 2, WRITES_SUCCEED = true,
    KEEP_ENDED = true, KEEP_REPLACED = true, COUNT_REPLACED = true, COUNT_HELD = false,
    MATCH_WINDOW = true, LIMIT_HOLD = true, HOLD_FIRST = true).*
}
