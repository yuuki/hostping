// The streaks of the daemon across idle-mode runs, discards and restarts: what a
// run that was not confirmed has seen never counts as evidence, in memory or in the
// state file.
//
// A streak is the number of consecutive runs that read a link gray; --flap-window of
// them make a flapping diagnosis. The model follows one link. It states the contract
// of docs/design.md ("Flapping", "Triggers") and docs/operations.md ("--state-dir"),
// not the code of internal/agent. The code is compared with it by
// internal/agent/idle_run_mbt_test.go. README.md in this directory explains the
// properties, the assumptions and how to run the checks; checks.json lists every
// check with its expected outcome.
//
// A step is one tick of the daemon's loop, or the end or the start of the daemon.

module idle_run {

  // ------------------------------------------------------------------ types

  // What a run reads of the link. A run that did not test it says nothing; a run
  // can also fail as a whole.
  type Reading = Gray | Clean | Untested | RunFails

  // What a clean poll says. Unknown is not idle.
  type Poll = PollFails | HostIdle | HostBusy | HostUnknown

  // Idle: the scheduled idle run. Alarm: a mutual alarm, in idle mode on an idle
  // host and in busy mode otherwise, also when a GPU could not be read.
  type Trigger = Idle | Alarm

  // The report of an idle-mode run that waits for a clean poll, with the streak from
  // before the run.
  type Held = { held: bool, trigger: Trigger, before: int, flapping: bool, age: int }

  // A report that was written.
  type Report = { idle: bool, flapping: bool }

  // --state-dir: the streak, the age of the last run in it, and that of the last
  // scheduled idle run. OLD is "none", or too old to matter.
  type File = { exists: bool, thisBoot: bool, streak: int, updated: int, lastIdle: int }

  type State = {
    up: bool,
    streak: int,           // the engine's, counted up to FLAP
    held: Held,
    rebaseline: bool,      // the next poll that succeeds only takes a baseline
    sinceIdle: int,        // the monitor's idle cadence: ticks since the last attempt
    cur: File,             // the file as the daemon would write it
    dirty: bool,           // cur is worth writing at the end
    file: File,            // the file on disk
    // What happened, for the properties.
    evidence: int,         // the streak of the confirmed runs alone, across restarts
    heldReading: Reading,  // what the last held run read
    written: List[Report], // the reports of this step
    sinceRun: int,         // ticks since the last scheduled idle run that measured, in any process
    early: bool,           // a scheduled idle run came before its interval was over
    misjudged: bool,       // an idle-mode report was written though the host was not idle after it
    restored: int,         // how old the last run in the restored file was; -1 in any other step
  }

  // -------------------------------------------------------------- constants

  // --flap-window, and --idle-interval in ticks.
  const FLAP: int
  const INTERVAL: int

  // Assumptions.
  const CRASHES: bool          // the daemon can end without writing its state
  const SAVES_FAIL: bool       // writing the state file can fail

  // Mechanisms of the contract. Each is true in the contract; without any one of
  // them a property is violated.
  const HOLD: bool             // the report of an idle-mode run waits for a clean poll
  const SKIP_BASELINE: bool    // the poll right after the run is no clean poll
  const ROLL_BACK: bool        // a discard restores the streak from before the run
  const STOP_ROLLS_BACK: bool  // so does the end of the daemon for a held run
  const STOP_COUNTS_RUN: bool  // which still counts for the idle cadence
  const CHECK_BOOT: bool       // a file of an earlier boot is not restored
  const CHECK_AGE: bool        // nor one whose last run is more than FLAP intervals old
  const CHECK_IDLE: bool       // a clean poll only confirms a run when the host is idle

  // ------------------------------------------------------------- the daemon

  pure val MAX_AGE: int = FLAP * INTERVAL
  pure val OLD: int = MAX_AGE + 1
  pure val NO_FILE: File = { exists: false, thisBoot: true, streak: 0, updated: OLD, lastIdle: OLD }
  pure val NO_HELD: Held = { held: false, trigger: Idle, before: 0, flapping: false, age: 0 }

  pure def min(a: int, b: int): int = if (a < b) a else b

  pure def count(streak: int, reading: Reading): int = match reading {
    | Gray => min(streak + 1, FLAP)
    | Clean => 0
    | Untested => streak
    | RunFails => streak
  }

  pure def save(s: State, ok: bool): State =
    { ...s, dirty: true, file: if (ok) { ...s.cur, exists: true, thisBoot: true } else s.file }

  pure def olderFile(f: File): File = { ...f, updated: min(f.updated + 1, OLD), lastIdle: min(f.lastIdle + 1, OLD) }
  pure def older(s: State): State = { ...s,
    sinceIdle: min(s.sinceIdle + 1, INTERVAL), sinceRun: min(s.sinceRun + 1, INTERVAL),
    held: if (s.held.held) { ...s.held, age: min(s.held.age + 1, OLD) } else s.held,
    cur: olderFile(s.cur), file: olderFile(s.file), written: [], restored: -1 }

  // A stop and a start take no time.
  pure def newStep(s: State): State = { ...s, written: [], restored: -1 }

  // The held report at the first clean poll after the run.
  pure def settle(s: State, poll: Poll, saveOk: bool): State =
    if (not(s.held.held) or (SKIP_BASELINE and s.rebaseline)) s
    else {
      val h = s.held
      val confirmed = poll == HostIdle or not(CHECK_IDLE)
      // Of the property, not of the daemon.
      val idleAfter = poll == HostIdle and not(s.rebaseline)
      val streak = if (confirmed or not(ROLL_BACK)) s.streak else h.before
      save({ ...s, held: NO_HELD, streak: streak,
        evidence: if (idleAfter) count(s.evidence, s.heldReading) else s.evidence,
        written: if (confirmed) s.written.append({ idle: true, flapping: h.flapping }) else s.written,
        cur: { ...s.cur, streak: streak,
          updated: if (confirmed) h.age else s.cur.updated,
          lastIdle: if (h.trigger == Idle) h.age else s.cur.lastIdle },
      }, saveOk)
    }

  // The engine run of this poll; it takes no time here.
  pure def engineRun(s: State, trigger: Trigger, idle: bool, reading: Reading, saveOk: bool): State = {
    val streak = count(s.streak, reading)
    val flapping = reading == Gray and streak >= FLAP
    val started = if (trigger != Idle) s else { ...s,
      sinceIdle: 0, early: s.early or s.sinceRun < INTERVAL,
      sinceRun: if (reading == RunFails) s.sinceRun else 0 }
    val r = { ...started, rebaseline: true, streak: streak }
    if (reading == RunFails) r
    else if (idle and HOLD) { ...r, held: { held: true, trigger: trigger, before: s.streak, flapping: flapping, age: 0 }, heldReading: reading }
    else {
      val out = { ...r, evidence: count(s.evidence, reading), written: r.written.append({ idle: idle, flapping: flapping }) }
      // Written only when the run changed the streak.
      if (reading == Gray or (reading == Clean and s.streak > 0))
        save({ ...out, cur: { ...out.cur, streak: streak, updated: 0 } }, saveOk)
      else out
    }
  }

  pure def tick(s: State, poll: Poll, alarm: bool, reading: Reading, saveOk: bool): State = {
    val o = older(s)
    if (poll == PollFails) o
    else if (o.rebaseline) {
      // No verdict and no run.
      val settled = settle(o, poll, saveOk)
      { ...settled, rebaseline: false }
    } else {
      val settled = settle(o, poll, saveOk)
      if (alarm) engineRun(settled, Alarm, poll == HostIdle, reading, saveOk)
      else if (poll == HostIdle and o.sinceIdle >= INTERVAL) engineRun(settled, Idle, true, reading, saveOk)
      else settled
    }
  }

  // What is lost with the process.
  pure def ended(s: State): State = { ...s, up: false, streak: 0, held: NO_HELD, rebaseline: true,
    sinceIdle: INTERVAL, cur: NO_FILE, dirty: false }

  // The daemon stops: a held run is not confirmed any more, but it did run.
  pure def stop(s: State, saveOk: bool): State = {
    val o = newStep(s)
    val h = o.held
    val streak = if (h.held and STOP_ROLLS_BACK) h.before else o.streak
    val last = if (h.held and h.trigger == Idle and STOP_COUNTS_RUN) h.age else o.cur.lastIdle
    val closing = { ...o, cur: { ...o.cur, streak: streak, lastIdle: last } }
    ended(if (o.dirty or h.held) save(closing, saveOk) else closing)
  }

  pure def crash(s: State): State = ended(newStep(s))

  pure def start(s: State, reboot: bool): State = {
    val o = newStep(s)
    val f = if (reboot and o.file.exists) { ...o.file, thisBoot: false } else o.file
    val last = min(f.updated, f.lastIdle)
    val usable = f.exists and (CHECK_BOOT implies f.thisBoot) and last < OLD
    // The first idle run after a reboot is not held back.
    val fresh = { ...o, up: true, file: f, sinceRun: if (reboot) INTERVAL else o.sinceRun }
    // The links retrain on a reboot, so the runs before it are no evidence.
    val evidence = if (reboot) 0 else o.evidence
    if (usable or (not(CHECK_AGE) and f.exists and f.thisBoot))
      { ...fresh, streak: f.streak, sinceIdle: min(f.lastIdle, INTERVAL), cur: f, dirty: true, restored: last, evidence: evidence }
    // A daemon that starts from nothing starts its count over.
    else { ...fresh, evidence: 0 }
  }

  // ------------------------------------------------------------------ steps

  var s: State

  action init = s' = {
    up: true, streak: 0, held: NO_HELD, rebaseline: true, sinceIdle: INTERVAL,
    cur: NO_FILE, dirty: false, file: NO_FILE,
    evidence: 0, heldReading: Untested, written: [], sinceRun: INTERVAL, early: false, misjudged: false, restored: -1,
  }

  action daemonTick(poll: Poll, alarm: bool, reading: Reading, saveOk: bool): bool = all {
    s.up,
    saveOk or SAVES_FAIL,
    val t = tick(s, poll, alarm, reading, saveOk)
    // Without a hold, or with a verdict from the wrong poll, a report claims an idle
    // host that no clean poll has shown.
    val idle = t.written.foldl(0, (n, r) => if (r.idle) n + 1 else n)
    val proven = if (s.held.held and not(s.rebaseline) and poll == HostIdle) 1 else 0
    s' = { ...t, misjudged: s.misjudged or idle > proven },
  }
  action stopDaemon(saveOk: bool): bool = all { s.up, saveOk or SAVES_FAIL, s' = stop(s, saveOk) }
  action crashDaemon = all { s.up, CRASHES, s' = crash(s) }
  action startDaemon(reboot: bool): bool = all { not(s.up), s' = start(s, reboot) }
  action stayDown = all { not(s.up), s' = older(s) }

  pure val POLLS: Set[Poll] = Set(PollFails, HostIdle, HostBusy, HostUnknown)
  pure val READINGS: Set[Reading] = Set(Gray, Clean, Untested, RunFails)

  action anyTick = {
    nondet poll = oneOf(POLLS)
    nondet alarm = oneOf(Set(true, false))
    nondet reading = oneOf(READINGS)
    nondet saveOk = oneOf(Set(true, false))
    daemonTick(poll, alarm, reading, saveOk)
  }

  action step = any {
    anyTick,
    nondet saveOk = oneOf(Set(true, false))
    stopDaemon(saveOk),
    crashDaemon,
    nondet reboot = oneOf(Set(true, false))
    startDaemon(reboot),
    stayDown,
  }

  // The same steps for random sampling: an idle host and a gray link more often, so
  // that streaks grow. Not used by the model checker.
  action likelyTick = {
    nondet poll = oneOf(Set(PollFails, HostIdle, HostBusy, HostUnknown))
    nondet alarm = oneOf(Set(true, false))
    nondet reading = oneOf(READINGS)
    daemonTick(poll, alarm, reading, true)
  }
  action idleTick = {
    nondet poll = oneOf(Set(HostIdle))
    nondet alarm = oneOf(Set(true, false))
    nondet reading = oneOf(Set(Gray))
    daemonTick(poll, alarm, reading, true)
  }
  action sampleStep = if (s.up) any {
      idleTick, idleTick, idleTick, idleTick, idleTick, likelyTick, likelyTick, likelyTick,
      nondet saveOk = oneOf(Set(true))
      stopDaemon(saveOk),
      crashDaemon,
    } else any {
      nondet reboot = oneOf(Set(false))
      startDaemon(reboot),
      nondet reboot = oneOf(Set(true, false))
      startDaemon(reboot),
      stayDown,
    }

  // ----------------------------------------------------------------- safety

  // The streak that the daemon goes on with if the held run is not confirmed.
  val settledStreak: int = if (s.held.held) s.held.before else s.streak

  // While the daemon runs, the streak is that of the confirmed runs: a discarded run
  // leaves no trace, and neither a stop, a crash nor a restart adds or loses a run.
  val OnlyConfirmedRunsCount: bool = s.up implies settledStreak == s.evidence
  // Weaker: no streak is longer than the confirmed runs make it.
  val NoInventedStreak: bool = s.up implies settledStreak <= s.evidence

  // The file never holds the streak of a run that is not confirmed.
  val FileHoldsConfirmedRuns: bool = (s.file.exists and s.file.thisBoot and s.up) implies
    (s.file.streak == s.evidence or min(s.file.updated, s.file.lastIdle) == OLD)

  // A flapping diagnosis rests on FLAP confirmed runs in a row.
  val FlappingIsProven: bool = s.written.foldl(true, (ok, r) => ok and (r.flapping implies s.evidence >= FLAP))

  // Every idle-mode report was followed by a clean poll of an idle host.
  val IdleReportsAreConfirmed: bool = not(s.misjudged)

  // The last run in a restored file is no older than FLAP idle intervals. That can be a
  // discarded run, so the last one that counted for the streak can be older.
  val RestoredIsRecent: bool = s.restored <= MAX_AGE

  // No restart within one boot pulls a scheduled idle run forward, counted from the
  // last one that measured. One that failed is not in the file.
  val IdleCadenceKept: bool = not(s.early)

  // --------------------------------------------------------------- liveness

  action cleanTick = all { s.up, {
    nondet poll = oneOf(Set(HostIdle, HostBusy, HostUnknown))
    nondet alarm = oneOf(Set(true, false))
    nondet reading = oneOf(READINGS)
    daemonTick(poll, alarm, reading, true)
  } }
  // While the daemon runs, polls succeed again and again:
  temporal PollsSucceed: bool = cleanTick.strongFair(s)

  // A held report does not wait for ever: it is confirmed or dropped, or the daemon ends.
  temporal Settled: bool = always(s.held.held implies eventually(not(s.held.held) or s.held.age == 0))
  temporal HeldIsSettled: bool = PollsSucceed implies Settled

  // -------------------------------------------------------------- witnesses
  //
  // Each says that a situation never occurs, and must be violated.

  val NeverFlapping: bool = s.written.foldl(true, (ok, r) => ok and not(r.flapping))
  val NeverStreakRestored: bool = not(s.restored >= 0 and s.streak > 0)
}

// ----------------------------------------------------------------- instances

// The daemon stops in an orderly way. The idle cadence relies on that.
module contract {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

// The daemon can also be killed at any time.
module with_crashes {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = true, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

// The flap window of the daemon, for the model-based test.
module replayed {
  import idle_run(FLAP = 3, INTERVAL = 3, CRASHES = true, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

// The contract without an assumption: the state file cannot always be written.
module failing_saves {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = true, SAVES_FAIL = true, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

// Each of the following is the contract without one mechanism.

module no_hold {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = false,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

module baseline_poll_decides {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = false, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

module no_rollback {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = false, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

module stop_keeps_held_streak {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = false, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

module stop_forgets_held_run {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = false,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = true).*
}

module any_boot {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = false, CHECK_AGE = true, CHECK_IDLE = true).*
}

module any_age {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = false, CHECK_IDLE = true).*
}

module any_host {
  import idle_run(FLAP = 2, INTERVAL = 3, CRASHES = false, SAVES_FAIL = false, HOLD = true,
    SKIP_BASELINE = true, ROLL_BACK = true, STOP_ROLLS_BACK = true, STOP_COUNTS_RUN = true,
    CHECK_BOOT = true, CHECK_AGE = true, CHECK_IDLE = false).*
}
