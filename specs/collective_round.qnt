// One round of the collective stress: every stream samples under the load of all
// others, or the round is invalid, and it always ends.
//
// The model follows the threads of zig/src/collective.zig through the steps that the
// other threads can see. Nothing replays its executions against the Zig code: the unit
// tests of collective.zig cover that by hand. After a change of `drive`, `rendezvous`
// or `run`, change the model as well. README.md in this directory explains the
// properties, the assumptions and how to run the checks; checks.json lists every check
// with its expected outcome.

module collective_round {

  // ------------------------------------------------------------------ types

  type Pc =
    | NotStarted
    | Warming      // no write before all streams are warm
    | AtReady      // waits until all are
    | Priming      // the first write, not sampled
    | AtPrimed     // waits until all have done it
    | Snapshot     // notes the progress of the others at the start of a block
    | Sampling     // looks for a failure before the next sampled write
    | Writing      // the sampled write
    | Checking     // compares the progress at the end of a block
    | Tail         // all samples are taken: is another stream still sampling?
    | TailWriting  // it is, so this one goes on writing
    | Failing      // about to raise the flag
    | Exited

  type Stream = {
    pc: Pc,
    block: int,
    writes: int,          // in this block
    moved: Set[int],      // the streams that completed a write since this one's snapshot
    fresh: Set[int],      // the same since its own first write of this block began
    warm: bool,
    primed: bool,
    sampled: bool,        // took all its samples
    covered: bool,        // in every block so far, every other stream completed a write since the snapshot
    loaded: bool,         // and since the first write of the block
  }

  type State = {
    streams: int -> Stream,
    spawned: int,
    spawnFailed: bool,
    ready: int,
    primed: int,
    done: int,
    failed: bool,
  }

  // -------------------------------------------------------------- constants

  const STREAMS: int
  const BLOCKS: int
  const WRITES: int       // the sampled writes of a block

  // Mechanisms. Each is true in the contract; without any one of them a property is
  // violated.
  const READY_BARRIER: bool   // no write before every stream is warm
  const PRIMED_BARRIER: bool  // no sample before every stream has written once
  const OVERLAP_CHECK: bool   // a block in which another stream stood still fails the round
  const TAIL_LOAD: bool       // a stream that is done keeps writing for the others
  const WAITS_SEE_FAILURE: bool  // a stream that waits for the others sees that one failed
  const TAIL_SEES_FAILURE: bool  // and so does one that only keeps writing

  // ------------------------------------------------------------- the stream

  pure val IDS: Set[int] = 0.to(STREAMS - 1)

  pure def withStream(s: State, id: int, w: Stream): State = { ...s, streams: s.streams.set(id, w) }

  // The stream completed a write; every other one can see that.
  pure def wrote(s: State, id: int): State =
    { ...s, streams: s.streams.keys().mapBy(other => val o = s.streams.get(other) { ...o, moved: o.moved.union(Set(id)), fresh: o.fresh.union(Set(id)) }) }

  // May the stream pass a barrier with this count? It waits otherwise.
  pure def passes(s: State, barrier: bool, count: int): bool =
    not(barrier) or count == STREAMS or (WAITS_SEE_FAILURE and s.failed)

  pure def canStep(s: State, id: int): bool = match s.streams.get(id).pc {
    | NotStarted => false
    | AtReady => passes(s, READY_BARRIER, s.ready)
    | AtPrimed => passes(s, PRIMED_BARRIER, s.primed)
    | Exited => false
    | _ => true
  }

  // One step of the stream. writeOk says whether the write of this step succeeds.
  pure def advance(s: State, id: int, writeOk: bool): State = {
    val w = s.streams.get(id)
    def goto(pc) = s.withStream(id, { ...w, pc: pc })
    match w.pc {
      | Warming => { ...s.withStream(id, { ...w, warm: true, pc: AtReady }), ready: s.ready + 1 }
      | AtReady => goto(if (s.failed) Exited else Priming)
      | Priming =>
        if (not(writeOk)) goto(Failing)
        else { ...wrote(s.withStream(id, { ...w, primed: true, pc: AtPrimed }), id), primed: s.primed + 1 }
      | AtPrimed => goto(if (s.failed) Exited else Snapshot)
      | Snapshot => s.withStream(id, { ...w, moved: Set(), writes: 0, pc: Sampling })
      | Sampling =>
        if (s.failed) goto(Exited)
        else s.withStream(id, { ...w, fresh: if (w.writes == 0) Set() else w.fresh, pc: Writing })
      | Writing =>
        if (not(writeOk)) goto(Failing)
        else wrote(s.withStream(id, { ...w, writes: w.writes + 1, pc: if (w.writes + 1 < WRITES) Sampling else Checking }), id)
      | Checking => {
        val others = IDS.exclude(Set(id))
        val overlap = others.subseteq(w.moved)
        val last = w.block + 1 == BLOCKS
        val after = { ...w, covered: w.covered and overlap, loaded: w.loaded and others.subseteq(w.fresh) }
        if (OVERLAP_CHECK and not(overlap)) s.withStream(id, { ...after, pc: Failing })
        else if (not(last)) s.withStream(id, { ...after, block: w.block + 1, pc: Snapshot })
        else { ...s.withStream(id, { ...after, sampled: true, pc: if (TAIL_LOAD) Tail else Exited }), done: s.done + 1 }
      }
      | Tail => goto(if (s.done == STREAMS or (TAIL_SEES_FAILURE and s.failed)) Exited else TailWriting)
      | TailWriting => if (not(writeOk)) goto(Failing) else wrote(goto(Tail), id)
      | Failing => { ...goto(Exited), failed: true }
      | _ => s
    }
  }

  // ------------------------------------------------------------------ steps

  var s: State

  action init = s' = {
    streams: IDS.mapBy(id => { pc: NotStarted, block: 0, writes: 0, moved: Set(), fresh: Set(), warm: false, primed: false,
      sampled: false, covered: true, loaded: true }),
    spawned: 0, spawnFailed: false, ready: 0, primed: 0, done: 0, failed: false,
  }

  // The caller starts the threads one by one. If it cannot, it waits for the ones it
  // has started.
  action spawn(ok: bool): bool = all {
    s.spawned < STREAMS,
    not(s.spawnFailed),
    s' = if (ok) { ...s.withStream(s.spawned, { ...s.streams.get(s.spawned), pc: Warming }), spawned: s.spawned + 1 }
         else { ...s, spawnFailed: true, failed: true },
  }

  action streamStep(id: int): bool = all {
    s.canStep(id),
    nondet writeOk = oneOf(Set(true, false))
    s' = s.advance(id, writeOk),
  }

  // The round is over.
  val joined: bool = (s.spawned == STREAMS or s.spawnFailed) and 0.to(s.spawned - 1).forall(id => s.streams.get(id).pc == Exited)
  val valid: bool = joined and not(s.failed)

  action step = any {
    nondet ok = oneOf(Set(true, false))
    spawn(ok),
    nondet id = oneOf(IDS)
    streamStep(id),
    all { joined, s' = s },
  }

  // ----------------------------------------------------------------- safety

  pure def samples(w: Stream): bool = Set(Snapshot, Sampling, Writing, Checking).contains(w.pc)

  // The first write of any stream comes after the warm-up of all.
  val WritesAfterWarmUp: bool = s.streams.keys().forall(id => s.streams.get(id).primed or s.streams.get(id).pc == Priming
    implies s.streams.keys().forall(other => s.streams.get(other).warm))

  // No stream samples before every stream has written.
  val SamplesAfterPrimers: bool = s.streams.keys().forall(id => s.streams.get(id).samples()
    implies s.streams.keys().forall(other => s.streams.get(other).primed))

  // While a stream samples, no other one has left, unless the round has failed.
  val LoadWhileSampling: bool = (s.streams.keys().exists(id => s.streams.get(id).samples())
    and s.streams.keys().exists(id => s.streams.get(id).pc == Exited)) implies s.failed

  // In a valid round every stream took all samples, and every other stream completed a
  // write between the snapshot and the end of every block.
  val ValidRoundOverlaps: bool = valid implies
    s.streams.keys().forall(id => s.streams.get(id).sampled and s.streams.get(id).covered)

  // Stronger, and false: that write came after the first sampled write of the block had
  // begun. A stream can be held up between its snapshot and that write.
  val ValidRoundIsLoaded: bool = valid implies s.streams.keys().forall(id => s.streams.get(id).loaded)

  // --------------------------------------------------------------- liveness

  // No thread is stopped for ever, and every write ends, with or without success.
  temporal Scheduled: bool = and {
    step.weakFair(s),
    IDS.forall(id => streamStep(id).weakFair(s)),
  }
  temporal Ends: bool = eventually(joined)
  temporal RoundEnds: bool = Scheduled implies Ends

  // The same without the assumption that every write ends.
  action stepWithoutWrite(id: int): bool = all {
    not(Set(Priming, Writing, TailWriting).contains(s.streams.get(id).pc)),
    streamStep(id),
  }
  action anySpawn = { nondet ok = oneOf(Set(true, false)) spawn(ok) }
  temporal WritesCanHang: bool = and {
    anySpawn.weakFair(s),
    IDS.forall(id => stepWithoutWrite(id).weakFair(s)),
  }
  temporal RoundEndsWithoutWrites: bool = WritesCanHang implies Ends

  // -------------------------------------------------------------- witnesses
  //
  // Each says that a situation never occurs, and must be violated.

  val NeverValid: bool = not(valid)
  val NeverTooLittleOverlap: bool = not(joined and not(s.spawnFailed) and s.streams.keys().exists(id => not(s.streams.get(id).covered)))
}

// ----------------------------------------------------------------- instances

module contract {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

module three_streams {
  import collective_round(STREAMS = 3, BLOCKS = 2, WRITES = 1, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

// Each of the following is the contract without one mechanism.

module no_ready_barrier {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = false, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

module no_primed_barrier {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = false,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

module no_overlap_check {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = false, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

module no_tail_load {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = false, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = true).*
}

module waits_ignore_failure {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = false, TAIL_SEES_FAILURE = true).*
}

module tail_ignores_failure {
  import collective_round(STREAMS = 2, BLOCKS = 2, WRITES = 2, READY_BARRIER = true, PRIMED_BARRIER = true,
    OVERLAP_CHECK = true, TAIL_LOAD = true, WAITS_SEE_FAILURE = true, TAIL_SEES_FAILURE = false).*
}
