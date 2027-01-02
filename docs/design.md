# How hostping works

This document is the reference for what hostping measures, how it classifies
paths and links, and which diagnoses it reports. For running the daemon see
[operations.md](operations.md); for what to do about each diagnosis see
[runbook.md](runbook.md); for the exported series see [metrics.md](metrics.md).

## Contents

- [Architecture](#architecture)
- [Known limitations](#known-limitations)
- [Implementation by path](#implementation-by-path)
- [Thresholds](#thresholds)
- [Triggers](#triggers)
- [Live runs](#live-runs)
- [Collective stress](#collective-stress)
- [Baselines](#baselines)
- [CPU load on an idle host](#cpu-load-on-an-idle-host)
- [Bandwidth recheck](#bandwidth-recheck)
- [PCIe link checks](#pcie-link-checks)
- [Passive PCIe link monitoring](#passive-pcie-link-monitoring)
- [Busy classification](#busy-classification)
- [Latency](#latency)
- [Link localization](#link-localization)
- [Discovery](#discovery)
- [Diagnoses](#diagnoses)
- [Drift against the host's own history](#drift-against-the-hosts-own-history)
- [Mutual probe](#mutual-probe)
- [Bus utilization](#bus-utilization)
- [Simulation](#simulation)
- [References](#references)

## Architecture

![The daemon selects a loopback sweep, checks RNIC pairs and diagnoses suspect links. Busy runs publish immediately. Idle runs wait for a confirmation poll.](architecture-detail.svg)

One agent runs on each server. The [hardware monitor](#triggers) watches
RNIC throughput, PFC pauses, drops and GPU activity. It also collects PCIe
and bus utilization where available. An idle host gets a full set of
loopback probes. Rising pauses or drops trigger a smaller set under load.
Operators can also schedule periodic runs on busy hosts.

With `--pcie-interval`, the monitor checks negotiated link speed and width
and reads PCIe Advanced Error Reporting (AER) counters at both ends of each
link. It can [report link problems](#passive-pcie-link-monitoring) between
runs without sending a probe, even when the host stays busy.

The engine issues RDMA WRITEs from host memory back to memory on the same
NUMA node, or from a GPU back to that GPU over GPUDirect RDMA. A separate
[mutual probe](#mutual-probe) checks reachability between RNICs on the same
rail, or across rails with `--mutual-scope=host`.

The engine rechecks suspect measurements. For bandwidth, the analyzer
compares unloaded RNICs with [baselines](#baselines) scaled from Fig. 4
or measured on a healthy host. For loaded RNICs it compares
[sibling paths](#sibling-median). Algorithm 1 uses the path verdicts to
[localize suspect links](#link-localization).

The daemon publishes busy-mode reports immediately. It holds idle-mode
reports until a [clean poll](#triggers) confirms the host is still idle.
If the host is busy or its idle state is unknown, the daemon discards the
report and rolls back the run's streak updates. The monitor continues to
export [poll metrics](metrics.md#metrics) independently of these reports.

| Piece | Language | Role |
| --- | --- | --- |
| Agent, hardware monitor, Algorithm 1 analyzer, OTel | Go | NSDI §3–§4 orchestration and diagnosis |
| Loopback / mutual probe, sysfs counters | Zig (C ABI) | `ibv_reg_mr` + `ibv_post_send`, Eq. 1 |
| `--sim` world | Go | Fig.2 topology and injected faults without RDMA NICs |

## Known limitations

- [Collective stress](#collective-stress) has been tested on one RoCEv2
  host. The offered load depends on the CPU, message sizes and RNICs.
  A clean run cannot establish full bisection bandwidth or rule out a
  bottleneck in an actual AllReduce or AllToAll.

- The UD mutual-probe transport (`--mutual-transport=ud`) and the scheduled
  mutual probe (`--mutual-interval`) have not been exercised on RDMA hardware.
  The default is the RC transport.
- RNIC slow start and Tx window misconfiguration are diagnosed under `--sim`
  only. On a live host they cannot be told apart from an RNIC PCIe failure.
- Memory and inter-socket bus utilization are read only on Intel processors
  with uncore PMUs, and only when the operator supplies the bus capacity.
- InfiniBand RNICs take part in the mutual probe only with
  `--mutual-infiniband`.
- Passive PCIe monitoring (`--pcie-interval`) and the probes it can trigger
  (`--pcie-probe-interval`) are off by default and have not been tested on
  hardware. [AMD uncore and IOMMU counters](#what-is-not-read) are not read.
- Drift tracking (`--drift-tracking`) is opt-in. Its thresholds and temperature
  readings have not been tested on RDMA hardware.

## Implementation by path

| Path | What it actually does |
| --- | --- |
| `--sim` | Fig.2 topology + paper Eq.1, in Go (`internal/sim`). This is the reproducible diagnosis path. It never probes through the Zig library, which has no simulated mode, so a live probe cannot return a simulated reading. |
| Live memory loopback | A self-connected RC QP. `ibv_reg_mr` registers two NUMA-bound host DRAM buffers on the endpoint's node, and `IBV_WR_RDMA_WRITE` writes from one to the other. The QP pair is addressed by the port's link layer. A RoCE port uses an active RoCEv2 GID (never GID0 `fe80` RoCEv1). An InfiniBand port uses its own LID with no GRH (`is_global=0`, SL 0, the port's active MTU). If the LID-only connect is refused, or its WRITEs complete with a remote error (retry counter exceeded, remote access/operation error, bad response), the probe retries with the same LID and a GRH over GID index 0. The mode that worked is remembered per device and port and tried first next time. A completion error is reported with its status, for example `probe failed: Wc: transport retry counter exceeded (12)` (RoCE too). An InfiniBand RNIC's WRITEs may fail that way (retry counter exceeded, a remote error, a bad response or response timeout) in every mode tried before any of its probes has answered in the run. The rest of its endpoints are then not probed in that run, since each would wait out the same hardware retry budget twice. They are reported skipped as `not probed: an earlier loopback on this RNIC failed: probe failed: Wc: …`, and the next run probes the port again. Local completion errors, setup failures and RoCE ports are still probed endpoint by endpoint. An InfiniBand port that is not ACTIVE or has LID 0 is skipped with that reason (`infiniband port not active`, `infiniband port has no lid`). The addressing a probe used is logged once per RNIC, and again when it changes: `hostping: loopback addressing rnic=… device=… link_layer=… mode=rocev2_gid\|ib_lid\|ib_lid_grh port=… lid=…`. |
| Live GPU loopback | GPUDirect RDMA WRITE from the GPU back into the same GPU (NSDI §4.1.1). Both regions are in the endpoint, so the path is GPU → RNIC → GPU and host DRAM is not on it. Source and destination are the two halves of one CUDA/HIP device allocation, registered as one MR (`ibv_reg_dmabuf_mr`, else `nvidia-peermem` / `nv_peer_mem` + `ibv_reg_mr`). The buffer is allocated through the CUDA runtime (`libcudart.so.*`) when the Toolkit is installed, else through the CUDA driver API (`libcuda.so.1`, `cuMemAlloc` on the device's primary context), so a driver-only node needs no CUDA Toolkit. If the GPU, the CUDA libraries or registration is missing, the probe fails closed (`HOSTPING_ERR_NO_GDR`) with a specific reason. There is no host-DRAM stand-in. Darwin / `--sim`-only builds keep the `NoGDR` stub. |
| Live mutual probe | Runs on an active-port RoCEv2 GID (IPv4-mapped preferred; never GID0 `fe80` RoCEv1). With `--mutual-infiniband` it also runs on an InfiniBand port, addressed by the peer's LID (RC: `dlid` in RTR; UD: an address handle with `dlid`, no GRH). `--mutual-transport=rc` (default) is a bidirectional RC SEND ping-pong, whose retransmission hides isolated loss. `--mutual-transport=ud` is a UD SEND-with-immediate request answered by a UD reply, so a lost request or reply is exactly one timed-out probe (ToN'24 §IV-A-2); see [Mutual probe transports and schedule](#mutual-probe-transports-and-schedule). `reliable=1` on both means probe loss is reported as timeouts, not Ethernet drops. Drops come from discard/OOB/ethtool counters. By default (`--mutual-scope=rail`) the probe pairs only RNICs on the same IPv4 subnet, typed GID rail or InfiniBand subnet prefix (`ib:<top 64 bits of GID 0>`). `--mutual-scope=host` pairs every RNIC of the host across rails too. InfiniBand RNICs are left out of the mutual probe in every scope unless `--mutual-infiniband` is set (logged once: `hostping: mutual probe leaves out N InfiniBand RNIC(s) […]`). Their only rail key is the subnet prefix, and separate fabrics left at the default `fe80::/64` share it, so their RNICs would pair and time out as false `rnic_connectivity_failure`. Opt in only when every InfiniBand port of the host is on one fabric. A RoCE RNIC never pairs with an InfiniBand one. An RNIC with no RoCEv2 GID (InfiniBand: not ACTIVE or LID 0) gets fabric `unknown` and no pairs in either scope. |
| Discovery | Walks PCI ancestry to real root ports and switches. There is no silent Fig.2 fallback. |
| PFC / drops | Vendor `*pause*duration*` sysfs or `ethtool -S` (`tx_prioN_pause_duration`, µs), not `port_rcv_errors`. `ethtool` is bounded, and backed off per netdev when it answers nothing. An InfiniBand port has no PFC. A RoCE RNIC with no pause source at all is logged once at start as not applicable. A source that was read and then fails is unknown, never 0 (see [operations](operations.md#what-unknown-means-per-data-source)). |
| GPU busy | `nvidia-smi` (bounded, refreshed at most every `--gpu-util-interval`, 10s) or DRM `gpu_busy_percent` (8-digit domains normalized). An unknown GPU is not idle. The same query reads each GPU's compute mode, and GPUs not in `Default` mode are skipped; see [Live runs](#live-runs). |
| Bus utilization | RNIC PCIe and GPU PCIe hops. Memory and inter-socket links are read only with `--uncore-util` plus an operator-supplied `--mem-channel-capacity` / `--upi-capacity` (Intel uncore IMC and UPI PMUs); see [Bus utilization](#bus-utilization). Inter-socket utilization also needs a processor whose UPI flit size hostping has measured, or `--upi-bytes-per-flit`. |
| ACS / ATS | PCI extended capabilities in config space. A missing capability is unknown, not “ATS on”. |
| Passive PCIe links | Opt-in: `--pcie-interval` reads the negotiated link and the AER link-error counters of the PCIe links the probes cross, from sysfs, without a probe; see [Passive PCIe link monitoring](#passive-pcie-link-monitoring). A counter that could not be read, was reset, or has no earlier sample is unknown, never 0. |

## Thresholds

Thresholds match the paper (§5): `Thplow = 5%` unidirectional line rate,
`PFChigh = 3%`, `Abnormalth = 20%`, `Utilhigh = 90%`, small message 1 B, idle
poll 5 min, counter poll 1 s. The large message is 256 KiB, ToN'24's size
(§IV-A-1), where NSDI'23 uses 128 KiB. The mutual probe sends a 1 B payload, as
ToN'24 does.

Each is a flag on both binaries, alongside the other tuning flags. Fractions are given as decimals, sizes in bytes and durations in Go syntax (`500ms`, `5m`):

| Flag | Default | Meaning |
| --- | --- | --- |
| `--thp-low` | 0.05 | `Thplow`, a fraction of unidirectional line rate. |
| `--pfc-high` | 0.03 | `PFChigh`. |
| `--abnormal-th` | 0.20 | `Abnormalth`. |
| `--latency-floor` | 500ns | Least excess over the sibling median a path's latency must also show to be `abnormal` against its siblings; see [Latency verdict and reference](#latency-verdict-and-reference). At most 10µs. |
| `--util-high` | 0.90 | `Utilhigh`. |
| `--cpu-busy-high` | 0.5 | CPU busy fraction at which a package counts as loaded; see [CPU load](#cpu-load-on-an-idle-host). |
| `--small-msg` | 1 | Small message, in bytes, 1 to 16 MiB; a 0-byte WRITE measures nothing. |
| `--large-msg` | 262144 | Large message, in bytes (256 KiB). At most 16 MiB, because every loopback probe registers two buffers of that size. |
| `--mutual-msg` | 1 | Mutual probe payload in bytes and the size of the probe's registered buffers, 1–4096 B. With `ud` it is also at most the port MTU, as a UD probe is one packet. |
| `--idle-interval` | 5m | Idle poll. |
| `--metric-interval` | 1s | Counter poll. |
| `--iters` | 512 | Small/large WRITE pairs per loopback probe, 1 to 512 (the most the probe times; a larger value is a flag error). Fewer leave paths between root ports or sockets reading at a different level from run to run, while a probe's setup still dominates its time. |
| `--mutual-iters` | 64 | Round trips per mutual burst. |
| `--mem-warmup` | off | Opt-in, at most 1s. The CPU writes to a memory path's buffers right before it is measured; see [Live runs](#live-runs). |
| `--timeout` | 5s | Per loopback probe. |
| `--flap-window` | 3 | Consecutive gray tests before flapping. |
| `--timeout-th` | 0.1 | ToN'24 `Timeout_th`: the mutual probe timeout ratio above which an RNIC is flagged. |
| `--mutual-scope` | `rail` | `rail` or `host`: which RNIC pairs the mutual probe measures; see [rail-optimized hosts](#rail-optimized-hosts-and---mutual-scope). |
| `--mutual-transport` | `rc` | `rc` or `ud`. |
| `--mutual-timeout` | 500ms | How long one mutual probe waits for its reply (ToN'24 §IV-A-2). |
| `--mutual-interval` | off | Opt-in mutual probe schedule. Needs `ud`. ToN'24 uses 100ms. See [Mutual probe transports and schedule](#mutual-probe-transports-and-schedule). |
| `--mutual-window` | 20s | Window of the `--mutual-interval` schedule; see [Mutual probe transports and schedule](#mutual-probe-transports-and-schedule). |
| `--drift-th` | 0.05 | With `--drift-tracking`: how much worse than its own reference a path's bandwidth or latency must read to be `drifted`; see [Drift verdict](#drift-verdict). Between 0.01 and 0.5. |

## Triggers

PFC/drop triggers are rate-limited to one busy run per `--busy-cooldown` (default 30 s, `0` disables), and the first counter sample after any engine run is re-baselined instead of being read as host load. Without both, the engine's own loopback and mutual traffic lands in the next delta and re-triggers itself every poll.

The idle verdict (every RNIC below `Thplow`, no PFC pauses or drops on every counter that has a source, every GPU idle) is taken on the poll that starts an idle run, and a full-mesh run takes tens of seconds. A workload that restarts inside that window, such as a collective that pauses between iterations, loads the paths probed after it. Those paths are then judged against idle baselines, and paths measured at a fraction of their idle bandwidth come out `abnormal` on a healthy host.

The daemon therefore holds the report of an idle-mode run (the idle trigger's, or a mutual-probe alarm's on an idle host) until the first clean poll after it, which is the poll after the re-baselined one. If that poll still finds the host idle, the report is exported and printed. The report is discarded, with one log line naming what was busy, if on that poll:

- an RNIC is at or above `Thplow`,
- PFC or drops moved,
- a GPU is busy,
- a CPU package that was not loaded when the run started is loaded (see [CPU load](#cpu-load-on-an-idle-host)), or
- idle state cannot be read, including the CPU load, or a PFC pause or drop counter that was read before and now is not.

A discarded run leaves no trace. Its gray streaks are rolled back, so a series of polluted runs never adds up to a flapping diagnosis. The next idle attempt follows the usual `--idle-interval`. Retrying sooner would put a full mesh into every pause of a workload that pauses between iterations, only to discard it again.

A live one-shot `diagnose` in idle mode polls the same clean interval after its run. If the host became busy, it still prints the report, but warns that its idle verdicts are unreliable and exits non-zero.

The hold catches a workload that comes back and keeps running past the run. Load that returns and ends entirely within one run is not caught. Busy-mode runs are never held, since they already expect load.

Neither the idle verdict nor the hold knows whether a scheduler has allocated the host to a job. A job that pauses its GPUs and RNICs for minutes (data loading, a checkpoint) looks idle, and an idle run inside that pause finishes before the job resumes. `--idle-gate-command` (default unset) asks the site instead: the daemon runs it right before each idle-trigger run and skips the run unless it exits 0. Exit 1 denies the run. Exit 2 or higher, a timeout or an exec failure means the gate could not decide; it skips too (the gate fails closed) but is counted as a failure, so a scheduler outage alerts instead of reading as a host that is always allocated. The next attempt follows `--idle-interval`. PFC/drop, periodic and mutual-alarm runs are not gated. See [Keeping idle runs out of scheduler jobs](operations.md#keeping-idle-runs-out-of-scheduler-jobs).

Those two triggers leave one case unmeasured: a loaded host that raises neither PFC pauses nor drops. A bottleneck that costs throughput without filling the RNIC receive buffer never trips `PFChigh`, and neither does any bottleneck on a fabric that runs without PFC. The host is never idle either, so the paper's monitor runs nothing until it goes quiet.

`--busy-interval D` (default `0`, off; an extension beyond §4.2) closes that gap. When neither trigger fires on a host that is not idle, the monitor starts a busy-mode run with trigger `periodic` at most once per `D`, and never inside `--busy-cooldown`. The interval starts at the first counter sample and restarts on any engine run (idle, PFC/drop or periodic), measured from the end of the run, so a PFC/drop run also satisfies it.

The run is an ordinary busy run. RNICs at or above `Thplow` are the loaded set, as for the PFC trigger and a manual `diagnose`. It probes only the §4.3 reduced set (every memory node plus the affinitive GPUs), and the paths of loaded RNICs that have a sibling are probed `--busy-samples` times each. The overhead per interval is therefore that reduced set × `--busy-samples` on loaded RNICs. Pick `D` so that this stays a small fraction of service time (minutes, not seconds). A host whose RNIC line rate is unread gets no periodic run, since its loaded set cannot be classified.

`--pcie-probe-interval D` (default `0`, off; needs `--pcie-interval`) is one more, narrower trigger. A PCIe link with a passive finding on a host that is not idle starts a busy-mode run with trigger `pcie_link` of only the RNICs whose probes cross that link, at most once per `D` and link and never inside `--busy-cooldown`. See [Probing the affected RNICs](#probing-the-affected-rnics). A passive finding is reported without any run; this trigger only adds what the probes can say about the same link.

An RNIC byte or PFC pause-duration counter that decreases follows the rule of the drop counters ([below](#drops-that-do-not-count-against-the-rnic)): it wrapped only from the upper half of its 32- or 64-bit range, and was reset otherwise (a driver reload, counters cleared by hand). A reset is read neither as a delta of nearly 2^32 or 2^64, which made the RNIC busy or started a PFC run, nor as 0. On that poll the RNIC's throughput (and with it its PCIe hop utilization) or pause ratio is unknown, and the new reading is the next baseline. Unknown throughput leaves the RNIC neither idle nor busy: the host is not idle on that poll, and no periodic run starts, since the loaded set cannot be classified. A reset pause counter is unread, like one that could not be read. The reset is logged, and the next poll measures again.

Every run costs the workload some bandwidth or GPU memory; see [Cost to running workloads](operations.md#cost-to-running-workloads).

### Drops that do not count against the RNIC

A drop delta starts a busy run and is reported as `rnic_packet_drops` at `high`.
That fits a compute RNIC on a congested rail. Two kinds of drops are not RNIC
faults, and hostping can be told about both:

- `--drop-ignore-rnic` names RNICs whose drops are their clients' load, such as
  a storage NIC next to the rail NICs, by RNIC ID, IB device name or PCI
  address in any spelling (`3c:00.0` is `0000:3c:00.0`), repeatable or
  comma-separated. In `--sim` it also covers the RNIC's mutual-probe loss. A name that matches no RNIC fails
  start-up, and each ignored RNIC is logged once at start.
- `--lossless-priorities` lists the 802.1p priorities PFC protects (for
  example `3`). A per-priority drop counter (`rx_prioN_*`) on any other
  priority is lossy-class. A lossy class discards when its buffer fills, by
  design: kernel TCP traffic on priority 0 does so under load while RDMA on the
  lossless priority is unaffected. These drops are reported as the advisory
  `rnic_lossy_class_discards` at `low`. Without the flag every priority counts,
  as before.

Neither starts a busy run or adds to a mutual pair's `counter_drops`. Both are
still load: the RNIC is busy, the host is not idle, and the delta stays in
`hostping_rnic_drop_delta`. The RNICs are probed and paired as before.

The monitor differences each drop counter on its own and names those that
moved in the evidence. The ConnectX port aggregate `rx_discards_phy` is the sum
of `rx_prioN_discards`. Where the device has those counters, the aggregate is
kept only for what they do not account for, so a lossy priority's discards do
not count against the RNIC through the aggregate, and a lossless one's are not
counted twice. The driver reads the two apart, so one sample can catch a
discard in one and not yet in the other. A residual therefore counts only once
it has held for two polls: a skew that reverses on the next poll is never a
fault, and a real unexplained discard is reported one poll late.

A drop counter that decreases is a wrap only from the upper half of its 32- or
64-bit range. Any other decrease is a reset (a driver reload, say) and becomes
the new baseline. A poll whose drop counters are not the same set as the last
one's, because a counter appeared or vanished, cannot be differenced. Its drops
are unread, as on a source change, so the host is not idle on that poll.

hostping does not infer either setting. The topology cannot tell a storage NIC
from a compute RNIC on a host without GPUs, and the PFC configuration is not
read.

## Live runs

A live (non-`--sim`) `diagnose` / `--once` warms RNIC counters and GPU util, then runs idle or busy mode from that sample. It refuses to run if GPU util, RNIC line rate, an RNIC's throughput (its byte counters were just reset), the CPU load, or a PFC pause or drop counter that has a source is unread (unknown ≠ idle).

### GPU endpoints

GPU-path ACS/ATS/GDR rules use the live GPU rows when GPUDirect RDMA registration succeeds. If the GPU or peermem/dma-buf is missing, the probe returns `HOSTPING_ERR_NO_GDR` and the engine skips those endpoints. Memory-only affinitive rows still diagnose RNIC PCIe.

A skip is never silent. The engine:

- logs one aggregated line naming the endpoints and the probe's own reason (`hostping: endpoints skipped kind=gpu count=8 probes=32 reason="…: NoGDR: no cuda" endpoints=gpu0,…`),
- lists the same groups in the report's `skipped_endpoints`, and
- exports `hostping.endpoint.skipped`.

The daemon logs that line only when the set of reasons changes (including back to none). A host that is permanently short of a CUDA runtime states it once per change instead of once per run.

A GPU whose compute mode is not `Default` (`Exclusive_Process`, `Prohibited`) is not probed at all, because hostping's context would contend with, or lock out, the job that owns it. It is reported through the same three channels with reason `compute_mode: <mode>`. The mode comes from the same bounded `nvidia-smi` query as GPU utilization (`compute_mode` column), read on the poll that starts the run. A mode that cannot be read (no `nvidia-smi`, a DRM/AMD GPU, `[N/A]`) does not block probing.

The CUDA/HIP runtime keeps a GPU's primary context after its buffer is freed. Every run therefore ends by resetting the runtime contexts its probes created (the driver-API path releases its context on the last free), and an idle daemon holds no GPU context between runs.

`--baseline same_switch` / `cross_root` / `cross_socket` overlay those GPU distances the same way `local_mem` / `remote_mem` overlay memory.

### Memory warm-up

Host DRAM is NUMA-bound with `mbind` before first touch. With `--mem-warmup D`, each memory-endpoint probe then writes both of its buffers from the CPU for `D`, right before the timed iterations and on the same thread. The writes use non-temporal stores, so they reach DRAM instead of staying in the caches.

The option is for hosts whose memory paths read at different levels from one idle run to the next because the memory subsystem idles at a lower operating point (see [Operations](operations.md#hosts-with-dynamic-uncore-or-memory-power-management)). GPU endpoints and `--sim` ignore it, and the time it ran is reported as `verb_ns.mem_warmup`.

## Collective stress

This optional [maintenance run](operations.md#collective-stress-on-a-drained-host)
extends the idle full mesh. The ordinary sweep, rechecks and mutual probe
finish first. The sweep provides each path's solo denominator. Only paths
that answered enter the second phase. A GPU blocked by its current compute
mode stays out, even if it answered earlier.

Each round covers one communication distance with one stream per participating
RNIC and at most one per GPU. Remote memory on the same package under SNC
runs separately from inter-socket memory. In topology order each RNIC picks
a remaining endpoint, preferring the least used destination root port or
memory node in this round. Several streams may target the same memory node.
If a path would be left alone, the planner first swaps paths between
rounds to use the minimum number of rounds needed by the busiest RNIC or
GPU. It then moves compatible streams from wider rounds of this class,
leaving at least two streams in each donor round.
The report lists unpaired paths. Fig. 2 covers all 40 paths in ten rounds of
four streams, including two rounds of GPUs on the RNICs' own switches.

The live probe prepares independent QP pairs, completion queues and memory
regions serially. Each poller completes any memory warm-up before the start
barrier. Every poller then completes a preliminary small/large WRITE pair
before anyone starts recording. Pollers measure `--iters` pairs as in the
solo sweep. Faster streams keep sending unrecorded pairs through the last
sample. All probe implementations accept 2–64 streams per round.

Each live poller checks peer completion counters outside the timed WRITEs.
The default 512 samples form eight blocks of 64 pairs. Shorter runs use
`min(8, max(1, floor(iters / 16)))` nearly equal blocks. Every other poller
must complete at least one WRITE during each block. This detects a stalled
poller even when all threads recorded similar start times. It establishes
progress at block granularity. It cannot prove overlap of every individual
WRITE or sustained line rate. A stalled peer, a failed WRITE or a last
start at or after another window's midpoint invalidates the entire run.
The port, addressing mode and LID must match the solo probe. Cancellation
takes effect between rounds.

The [report](metrics.md#collective-report) divides each concurrent reading
by its solo reading. For a verdict, paths must have met their solo bandwidth
baseline and have no abnormal solo latency. A path with a bandwidth or
latency recheck keeps the original reading in its ratio and is excluded
from verdicts and from other paths' reference sets. The reference
is the median ratio of the other eligible paths in that round with the same
learned class, RNIC line rate, RNIC PCIe capacity and number of streams to
their endpoint. Without a peer, only the measurements are reported.

A bandwidth ratio must fall more than `--abnormal-th` below both 1 and the
peer median. A latency ratio must rise more than that fraction above both
and exceed the larger reference by at least `--latency-floor` in nanoseconds
at the path's solo latency. Either change yields `collective_contention`.
The stress flag requires a threshold strictly between 0 and 1 and
`--small-msg` smaller than `--large-msg`.

For simulation, `--fault contention:LINK` halves bandwidth and adds 1 µs to
paths crossing that link only in the concurrent phase. Use `pcie.rnic0` for
one slow rail or `upi.0` for a loss common to every inter-socket path on
Fig. 2.

## Baselines

Idle classification compares each path to a distance-class baseline (Fig.4, scaled to `min(RNIC line rate, the PCIe hop feeding that RNIC)`). A path `--abnormal-th` below its baseline is `abnormal`. An affinitive path that also reaches `min(line rate, narrowest hop capacity)` is `normal`.

Both bus terms matter once the line rate outruns the bus. On a 400G RNIC behind an x16 slot that carries ~252 Gb/s, the Fig.4 ratio would otherwise ask host-DRAM loopback for 394 Gb/s and mark a healthy host's memory paths abnormal. GPUDirect RDMA never reaches 400 Gb/s there, so every GPU path would stay `uncertain`.

A path that stays `uncertain` says why in the report's `uncertain_reason` and in `hostping.path.uncertain_reason_code`:

- `non_affinitive`: hostping declined to call the path healthy, because a reduced ❸/❹ baseline is not evidence of health. Each GPU is affinitive to a single RNIC, so this is the steady state for most of the RNIC→GPU mesh, not a symptom.
- `below_ceiling`: an affinitive GPU that cleared its baseline but not `min(line rate, narrowest hop capacity)`. A baseline alone never promotes a path to `normal`. Unlike `non_affinitive`, a healthy host does not settle here, so a path that keeps reporting it is short of what its hardware carries.
- `no_ceiling`: an affinitive GPU on an RNIC whose line rate discovery could not read, so there is no ceiling to hold it to. This is a discovery gap, not a verdict on the path.
- `rnic_busy`: the RNIC was loaded, so the idle baseline does not apply.
- `host_shift`: the path read below its baseline, but so did paths of the same class on other RNICs re-read next to it. The host was in a slower state; see [Bandwidth recheck](#bandwidth-recheck).
- `cpu_busy`: the path read abnormal but transits a CPU package whose CPUs were loaded; see [CPU load](#cpu-load-on-an-idle-host).
- `no_path`: no such route in the topology graph.

Override any subset when you have measured your own floor:

```bash
./bin/hostpingctl diagnose --baseline local_mem=270Gbps,1400ns --baseline remote_mem=270Gbps
./bin/hostpingctl diagnose --baseline-file baselines.json
```

### Overrides

`--baseline` is repeatable (`KEY=BW[,LAT]`; keys `same_switch`, `multi_switch`, `cross_root`, `cross_socket`, `local_mem`, `remote_mem`; units `bps`/`Gbps`, `ns`/`us`). Unset distances keep the Fig.4 defaults. `--baseline-file` is a JSON object with the same keys (`bandwidth_bps` / `latency_ns`, or `bandwidth` / `latency` with units; unknown fields are rejected). Flags override the file.

Path `status`, and so Algorithm 1, is bandwidth-only. Latency gets its own advisory verdict, described under [Latency](#latency). A `LAT` you set is the reference for that distance's latency verdict, and `same_switch` latency also gates the ACS/ATS rules.

The JSON `baselines` array and a `hostping baseline …` log line show the effective table and whether each field is `default` or `user`. `derived_from_bps` is the rate the defaults scaled from. The log line spells out `derived_from=… (pcie hop)` when that rate is below the line rate, and `(fig.4 bus; pcie hop …)` when the hop was held to the Fig.4 bus (see [PCIe link checks](#pcie-link-checks)).

A topology file may state `pcie_capacity_bps` per RNIC. Otherwise it is read from that RNIC's `pcie_rnic` link, and an unknown capacity leaves the baseline scaled to line rate alone.

Overrides are absolute and apply to every RNIC: a 270 Gbps memory floor also judges a 200G NIC. The exception is a file that holds per-Fig.4-table sections, below.

### Learned sub-classes

A distance can hold two populations on healthy hardware. On some platforms the P2P route between certain root-port pairs costs nothing, while between others it halves the bandwidth, and nothing in sysfs tells them apart. One baseline then sits at one level, and a fast path that falls to the slow level stays `normal`. A distance entry in `--baseline-file` may therefore carry learned sub-classes, keyed by the unordered pair of root ports a path crosses (the `root_port` link IDs of the topology, `rp.<BDF>`):

```json
{
  "cross_root": {
    "bandwidth_bps": 125000000000,
    "latency_ns": 2200,
    "sub_classes": [
      {"name": "fast", "bandwidth_bps": 197000000000, "latency_ns": 1000,
       "root_port_pairs": [["rp.0000:aa:01.0", "rp.0000:bb:01.0"]]}
    ]
  }
}
```

A path that crosses exactly two root ports, listed as a pair in a sub-class of its distance, is judged against the sub-class for both its bandwidth status and its latency verdict. An unset sub-class value falls back to the distance's. Every other path keeps the distance's value.

The sub-class appears in:

- the path's `baseline_class` in the report (`cross_root/fast`; absent for the distance itself),
- each distance's `sub_classes` in the `baselines` table, and
- `cross_root/fast=…` in the `hostping baseline …` log line.

Busy mode compares a path only with siblings of its own distance and sub-class, and the latency sibling median is drawn the same way.

Rules for the file:

- Pairs are order-insensitive.
- A sub-class needs a name (lower-case letters, digits, `_`, `-`), at least one pair, and a bandwidth or latency.
- A pair listed twice in one distance, or with identical members, is rejected, as are unknown fields.
- `sub_classes` is optional.
- `--baseline` flags replace only the distance's own value and leave its sub-classes in force.
- The Fig.4 defaults have none.

Root-port IDs are BDF-based, so a sub-class carries over only between hosts with the same board layout. Pairs a host does not have are ignored, with one start-up log line listing them. `hostpingctl calibrate` learns sub-classes (below). There is no flag syntax for them.

### Per-table sections

A host can also carry RNICs that derive different Fig.4 tables, for example a lower-line-rate RNIC in a narrow slot next to faster RNICs on wide links. One value per distance then puts every path of the slower RNIC below its baseline. The file may therefore hold an optional `tables` object of per-table sections. Each section holds the same distance entries, sub-classes included. It is keyed by its table: `line_rate=<N>Gbps`, plus `,pcie_hop=<N>Gbps` when the hop capacity is known, in Gb/s rounded to two decimals without trailing zeros. This is the pair the `hostping baseline line_rate=…` log line keys its tables by.

```json
{
  "local_mem": {"bandwidth_bps": 198000000000},
  "tables": {
    "line_rate=100Gbps,pcie_hop=64Gbps": {"local_mem": {"bandwidth_bps": 61000000000}}
  }
}
```

An RNIC whose table has a section takes that section as a whole. A distance the section leaves out keeps the RNIC's own Fig.4 default, not the top-level value. Every other RNIC takes the top level. `--baseline` flags override the top level and every section. A key in any other spelling, an empty section, or an unknown field inside one is rejected. The latency sibling median is drawn only from RNICs that take the same section.

At start-up one `baselines: per Fig.4 table:` log line names each of the host's tables, its RNICs, and whether it takes the top level or a section. The run's `hostping baseline …` line, and `section` in the JSON `baselines` table, mark a table that uses a section.

### Calibration

To derive that file instead of writing it by hand, run `hostpingctl calibrate` on an idle host believed healthy. It performs `--runs` (default 5) idle-mode runs of the one-shot path, `--interval` (default 30 s) apart. It refuses to start when the host is busy or its idle state is unknown. A run the host became busy during is discarded and retried, up to `--max-discards`.

Per distance, the bandwidth is the median over runs of each run's median path, so neither one slow path nor one disturbed run moves it. Every measured path of the distance counts, whatever status the Fig.4 default gave it, since the default is what is being replaced. That is safe for GPUs because a distance never mixes affinitive and non-affinitive paths. Latency (small-message p50, same statistic) is written only with `--latency`, since a set latency is judged without the sibling comparison's `--latency-floor`.

The JSON goes to `--out` or stdout, in the `--baseline-file` format. The spread (min, p25, median, p75, max over paths × runs) and warnings go to stderr, since the loader rejects unknown fields. A warning flags a path more than `--abnormal-th` below its calibrated distance, and a note names the Fig.4 tables when the host's RNICs derive several.

Calibrate also detects a distance that reads at two levels: its sorted per-path medians split by a gap larger than `--abnormal-th`, with at least two paths on each side.

- When the split follows root-port pairs (every pair's paths sit in one cluster, and every fast path crosses a pair), calibrate writes the fast cluster as the sub-class `fast` listing the fast pairs, with the same statistic over the fast paths. The distance's own value is then drawn from the slow paths only. The table shows the `cross_root/fast` row and its pairs, and a note says the sub-class was written.
- When the split does not follow root-port pairs (a pair with paths at both levels, or a fast path that crosses no pair), no sub-class is written. The distance keeps one value over all its paths. A warning names the fast paths, why no sub-class was possible, and that with a slow majority a fast path that degrades to the slow level stays `normal`.

A distance with no measured path is left out and keeps its default.

Paths are grouped by their RNIC's Fig.4 table, and every distance and sub-class is computed per group. The group with the most measured RNICs (on a tie, the first key in sort order) is written at the top level, as on a single-table host, whose file is unchanged. Every other group is written as a `tables` section (above).

`hostpingctl calibrate merge FILE...` combines several hosts of one hardware class into one file using the lower quartile of bandwidth (upper quartile of latency). A fleet floor at the median would put half of the healthy hosts below it, and the lower quartile still keeps one degraded host from dragging the floor down the way the minimum would. A sub-class is merged by name. A pair belongs to it when at least half of the files that hold the distance list it, and its values take the same quartiles over the files that carry it. A warning names every pair the files disagree on. Sections are merged by key over the files that have them, with the same rules, and a warning names the files without a section the others have.

At start-up the agent logs which distances take their bandwidth and latency from `--baseline-file` / `--baseline`, which keep the Fig.4 default, and which sub-classes the file sets. See [Calibrating baselines](operations.md#calibrating-baselines) for the fleet workflow.

```bash
./bin/hostpingctl calibrate --sim --runs 3 --interval 0 --out host-a.json
./bin/hostpingctl calibrate merge --out class.json host-a.json host-b.json
```

## CPU load on an idle host

The idle/busy decision reads the RNICs and GPUs only, so a host whose CPUs are loaded still runs idle mode. CPU load on one package contends for that package's on-die fabric, which every loopback path through the package crosses, and no RNIC counter or bus utilization shows it. With every core of one socket streaming memory reads, the memory paths of that socket's RNICs dropped to a quarter of their baselines, to local and remote memory alike, and GPU paths crossing into the socket dropped to about 70%. No memory channel or inter-socket link came near `--util-high`. The load is constant, so the paired bandwidth re-read below confirms every such drop, and Algorithm 1 read it as a failed root port.

The monitor therefore reads each NUMA node's CPU busy fraction from `/proc/stat` (no privilege needed) over the same poll interval as the RNIC counters. Every report carries it as `cpu_load` (`numa`, `socket`, `busy`, `high`).

A package with a NUMA node at or above `--cpu-busy-high` (default 0.5; 0 disables) is loaded. A path through it that reads `abnormal` is `uncertain` with `cpu_busy` instead, and a latency verdict `abnormal` on it is `unknown` with `cpu_busy`, so neither feeds Algorithm 1 or any cause. A path transits the package of its RNIC and, when it crosses the inter-socket bus, that of its endpoint. Paths through unloaded packages are judged normally, and a path that reaches its baseline under load stays `normal`.

CPU load does not make the host busy. A CPU load that cannot be read is neither idle nor busy: the daemon starts no idle run and a live one-shot refuses, as for an unread GPU. The daemon's idle-mode hold ([Triggers](#triggers)) also discards an idle run when a package that was not loaded at its start is loaded on the first clean poll after it. `hostpingctl calibrate` refuses or discards a run while any package is loaded.

## Bandwidth recheck

An idle verdict compares a reading taken in one time window with a baseline measured in another. A run reads every path of an RNIC in one batch and the RNICs one after another. On some hosts the host-memory bandwidth drifts between states over seconds to minutes. A slow state over a stretch of consecutive RNICs drops their memory paths below the baseline together while their GPU paths stay fine, and Algorithm 1 reads that as failed root ports (`cpu_root_port_failure`) and RNIC links (`rnic_pcie_failure`). An idle bandwidth verdict is therefore confirmed by a paired re-read before it is reported.

After the sweep, the paths judged `abnormal` against their baseline (every RNIC of an idle run, and the unloaded RNICs of a busy run) are grouped per RNIC and distance class. A learned sub-class is a class of its own. Each group's lowest path is re-read in 3 rounds. Each round reads it and then up to 2 references: paths of the same class and baseline on other RNICs that met their baseline in the sweep, one per RNIC, those to the same endpoint first. A loaded RNIC is never a reference. The group is decided on the re-reads alone, with the sweep's readings left out on both sides:

- The path's median is still more than `--abnormal-th` below the references' median: the drop is the path's own, and the group stays `abnormal` (`confirmed`). Only this paired comparison confirms a verdict.
- It reads with the references and meets the baseline: every path of the group is judged as a path that met its baseline. That is `normal` or, where a baseline alone does not prove health, `uncertain` with `non_affinitive`/`below_ceiling`/`no_ceiling` (`cleared`).
- It reads with the references but stays more than `--abnormal-th` below the baseline: the whole host was in a slower state than the baseline was measured in, and the group is `uncertain` with `host_shift` (`host_shift`). This holds even when the references' median lands just above the baseline threshold, because a path within `--abnormal-th` of them is in the same state, on the other side of the line.

The outcome applies to every path of the group before Algorithm 1, the gray/flapping streaks and the diagnoses read it. Each path of the group carries `bw_recheck` (`path`, `path_bps`, `ref_bps`, `baseline_bps`, `refs`, `rounds`, `outcome`), and `bandwidth_bps` keeps the sweep's reading. A group with no reference (a class that dropped on every RNIC) is not rechecked.

The recheck is bounded to at most 12 groups per run, enough for a slow window over the local and remote memory of several consecutive RNICs. Each group costs 3 × (1 + references) probes, at most 108 extra probes per run, and a run that flags no path against the baseline spends none. A recheck probe that fails leaves the group its sweep verdict, and the run logs that it abandoned the recheck. `hostpingctl calibrate` skips the recheck and reads only the sweep's readings.

## PCIe link checks

Discovery reads the capacity of each device (`pcie_rnic`, `pcie_gpu`) and `root_port` hop from sysfs as what the link can train to: `min(device, upstream port)` `max_link_speed` × `max_link_width`, with the upstream port standing in for the slot. What the link did train to is kept as `negotiated_bps` on the link, as evidence only, because a down-trained link must not become its own baseline. A hop whose maxima are unreadable falls back to Gen4 x16 (~252 Gb/s).

Every `pcie_switch` hop gets that same Gen4 x16 constant, marked `capacity_assumed` and without `negotiated_bps`, because sysfs does not describe switch links reliably. Without a `pcie_type` attribute, a switch's downstream port is paired with its own upstream port instead of its link partner. A link between cascaded switch levels may be an in-package virtual link that reports, say, 5 GT/s while carrying several times that.

Both bandwidth ceilings above hold a hop wider than that to ~252 Gb/s, the Gen4 x16 bus Fig.4 was measured behind. A healthy 400G RNIC in a Gen5 x16 slot (~504 Gb/s) can reach host DRAM at about 270 Gb/s, far under 0.985×400G, so scaling to the slot would mark every memory path `abnormal`. The cost is that a Gen5 slot down-trained to Gen4 x16 still clears the default. On such hosts, measure a healthy floor and pass `--baseline` to tighten it.

hostping also checks the negotiated link directly, independent of any bandwidth threshold. It does so when an engine run starts and, with `--pcie-interval`, on every passive sample between runs (see [Passive PCIe link monitoring](#passive-pcie-link-monitoring)):

- `rnic_pcie_failure` when an RNIC link trained below `min(device, upstream port)` maximum speed or width, and what it negotiated no longer carries the line rate. A 200G RNIC at Gen4 x16 in a Gen5 slot is not the bottleneck and is not reported.
- `gpu_pcie_failure` when a GPU link is narrower than its capability. GPU link speed is ignored: GPUs drop to a low link speed when idle and retrain on load, and hostping reads config space on an idle host.
- Confidence is `medium` on config space alone and `high` when an affinitive path from that device is also `abnormal`. A device whose upstream port maximum is unreadable is not judged, since a card's own maximum says nothing about its slot.
- `rnic_pcie_undersized` (advisory, `low`, once per RNIC per run) when an RNIC link trained at its maximum and that maximum cannot carry the line rate. This is a slot narrower or slower than the RNIC by design. It is not a fault, never becomes `rnic_pcie_failure`, and changes no path or link status. When discovery reads both maxima, the RNIC's bandwidth ceiling already follows the PCIe hop (`min(line rate, PCIe hop)`), so its paths are judged against what the slot can carry. The evidence gives the negotiated link, the device and port maxima, and the effective bandwidth against the line rate. An advisory on a device that is not a data-path NIC at all, such as a fabric-management HCA on a deliberately narrow link, is noise. Exclude the device with [`--exclude-rnic`](#excluding-rnics---exclude-rnic).

## Passive PCIe link monitoring

Every verdict above needs an engine run, and a run needs a trigger. A host that stays loaded for days without PFC pauses or drops starts none (see [Triggers](#triggers)), so a link that down-trains or starts to err on it is reported only once the host goes idle. The kernel knows about both without a probe being sent.

`--pcie-interval D` (default `0`, off; an extension beyond the papers) makes the daemon's hardware monitor read that every `D`: the negotiated link of every RNIC and GPU, and the AER statistics of the functions at the ends of the PCIe links the probes cross. It sends no probe and allocates nothing. A one-shot run does not use it, because one reading has nothing to be differenced against.

It is opt-in because none of it has been exercised on hardware. A platform that counts link errors at a steady rate, or a mistake in which function's counters stand for which link, would otherwise read as a finding on every host.

### What is read

The link attributes are the ones the [PCIe link checks](#pcie-link-checks) read when a run starts: `current_link_speed`, `current_link_width`, and `max_link_speed` / `max_link_width` of the device and of the port it hangs off. The config space file (ACS, ATS) is left alone.

The AER statistics are the sysfs files `aer_dev_correctable`, `aer_dev_nonfatal` and `aer_dev_fatal` of a PCI function, which the kernel has had since Linux 4.19 (`Documentation/ABI/testing/sysfs-bus-pci-devices-aer`, named `…-aer_stats` before 6.16). Each is one `<row> <count>` line per error type and a total. hostping reads the rows that report on the link itself:

| Row | Status bit | Counted by | Meaning |
| --- | --- | --- | --- |
| `RxErr` | Correctable 0, Receiver Error | the receiving end | Its physical layer could not decode what arrived. |
| `BadTLP` | Correctable 6, Bad TLP | the receiving end | A TLP arrived with a wrong link CRC (LCRC) or sequence number. The receiver answers with a NAK and the link partner replays. |
| `BadDLLP` | Correctable 7, Bad DLLP | the receiving end | An ACK, a NAK or a flow-control update arrived with a wrong CRC. |
| `Rollover` | Correctable 8, REPLAY_NUM Rollover | the transmitting end | It replayed the same TLPs until its replay counter rolled over, and the link retrained. |
| `Timeout` | Correctable 12, Replay Timer Timeout | the transmitting end | Neither an ACK nor a NAK came in time, and it replayed. |
| `DLP` | Uncorrectable 4, Data Link Protocol Error | the end that saw it | The data link layer saw a protocol violation. |
| `SDES` | Uncorrectable 5, Surprise Down | the end that saw it | The link went down without being told to. |

The five correctable rows and `DLP` are exactly the status bits the kernel classes as Physical Layer or Data Link Layer errors (`AER_PHYSICAL_LAYER_ERROR_MASK`, `AER_DATA_LINK_LAYER_ERROR_MASK` in `drivers/pci/pcie/aer.c`), and `Rollover` and `Timeout` are the two it attributes to the transmitter (`AER_AGENT_TRANSMITTER_MASK`). `SDES` is the one row hostping adds to them. The kernel's masks leave Surprise Down out, so its log line files it under "Transaction Layer", the label it gives every status bit outside the two masks. hostping reads it all the same, because of what it reports: the link below a port went down without being told to. Every other row is a Transaction Layer or device-internal error: a completion that timed out, an unsupported request, a poisoned TLP, a corrected internal error. Those say something about a request or a component, not about the link, and are not read.

AER has no counter for a NAK or for a replay, and none for LCRC errors alone. An LCRC error and the NAK it causes are the `BadTLP` of the end that received the TLP. A replay shows only as `Timeout` or `Rollover` at the end that replays.

The row names are the ones `drivers/pci/pcie/aer.c` has printed since the files exist. The long names in the sample output of the ABI document (`Receiver Error`, `RELAY_NUM Rollover`) are accepted too.

A count is what the kernel's AER handler recorded for the function (`pci_dev_aer_stats_incr`): one per handled error report and status bit. Several errors behind one report count once. A report that carries several status bits adds one to each of their rows, so the rows of a function do not add up to a number of errors; the ABI document says the same of the file's own total row. A masked status bit counts nothing. Where the firmware keeps AER to itself (no `_OSC` grant), the kernel counts only what the firmware passes on to it, which for corrected errors may be nothing; the files exist either way. A count is therefore a lower bound on the errors, and a count that does not move is never read as a clean link. hostping reports a link that errs; it never reports one as healthy for being quiet.

### Which counters stand for which link

A function counts what it saw itself. An endpoint and a switch upstream port count for the link above them, a root port and a switch downstream port for the link below. The kernel's own note applies: an endpoint that causes the errors may count nothing while its link partner counts them all. A link is therefore read at both ends, and a finding names the link, never one of its ends.

- An RNIC's or GPU's own link (`pcie.<rnic>`, `pcie.<gpu>`) is read at the port the device hangs off and at every function of that device. The functions of one device share its link, so two RNICs that are ports of one card each name it.
- The links above a device are filed under the topology link of their lower end: the root-port link `rp.<bdf>` when a switch hangs off the root port, and `sw.<bdf>` of the lower switch for a link between two switches. A device that hangs off the root port directly has one link, its own; `rp.<bdf>` is not read a second time under another name.

sysfs lists the functions above a device but not which pairs of them a link joins, and mainline kernels have no attribute for a function's port type. The structure of a PCIe hierarchy gives it: below a root port, links and switch-internal hops alternate. The ancestry is a root port, then pairs of a switch upstream and downstream port, then the device, and a link joins the functions at positions 2k and 2k+1. An ancestry of odd length, or one a `pcie_type` attribute contradicts, is not read above the device. That is logged at start, as is every function without AER statistics. Such a function is no end; its link is still read from the other end, and for its negotiated link.

Links no probe crosses are not read.

### Baselines, resets and unknowns

A counter is evidence only as the difference between two consecutive samples of one function:

- The first sample of a function is a baseline. What it had counted before the daemon started is never looked at, so a link that erred last week and is quiet now has no finding.
- A counter that went down is a reset, always. These are 64-bit software counters that live as long as the kernel's device does, so they do not wrap in practice. They restart from zero when the device is removed and enumerated again (a hot-plug, a rescan, a device replaced at the same address). The interval is unknown, not zero and not a huge delta, and the reading is the next baseline. This is stricter than the rule for RNIC counters, which may wrap.
- A function that stops reading (its files vanish, or stop parsing) is unknown from then on, and the first sample that reads again is a baseline: no difference spans the gap. A file that does not have the expected rows is unknown too, never a set of zero counts.

Each change is logged once. A link with no end read on a sample writes no `hostping.pcie.link.errors` sample for it.

The state lives in the daemon and is not kept by `--state-dir`. A restart starts every link from a baseline and with no window to look back over, so a link that errs heavily takes three windows to be reported again, and one that errs in bursts its next three bursts.

### The bit-error budget

A correctable error was corrected. A few of them a day are what some platforms show in normal operation, so a count is judged against a rate, and the rate has to mean something on a Gen3 x8 link as well as on a Gen5 x16 one.

The reference is a bit error ratio. `--pcie-ber` (default `1e-12`) is the ratio a link is allowed. 10⁻¹² is the ratio NVIDIA DCGM's PCIe health check holds a GPU's replay counter to (`GetExpectedPcieReplayRate` in `modules/health/DcgmHealthWatch.cpp`, read in its source), and the ratio the PCI Express generations up to 32 GT/s are commonly described as specified to. The specification itself was not available for this work, so that second statement rests on secondary sources. One direction of a link at that ratio shows

```
budget = BER × negotiated GT/s × 10⁹ × lanes × 60   link errors per minute
```

| Negotiated link | Budget at 10⁻¹² | A window is over it from | 30 windows are beyond chance from |
| --- | --- | --- | --- |
| Gen3 x8 | 3.84 /min | 5 /min | 5.1 /min |
| Gen3 x16, Gen4 x8 | 7.68 /min | 9 /min | 9.5 /min |
| Gen4 x16 | 15.36 /min | 17 /min | 18.2 /min |
| Gen5 x16 | 30.72 /min | 32 /min | 34.0 /min |

A healthy link runs orders of magnitude below it. A window in which an end of the link counts more than the budget rounded up is over the budget. One such window means little, since a link at its budget has them all the time; [Findings](#findings) says what does.

**A link faster than 32 GT/s has no budget.** From 64 GT/s on (PCIe 6.0) a link signals four levels instead of two and expects bit errors: according to secondary sources (a PCI-SIG author's slides and a vendor article; again not the specification) it is designed for a first bit error ratio near 10⁻⁶, which a forward error correction in the link layer repairs, and it retries a small share of its flits in normal operation. If a platform counts those as correctable AER errors, a healthy link would be far over a budget of 10⁻¹². What such a link counts is not established here, so its correctable errors are not judged at all: the window has no budget, which is logged once per link with the reason, `hostping.pcie.link.error_budget` has no sample, and `budget_per_minute` is absent from the finding. Its uncorrectable errors are judged like any other link's.

**The count of an end is its largest row.** One bit error can show in more than one row of the end that saw it: a corrupted TLP as Receiver Error and Bad TLP, a lost ACK as Bad DLLP and a replay timeout. The kernel also adds one to every row whose status bit a report carries. Adding the five rows up would therefore count some errors twice, and nine errors a minute could read as eighteen. The largest row is the least number of error reports the end handled, each report stands for at least one bit error, and the kernel counts reports, not errors. So a count over the budget is a ratio over `--pcie-ber`, never under. The price is an end whose errors spread evenly over several rows: it is judged at its largest row, below its true rate. `hostping.pcie.link.errors` is not a count of errors for the same reason: it adds up what the rows of both ends counted, as the kernel reports them.

The budget applies to each direction separately. The monitor keeps a separate history for each PCI function. Taking the larger of the two counts every minute would select upward fluctuations from both directions. In a 14-day simulation with independent Poisson counts averaging 15 errors per minute at each end of a Gen4 x16 link, that calculation produced a sustained finding for 11,980 of 20,160 minutes. Judging the two histories separately produced none in the same test (`TestPCIeWatchIndependentEnds`).

A window closes on the first sample at least one minute after it opened. A function contributes a correctable rate only if every sample in the window provided a valid difference. A gap or reset clears that function's rate history. The other functions keep theirs.

An uncorrectable error needs only one valid difference. If the function disappears, resets or becomes unreadable later in the window, the monitor keeps the observed deltas and reports the affected BDF and rows when the window closes. If no function provided a complete window, the report omits `errors_per_minute`.

The budget of a window is the largest that one of its samples gave. A GPU drops its link speed while idle and retrains under load, and the errors it counted at the higher speed must not be held to the lower one. A window in which no sample read the negotiated speed and width has no budget, and its rate is not judged. Neither is a window with a sample faster than 32 GT/s, whatever its other samples read.

The budget of a link below a root port or between switches is taken from the link attributes of its lower end. [PCIe link checks](#pcie-link-checks) explains why those attributes are not trusted as a capacity. A link that reports a fictitious low speed gets a smaller budget than it should, which errs toward a finding. Whether such a link counts link errors at all is not known; `--pcie-ber` is the remedy if one does.

`--pcie-ber 0` judges no rate. Raise the ratio on a platform that errs steadily without harm, for example `1e-10` for a hundred times the budget.

### Findings

Each function keeps up to 30 consecutive windows with a known rate and budget. The allowance for each window is its budget rounded up and multiplied by its length in minutes.

Each link holds at most one finding. An uncorrectable error takes priority. For the rate evidence, the monitor selects a sustained finding ahead of a suspect, then the higher average rate across that function's history. Both the latest rate and the history in the report come from the selected function. The report also lists the individual counter deltas at each end.

**The budget is not a sharp threshold.** Bit errors arrive at random, so what a link counts is a Poisson number around its rate. A link that runs exactly at its budget is over the rounded-up budget in more than a third of its windows, and across 30 windows about one time in five. Calling every excess a finding accused links that run within their budget: with random errors at 85 % of the budget, an earlier form of this rule was sustained 84 % of the time. So a finding begins only when the excess is more than chance explains:

```
errors of the windows  >  allowed + 3 × √allowed
```

√allowed is the standard deviation of what a link at its budget counts over those windows. For 30 one-minute windows of a Gen4 x16 link that is 480 + 66 = 546 errors, 18.2 a minute, against the 16 a minute the budget allows. The margin scales with the stretch: one window needs 29 errors, three need 69. A few windows therefore need a much larger relative excess than thirty, and a daemon that has just started is not accused on its first noisy minutes.

| State | When | What it is |
| --- | --- | --- |
| `suspect` | The windows hold more errors than chance explains, and a burst or two account for it. | A hint. It names no cause. It is logged, and with `--pcie-probe-interval` it starts a probe. |
| `sustained` | The windows hold more errors than chance explains; three of them in a row were over the budget, or the link was over it at three separate times; and the errors are still more than chance explains with the two worst bursts left out. | A verdict: `pcie_link_errors`. |
| `uncorrectable` | An end counted a `DLP` or `SDES` in one of the last three measured windows. It needs no budget. | A verdict: `pcie_link_errors`. |

**A verdict takes more than a burst or two.** A device reset, a retrain or a hot-plug can put a burst of receiver errors into one window, or into two in a row when it falls across their boundary. That says nothing of the link once it is over, however large the burst. Two conditions keep it a suspect:

- Three windows in a row over the budget, or three separate times over it (windows in a row count as one time). The first is a link that errs steadily: it is reported at its third window when it errs heavily. The second is a link that errs in bursts, as one that errs only under traffic does: 1200 errors a minute in one minute of every three is never over the budget three windows in a row, and is reported at its third burst.
- The two worst bursts are left out, and what remains must still be more than chance explains. A burst here is one window, or two in a row, that each hold more than chance explains on their own (29 errors or more in a minute for Gen4 x16); three such windows in a row are no burst and stay in. This is what keeps one burst on a link that runs near its budget a hint. Such a link is over its budget in single windows by chance, which made the three separate times, while the burst alone put the windows beyond chance. With random errors at 78 % of the budget, a simulation of the rule without this condition made one burst a verdict in 96 % of the trials; `TestPCIeWatchBurstsOverRandomErrors` finds none with it. It also means three small bursts in a quiet half hour are a hint: two are left out, and the third alone is not beyond chance.

**A finding stands while the windows hold more errors than the budget allows them**, with no margin, and ends on the first window they do not. The margin at the start and none at the end keep a link whose rate sits just above the budget from being reported and cleared with every fluctuation. The evidence prints the two rates this compares, the errors per minute across the windows and what the budget allows them, with one precision for both, so a standing finding always reads as a rate above its limit. The report carries them as `recent_errors_per_minute` and `recent_budget_per_minute`.

How long a finding outlives its errors follows from that. After a rate a little over the budget it ends within a few windows. After a heavy rate or a large burst, the windows hold more than the budget allows any 30 windows, so the finding stands until those windows are no longer looked back on: up to 30 windows after the last of them. A link that errs every ten minutes is thus one finding that stands, logged once and reported at a steady pace, not one that comes and goes with each burst.

**What the margin costs, measured.** `TestPCIeWatchRandomErrorsAroundTheBudget` drives the rule with random errors at a steady rate for 14 days each, on a Gen4 x16 link (budget 15.36 a minute):

| Errors a minute | Share of the budget | Time sustained | Separate verdicts in 14 days |
| --- | --- | --- | --- |
| 12, 13, 14, 15 | 78 % to 98 % | never; no finding and no log line | 0 |
| 15.36 | 100 % | never; no finding and no log line | 0 |
| 16 | 104 % | 0.3 % | 3 |
| 17 | 111 % | 34 % (a suspect for another 5 %) | 58 |
| 18 | 117 % | 96 % | 20 |
| 20 | 130 % | 100 % | 1 |
| 25 | 163 % | 100 % | 1 |

These results describe one simulation with one active end. Random fluctuations can still produce a finding at or below the budget, especially when there are few windows. Two more numbers from the same tests: within 45 minutes of a fresh start, which has few windows and looks at them again with each one added, a link at its budget was accused in 1 of 400 starts and one at 91 % of it in none; and one or two bursts on random errors of up to 91 % of the budget never became a verdict, while three always did.

**How fast a verdict comes** follows from the same sum. A link that was quiet and starts to err is beyond chance once its errors exceed what the budget allows all the windows looked back over, plus the margin: for Gen4 x16 after 3 windows at 190 errors a minute or more, after 6 at 100 a minute, after 18 at twice the budget. A rate of exactly 18 every minute never is; with random errors the table above applies.

What this rule does not catch:

- **A steady rate up to about a sixth over the budget.** The table above.
- **Bursts further apart than about a quarter of an hour.** Fewer than three of them fall into 30 windows. The link stays a suspect: in `pcie_links`, on `hostping.pcie.link.errors`, where a rate over a longer range shows it, and in the log. A suspect is logged when it begins and again when another burst comes 30 windows or more after it was last logged, so such a link leaves a line about every half hour instead of one for good. Looking back further would catch it and would also let three unrelated events of a day make a verdict.
- **Two bursts, and three small ones.** Whatever the size of two, they are a hint. Three count only when one of them alone is beyond chance for the windows that remain.
- **Three or more windows in a row from two bursts.** A burst that ends in one window and another that begins in the next read as three windows in a row, and are taken for a link that errs steadily.

With `--pcie-interval` above a minute the windows are longer, and so is everything counted in windows: at `10m` a finding looks back over five hours. A longer window also holds more of what the budget allows, so a smaller relative excess is beyond chance.

A window with no complete readings and no observed uncorrectable errors drops any finding at once. A window with no budget ends a suspect or sustained finding. Both are logged as such, not as a recovery: the evidence is no longer current, and unknown is not healthy. An uncorrectable finding ends when three windows in a row counted no uncorrectable error, and its log line says that.

### What is reported

`pcie_link_errors` is a cause of its own. An error rate over the budget shows that the link is marginal. It does not show that the link has lost bandwidth, which is what `rnic_pcie_failure`, `gpu_pcie_failure` and `cpu_root_port_failure` mean. So the counters never produce one of those, never raise their confidence, and never change a path or a link status. Whether the link is also a bottleneck is what the probes say, and both causes can stand in one report.

It is always `medium`: one line of evidence, with thresholds that no hardware has confirmed yet. It is not raised when the probes of the same run name the same link. That agreement is already in the report as the probes' own cause at its own confidence, and counting it twice would let unvalidated counters turn a verdict into a page. The evidence of `pcie_link_errors` in a run's report ends with what else the run names at the link: `the same run also names the link (gpu_pcie_failure)`, or `the same run names no other cause at the link (counters only)`.

A link that trained below its capability is not a new verdict. It is judged by the rules of [PCIe link checks](#pcie-link-checks), unchanged, including their `medium` for config space alone. The passive reading only applies them on every sample instead of at the next run, and only to a speed and width that read the same on two consecutive samples, so a link caught while it retrains is not reported.

An engine run reports both as it always reported a down-train: it reads config space as it starts, and it is handed the standing findings. Between runs, what the passive reading proves on its own is written as a **passive report**: `trigger` and `mode` are `passive`, `paths` and `links` are empty, `causes` holds the down-train causes and `pcie_link_errors`, and `pcie_links` the findings behind them. It is written

- at once when a cause stands that no report has named within the last `--idle-interval`, and
- again once `--idle-interval` (at least a minute) has passed since a report last named a standing cause, whether that was a passive report or an engine run's.

So every standing passive cause is named by some report at least once per `--idle-interval`, and a passive report is written only when no engine run did it. That is the pace at which an idle host repeats a standing cause. It lets a rule that wants a code in two reports see a passive cause on a host that never goes idle, without making an idle host report it twice per interval. This pacing applies to recurring rate and down-training findings. A denied idle gate skips the probes while allowing any due passive report.

**A poll that fails still reports.** The passive reading stands on PCI files, not on the RNIC counters. An RNIC whose link goes down leaves the bus, and every monitor poll then fails on its counters for as long as it stays away. The monitor hands the passive reading on with the error, and the daemon exports its counters and writes the passive report that is due, so the Surprise Down the port counted is reported while the polls fail.

**An uncorrectable link error is an event, and is named by two reports.** A rate is a condition that stands; an uncorrectable error happened once. The daemon treats it as a cause of its own, apart from the error rate of the same link, in two ways.

- It is reported with the window that counts it, also on a link whose rate already stands as `pcie_link_errors` and was reported a minute ago. Under one identity the error would count as named by the rate's reports and never appear in one: the uncorrectable finding stands three windows and then gives way to the rate again, before the cause is due.
- Its finding stands three windows, which at the default flags is less than one `--idle-interval`, so the cause could be gone before it is due a second time. One report raises no alert under the packaged rules, which want a code in two reports within 30 minutes. The daemon therefore keeps the cause after its finding ended until two reports have named it, an engine run's report counting as one, and names it in the next passive report that is due. That report repeats the evidence of the window that counted the error, with the end and the row, and ends `that is the window the error was counted in: none was counted since and that finding has ended. It is repeated because every uncorrectable link error is named by two reports`. `pcie_links` then lists the link only if another finding stands on it, and a link whose rate stands has two `pcie_link_errors` causes in that report: the rate and the error.

Every window with new uncorrectable errors starts a fresh pair of reports, including consecutive windows with identical counts. An earlier event that two reports have not named yet stays with the link: every report of the new event also repeats the earlier event's evidence, as `previous uncorrectable window (…)` in the same cause, until two reports have named the earlier one. In the report of an ended finding, that comes before the sentence that the evidence ends with. [specs/](../specs/README.md) has a formal model of these rules. Further samples of the same closed window do not restart the interval. A held idle report only acknowledges events it observed: the one it was handed, also when a newer one has replaced it since, and the earlier ones it repeats.

With the default `--idle-interval` of five minutes a single event produces two reports five minutes apart, which the rule tests in `contrib/prometheus/` show to raise `HostpingDiagnosis`. With an `--idle-interval` of 30 minutes or more the two reports are too far apart for those rules, as two idle runs would be. A link that trained up again, or an error rate that ended, is a condition that is over and is not repeated.

**A held idle report comes first.** No passive report is written while an idle-mode report is held for its clean poll. The run behind it was handed the findings that stood when it started, so its report names those causes once it is confirmed, and a passive report a poll ahead of it would say them twice. A cause that appeared after the run started is not in that report and is reported on the poll that settles it. A poll that fails cannot settle a held report. It holds the passive report back all the same, for one minute from the end of the run: polls that recover within it let the idle report name the cause once. After the minute the passive report is written, and if the polls recover later and the idle report is confirmed, it names the cause a second time. That repeat is left as it is.

A cause that goes away is logged, not reported: a link that trained up again by the daemon, the end of a link-error finding by the monitor that held it.

A passive report is no engine run. It counts in `hostping.diagnosis.count`, and the run counters, the liveness timestamps, and the path, link and host-idle gauges keep what the last run left. One series it shares with the runs: a passive report that cannot be written to `--report-file` or stdout adds to `hostping.engine.run.failed{stage="report"}`, the one counter of reports that were lost, and is not retried. It is not held for a clean poll, since nothing in it was judged against an idle baseline. Every report made while a finding stands, of either kind, carries it in `pcie_links`, suspects included.

### Probing the affected RNICs

`--pcie-probe-interval D` (default `0`, off; needs `--pcie-interval`) lets a passive finding start a run. The monitor applies the current sample before selecting links. A cleared finding spends neither cooldown nor probe interval. On a host that is not idle, a link with a suspect, a `pcie_link_errors` or a passive down-train cause starts a busy-mode run with trigger `pcie_link`, at most once per `D` and link and never inside `--busy-cooldown`, for as long as the finding stands. A suspect stands for up to 30 windows after a large burst, so one burst is probed more than once when `D` is shorter than that. A run of any other trigger sweeps every RNIC and counts as the link's probe. Like `--busy-interval`, it needs every RNIC classified.

The run sweeps only the RNICs whose busy-mode probes cross one of the links: an RNIC for its own link, the RNIC a GPU is affinitive to for the GPU's link, the RNICs under a root port or switch for its link. A mutual burst is sent only between RNICs of the sweep (the scheduled mutual probe, when it runs, reports its window as in any run). A link no busy probe crosses starts no run.

The restriction is by RNIC and not by path because of what a busy verdict rests on. A loaded RNIC's path is judged against its siblings on the same RNIC, so that RNIC's whole busy probe set has to be measured. An unloaded RNIC is judged against the idle baseline, and that verdict is only confirmed by the paired [bandwidth recheck](#bandwidth-recheck), which reads it next to other unloaded RNICs. So when the sweep holds an unloaded RNIC, up to two other unloaded RNICs are swept with it as references. Without them a slow window over that RNIC's batch would stand as a failed link.

An idle host gets no such run. Its next idle run sweeps everything within `--idle-interval`, and a busy run would judge nothing there.

What the run adds depends on §4.3. On a loaded RNIC it can confirm a GPU link, by the sibling comparison. It cannot see a cap on the RNIC's own link or on a root port, which throttle every sibling alike. Those stay with the passive cause until the host is idle.

A `pcie_link` run tests few links. Its report lists every link, the untested ones `uncertain`, but it rewrites `hostping.link.status_code` and `hostping.link.abnormal_count` only for the links it tested, so the others keep the verdict of the last run that did. For the same reason it leaves `hostping.endpoint.skipped` and the engine's log of skipped endpoints at what the last full run said; its own skips are in its report. It leaves the `--busy-interval` counting, which is about the whole host.

### NVIDIA GPU replays

With `--pcie-replay` the live Linux daemon queries
[`nvmlDeviceGetPcieReplayCounter`](https://docs.nvidia.com/deploy/nvml-api/group__nvmlDeviceQueries.html)
once per GPU on each passive sample. NVML gives a direct reading in the
driver. DCGM exposes `DCGM_FI_DEV_PCIE_REPLAY_TOTAL` too, but would add
a dependency on a host engine and its field sampling cadence. Only NVML
is used. The driver must provide `libnvidia-ml.so.1`, PCI bus ID lookup,
UUID and replay queries. NVIDIA documents replay support on fully
supported Kepler or newer GPUs. The runtime result decides availability.

The API returns a 32-bit unsigned count on Linux. No reset epoch is
provided. Each canonical PCI address must identify a single GPU link,
and each UUID must appear once. A new UUID at the same address, a decrease
(including possible wrap), or the first successful read after a gap starts
a baseline. A reset followed by enough increments to exceed the previous
value between polls cannot be detected. No count is extrapolated.

A background worker queries all GPUs in one child process with a shared
two-second deadline. The poll loop can start a probe without waiting for
NVML. If another sample falls due while the worker is busy, the daemon
discards the outstanding result, skips the overlapping sample and clears
the baseline.
A timeout discards the batch. A GPU-specific NVML error affects only that
GPU. A child still waiting in the kernel prevents another from starting.
AER is recorded first. Replay never changes an AER budget, verdict or
probe decision. Neither source provides separate totals for NAKs or LCRC
errors. The same incident can affect both sources.

### What is not read

- **The root-port totals.** `aer_rootport_total_err_cor` and its siblings count the error messages a root port received from the whole hierarchy below it. They name no link, and the per-function counters above already attribute the same errors to one.
- **AMD uncore counters.** The kernel registers `amd_df` and `amd_umc_<n>` with a `format/` directory only (`arch/x86/events/amd/uncore.c`): it names no event and publishes no scale or unit, where the Intel IMC PMUs do. The encodings are per processor family and live in perf's event tables, and the bytes one count stands for would have to be measured on each family, as [Inter-socket utilization](#inter-socket-utilization) had to for UPI. Memory and inter-socket utilization on AMD stay unknown.
- **IOMMU counters.** `amd_iommu_<n>` does name its events (`arch/x86/events/amd/iommu.c`: `mem_iommu_tlb_pte_mis` and others), and they could be opened as the IMC counters are. hostping has no rule that an IOTLB miss rate would feed and no threshold that would make one, so it reads none.
- **Link retraining and equalization state.** Neither is in sysfs.

## Busy classification

Busy classification cannot use the distance-class baseline, because service traffic depresses every loopback on a loaded RNIC. §4.3 compares the RNIC's own endpoints against each other instead. That comparison is scoped to one communication distance: a remote-memory path is judged against remote-memory siblings and a GPUDirect path against GPUDirect siblings, not against whichever distance happened to measure highest. Those distances can sit more than `--abnormal-th` apart on a healthy host, which is why they carry separate baselines, and a flat per-RNIC comparison reported healthy paths `abnormal` whenever the host was under load. A learned sub-class narrows the comparison the same way: its paths are compared only with each other.

A distance with no second endpoint to compare against, such as a single memory node per socket, stays `uncertain` with `rnic_busy`. Unloaded RNICs in the same run are still judged against the baseline, which is the workaround §4.3 names for the paths a loaded RNIC cannot decide.

### Sibling median

Within a distance, a path is `abnormal` when it reads more than `--abnormal-th` below the median of its other siblings. The path's own reading is left out, and an even count averages the two middle readings.

The obvious reference, the highest sibling, is biased under load. Healthy siblings scatter by several percent per reading, and the maximum of three such readings sits well above their typical level, so a healthy path lands `--abnormal-th` below it at a steady rate. The median of the others sits at the siblings' typical level, one outlier sibling cannot move it, and a path cannot raise its own bar. With a single sibling it is the same comparison as the maximum. Only distances with three or more paths judge differently.

The trade-off is a fault that degrades most of a distance at once. When two of three siblings drop together, each is compared against a median that includes the other degraded one, so the busy comparison needs a deficit of about a third instead of a fifth (at the default `--abnormal-th`) to flag them. The idle full mesh still judges every path against its baseline and catches that case.

### Repeated samples

The comparison is only as steady as the readings behind it. With one probe per endpoint, the sibling spread of a healthy loaded RNIC clears `--abnormal-th` on its own, so a busy run reports `abnormal` paths, a different set each time. Each path that has a sibling to be compared against is therefore measured `--busy-samples` times (default 3), and the median of the readings is what gets classified. The median is taken per field, since the analyzer reads bandwidth and small-message latency independently.

§4.3 also wants the probe overhead on a loaded RNIC small, so the repeat is spent only where it can decide something: busy mode, an RNIC the monitor reported loaded, and a distance that holds a second endpoint. Idle runs, unloaded RNICs and distances with one endpoint keep their single probe, and `--busy-samples 1` restores the single reading everywhere.

### Busy recheck

Under heavy service traffic the median of a few readings still lets a healthy path through now and then. The per-reading spread grows with load and has a heavy low tail, and the classes are small, so a path's median sometimes lands `--abnormal-th` below its siblings', a different path each run. A busy verdict is therefore confirmed by a paired re-read before it is reported.

After the sweep, each path judged `abnormal` against its siblings is re-read in 3 rounds on the same loaded RNIC. Each round reads the path and then each other path of its class once (at most 4, flagged or not), so both sides share a time window. Flagged siblings count. In a class of three, one sibling that happens to read high in the sweep flags the other two at once (each is judged against the median of that high reading and the other low one), and each of the two is then the other's reference.

The verdict stands only if the median of the path's re-reads is still more than `--abnormal-th` below the median of all sibling re-reads of those rounds. The sweep's own readings of the path are left out of that comparison. They are the readings that flagged it, picked for being low, and they were not taken next to the sibling re-reads. A path the recheck does not confirm is `uncertain` with `rnic_busy`, like any loaded path that matches its siblings, before Algorithm 1, the gray/flapping streaks and the diagnoses read it. Either way the path carries `busy_recheck` (`path_bps`, `sibling_bps`, `siblings`, `rounds`, `confirmed`), and `bandwidth_bps` keeps the sweep's reading.

A class is rechecked however much of it is flagged. A genuine class-wide drop is still confirmed as long as a healthy sibling reads high in the same rounds. A path whose siblings all read as low as it does next to it is not degraded against them, which is the answer on a loaded RNIC.

The recheck is bounded to at most 8 paths per run, enough for a whole class. Each path costs 3 × (1 + siblings) probes on the loaded RNIC, at most 120 extra probes per run (one flagged path in a class of three costs 9), and idle runs spend none. A recheck probe that fails leaves the path its sweep verdict, and the run logs that it abandoned the recheck. `--busy-samples` still sets the sweep's readings, and the recheck runs whatever it is set to.

### Busy classification and hosts without siblings

On a host where every RNIC reaches only one endpoint per distance in the busy probe set (one local and one remote memory node and a single affinitive GPU, say), no busy-probed path has a sibling. A busy run then reports every one of them `uncertain` with `rnic_busy` and never a bandwidth verdict. This is a known limitation, not a fault. Such hosts are diagnosed by idle runs (the full mesh against the distance baselines) and by the PFC pause and drop counters, which still trigger and report while the host is loaded.

Comparing a path with the same distance on other RNICs was evaluated and rejected. Collectives do not spread load evenly across RNICs, so comparably loaded peers are rarely available. Even equally loaded RNICs read consistently different under service traffic, which turns every such comparison into a false positive.

## Latency

Latency is judged separately. NSDI'23 §3.2 names latency increase as a symptom of its own, and §5 applies `Abnormal_th` to "latency or bandwidth". Without a latency verdict, a hop that adds latency without costing bandwidth (an extra translation step on a path that is not bus-bound) would go unreported.

### Latency verdict and reference

Each path's small-message p50 gets a `latency_status` (`normal`/`abnormal`/`unknown`), a `latency_reason` and the `latency_ref_ns` it was judged against. It is `abnormal` when it exceeds that reference by more than `--abnormal-th`. The reference is:

- the `LAT` you set for the path's distance or learned sub-class (`user_baseline`), or
- when you set none, the median of the host's other paths at the same distance and sub-class across every RNIC (`siblings`). This needs at least three of them; otherwise the verdict is `unknown` with `few_siblings`.

Against siblings, a path must also sit at least `--latency-floor` (500 ns by default) above the median. A small-message p50 is a µs or two, so `--abnormal-th` alone is a few hundred ns, which is within what separates healthy paths of one distance. The detours §3.2 is after cost about a µs (Fig.4's root-complex detour adds 1.2 µs). A `LAT` you set has no such floor.

The default assumes healthy paths of one distance stay within a few hundred ns of each other from run to run. On a platform where a healthy path's p50 moves by more than that, between levels about a µs apart for example, a path on the upper level clears both tests against siblings on the lower one, and `latency_status` reports a different path `abnormal` every few runs. Raise `--latency-floor` above that spread there. The sibling comparison then misses rises smaller than the floor, which on such a platform it could not tell from the jitter anyway.

### Latency recheck

A sibling verdict is then confirmed by a paired re-measurement. Siblings are measured at different times, because a run probes RNIC by RNIC. A slow time window over one RNIC's batch (memory latency that drifts between states, see [operations](operations.md#hosts-with-dynamic-uncore-or-memory-power-management)) or a single reading in a path's tail would otherwise read as a slow path.

After the sweep, each path judged `abnormal` against its siblings is re-read 3 times. Each read is followed by one sibling of its class (on other RNICs first, one RNIC after another), so both sides share a time window. The verdict stands only if the median of the path's re-reads still exceeds the median of the sibling re-reads by `--abnormal-th` and `--latency-floor`. Otherwise the path is `normal` with reason `recheck_cleared`. Either way the report carries the re-reads in `latency_recheck` (`path_ns_p50`, `sibling_ns_p50`, `siblings`, `confirmed`), and a confirmed cause's evidence quotes them. The recheck changes only the latency verdict: `small_lat_ns_p50`, bandwidth and `status` keep the sweep's readings.

The recheck is bounded. It takes at most 16 paths per run, and none in a class where more than half of the judged paths are flagged (a class-wide rise), none in busy runs and none during `hostpingctl calibrate`. A path whose rise the locality check below already clears on the sweep readings is not rechecked, so it takes none of the 16.

When more paths are left than that, the run takes them in turn across RNICs (one path per RNIC per pass) from a window that moves on by 16 every run. Every flagged path is then rechecked within a few runs, and the RNICs probed last are still reached. A path left out keeps its sweep verdict and carries `latency_recheck_skipped` `cap`. A recheck probe that fails leaves the path its sweep verdict. A verdict against a `LAT` you set is never rechecked.

### Locality check

A sibling verdict still standing after the recheck faces one more test. On some platforms every RNIC of one NUMA node reads slower together for minutes (power management of the die they hang off), and the recheck confirms that rise because its siblings sit on other nodes.

A path still `abnormal` against its siblings is therefore compared with the paths of its class from the other RNICs on its RNIC's NUMA node, by the same rule (`--abnormal-th` and `--latency-floor` over their median sweep reading). If it is not high against them, the rise belongs to the node and not to the path. The path is then `normal` with reason `locality_shift`, and `latency_locality` (`numa`, `ref_ns`, `rnics`) records the reference.

The sibling verdict stands when:

- no other RNIC on the node has a judged path of the class (a host with one RNIC per NUMA node, as under sub-NUMA clustering, keeps the sibling verdict),
- the RNIC's NUMA node is unknown, or
- the endpoint reads slow from most other nodes too. If a strict majority of the other NUMA nodes with a judged path to the same endpoint have an `abnormal` one, the endpoint is slow, and every RNIC sees that. A platform shift spanning several nodes at once still leaves the rest reading it normally.

### Latency streak

A sibling verdict that survives both checks is still reported only once it persists. Now and then a single healthy path reads high in one idle run, holds up in its recheck, and is fine in the next, while another path does the same. A real per-path fault does not come and go between runs.

Each path therefore carries `latency_streak`, the number of consecutive idle runs (this one included) that read it `abnormal` against its siblings. A run that reads it normal, or cannot judge or measure it, resets the streak. Busy runs leave it untouched. A run whose recheck cap left the path out (`latency_recheck_skipped` `cap`) holds its streak and names it in no cause, whatever the streak, because nothing in that run confirmed the reading. A streak grows only in runs that rechecked and confirmed the path, or that planned no recheck for its class at all.

Only a path whose streak reached 3 becomes a `path_latency_abnormal` cause. The daemon reports it on the third consecutive idle run that reads it `abnormal`, about two idle intervals after the first run that sees it. Below that, the path keeps `latency_status` `abnormal` in the report and the metrics, but no cause names it. A verdict against a `LAT` you set needs no streak. The streaks live in the daemon's engine, are rolled back with the other streaks when an idle run is discarded, and are kept across a restart by `--state-dir`.

### One-shot runs

A one-shot run (`hostpingctl diagnose`, `hostping --once`) has no earlier run to compare with. There a sibling verdict is reported when its paired recheck confirmed it (a second, interleaved reading), and not when the recheck did not reach it.

### What is not judged

- The Fig.4 latencies are never used. Unlike the bandwidth defaults, nothing scales them to the hardware, so they would flag any host whose normal latency differs.
- Busy runs judge no latency (`busy`), because service traffic inflates a loaded RNIC's posting overhead.
- The large-message latency is not judged on its own, since Eq.1 already turns it into the bandwidth.

This is more conservative than the paper, which calls a path abnormal on either signal. The latency verdict never changes `status` and never feeds Algorithm 1, because a reference that weak should not paint hops abnormal. It surfaces as `hostping.path.latency_status_code` and as the advisory `path_latency_abnormal` cause (see [Diagnoses](#diagnoses)).

## Link localization

Algorithm 1 then localizes links from the classified paths. Any path may mark the hops it crosses `normal`. Which abnormal paths may mark a hop `abnormal`, and count toward its `abnormal_cnt`, depends on the mode:

- An idle run is §4.3's full-mesh test, so every abnormal path judges every hop it crosses. A root port with a transit fault is counted by the RNICs under other root ports too.
- A busy run keeps §4.3's restriction for the busy RNIC's root port. Service traffic there can depress what other RNICs measure through it, so the root port, switch and GPU links under a busy RNIC are marked `abnormal` only by that RNIC.

An RNIC's own PCIe link is always judged by that RNIC alone.

## Discovery

### GPU interconnects and CXL memory

On a live host, `hostpingctl topology` adds the following inventory after
discovering the RDMA graph. It queries only GPUs already in `endpoints`,
so a GPU without a discoverable PCI root port is still outside the graph.
An absent field or pair means unknown. The daemon does not collect this
inventory. With `--sim` or `--topology-file` the command prints only the
selected graph, without consulting the local drivers.

- `gpu_peers` lists each confirmed GPU pair once. `source` and `target` are
  endpoint IDs in discovery order. The connection is undirected.
  - For `kind: nvlink`, `nvlinks` is the bonded count in the matching
    `NV#` cells of `nvidia-smi topo -m`. The driver indices are matched
    to endpoints by full PCI address, including the domain. Discovery
    checks the matrix's GPU labels and rechecks the index-to-address
    mapping before reporting peers. A change discards the NVLink pairs.
    The matrix cannot distinguish a direct connection from one through
    NVSwitch or identify individual links and switches.
  - For `kind: xgmi`, Linux KFD reports an enabled XGMI I/O link in
    each direction. The GPU's DRM render node identifies its PCI device.
    KFD's `generation_id` must be readable and unchanged across the scan.
    On GPUs exposing `current_compute_partition`, only `SPX` represents
    the whole GPU. Ambiguous mappings, indirect KFD `p2p_links` and CPU
    nodes are excluded.
- `endpoints[].c2c_enabled` is the GPU's `c2c.mode` from `nvidia-smi`.
  A driver reporting `Disabled` yields `false`. An unsupported mode is
  omitted. The mode alone cannot identify the CPU peer or a DMA route.
- `cxl_memory` lists Linux CXL memory devices from `/sys/bus/cxl/devices/memN`.
  The `device` name belongs to the CXL bus and can coincide with a hostping
  memory endpoint ID. `pcie_bdf` and `root_port` describe the PCI attachment
  where visible, including root ports outside the probed graph. `ram_bytes`
  and `pmem_bytes` are the reported volatile and persistent partition sizes.
  A zero describes that partition only. On Linux 6.18, uninitialized media
  can appear to have one byte of volatile memory. In that case both sizes
  are omitted. These fields do not say how many bytes are online.
  The device's `numa_node` describes host PCI proximity, so discovery
  cannot use it to assign the memory to a NUMA node. An empty CPU list
  alone cannot distinguish CXL from HBM.

When loading a topology file, each pair must name two distinct GPU endpoints
and appear only once, in either order. NVLink requires a positive `nvlinks`
count. XGMI has no such count. Only GPU endpoints can carry `c2c_enabled`.
Each CXL device must have a unique `memN` name. Its optional `pcie_bdf`
must include the PCI domain.

A GPU loopback reads and writes the same GPU through an RNIC. Its result
cannot establish the health of a GPU pair. Inventory adds no probe targets
or hops to `paths` or `links`, and has no effect on Algorithm 1, baselines,
saved state or metrics. Localizing faults on these connections will require
measurements that identify the transport, both endpoints and the route used.

### Sub-NUMA clustering

Sub-NUMA clustering (Intel SNC, AMD NPS > 1) splits one CPU package into
several NUMA nodes. Discovery takes a node's socket from the
`physical_package_id` of the CPUs in its `cpulist`. The RNIC, GPU and memory
`socket` fields therefore name the package, and `numa` names the node.

- NUMA nodes of one package are joined by `mesh.A-B` links (kind `snc_mesh`,
  where A and B are the NUMA node numbers). Only different packages are joined
  by `upi.A-B`.
- A GPU path between two NUMA nodes of one package is `cross_root` and crosses
  the mesh link. A `cross_socket` path runs between packages.
- Memory distances stay per NUMA node: `local_mem` on the RNIC's own node,
  `remote_mem` on any other. A remote node of the same package is reached
  across the mesh, not UPI.
- A path between packages crosses the one `upi` link and no mesh link, because
  which node a package's UPI agent sits on is not visible.

A fault that Algorithm 1 localizes to a mesh link is `snc_mesh_failure`. Its
confidence follows `upi_failure`: `high` when the link is abnormal or gray for
`--flap-window` tests. The UPI causes only name `upi.*` links.

A host where every package holds one NUMA node, or whose package information
is unreadable (logged once at start), keeps one socket per NUMA node, numbered
by node, with no `mesh.A-B` links. Link IDs are part of the `--state-dir`
fingerprint, so turning sub-NUMA clustering on or off starts a saved state
file over. Memory-only NUMA nodes (empty
`cpulist`: CXL, HBM) are not memory endpoints and have no package.

### Excluding RNICs (`--exclude-rnic`)

Discovery takes every device under `/sys/class/infiniband` except bonding
devices as an RNIC. Not every such device is a data-path NIC. A host that
manages its GPU fabric's switches over an InfiniBand subnet of its own exposes
the HCA into that subnet as ordinary InfiniBand RNICs, often on a narrow PCIe
link. Probing it puts RDMA traffic into the fabric's control plane, and its
paths, links, metrics and `rnic_pcie_undersized` advisories are noise.
`--exclude-rnic` drops such a device from discovery:

```bash
./bin/hostping --exclude-rnic mlx5_4 --exclude-rnic mlx5_5,0000:3c:00.1
```

Each value names a device by its exact IB device name or PCI address. Repeat
the flag or separate names with commas. Each function of a multi-function card
is its own device.

An excluded device is never probed and never paired by the mutual probe. It
has no topology link, path or metric series. Discovery logs each excluded
device once at start, and `hostpingctl topology` lists them under `excluded`
(`device`, `pcie_bdf`, `reason: operator`).

Start-up fails when a name matches no device or when every device is
excluded, so a typo cannot leave the device probed. The flag applies to sysfs
discovery only. With `--sim` or `--topology-file` it is an error; leave the
RNIC out of the file instead.

Discovery also warns, once per device, when an InfiniBand RNIC looks like a
management HCA. The warning excludes nothing. The signs are:

- the subnet manager of its port runs on this host (its `sm_lid` is the LID of
  a local port), or
- its IPoIB netdev is administratively down while the IB port is ACTIVE.

Either can be legitimate on a data-path host, such as a host that runs the
cluster's subnet manager or an RDMA-only port, so it stays a warning:

```
hostping: topology: warning: mlx5_4 (0000:3c:00.0) looks like a management HCA (the subnet manager of port 1 (LID 1) runs on this host; its netdev ibs1 is administratively down while the IB port is ACTIVE); if it carries no data traffic, pass --exclude-rnic mlx5_4
```

RNIC IDs (`rnic0`, `rnic1`, …) are positions in the sorted device list.
Excluding a device, like adding or removing one, renumbers every RNIC after
it. Dashboards and alerts that must follow one physical RNIC should key on its
`device` or `pcie_bdf` instead of the ID. Both appear in `hostpingctl topology`
and on `hostping_rnic_info`. Join them onto any `rnic` series, for example
`hostping_path_abnormal * on (instance, rnic) group_left (device, pcie_bdf)
hostping_rnic_info` (see
[operations.md](operations.md#joining-physical-identifiers)). The daemon's
saved state (`--state-dir`) belongs to one topology and starts over when the
set of RNICs changes.

## Diagnoses

hostping reports the causes from NSDI'23 and ToN'24, plus a few of its own.
[runbook.md](runbook.md) has one section per diagnosis code.

- From NSDI'23: RNIC/GPU PCIe failure, memory channel failure, UPI failure,
  CPU root port failure, memory flapping, ACS, ATS, RNIC slow start, Tx
  window, overloaded UPI/memory.
- From ToN'24: RNIC connectivity failure, RNIC intermittent timeout, ToR
  switch anomaly, RNIC cross-rail unreachability (`--mutual-scope=host` only),
  RNIC packet drops (sim loss or hardware discard/OOB counters, not probe
  timeouts).
- Beyond the papers: `snc_mesh_failure`, `overloaded_rnic_pcie`,
  `rnic_pcie_undersized`, `rnic_lossy_class_discards`, `gpu_mr_registration_slow`,
  `path_latency_abnormal`, `pcie_link_errors` (with `--pcie-interval`; see
  [Passive PCIe link monitoring](#passive-pcie-link-monitoring)), and `unknown`
  when no cause explains the abnormal paths.

### PCIe and RNIC configuration

RNIC slow start (#9) and Tx window (#10) are diagnosed only under `--sim`. Both
cap every affinitive path of one RNIC equally, which is the same bandwidth
pattern as an RNIC PCIe failure. Only the RNIC's device configuration tells
them apart, and there is no vendor-neutral way to read that configuration on a
live host.

A live RNIC whose affinitive paths are all abnormal is therefore reported as
`rnic_pcie_failure` with confidence `high` only when there is PCIe evidence.
Both of these must hold:

- The link trained below the lower of its device and upstream port maxima
  (whichever of the two is readable, since every affinitive path already shows
  the symptom).
- What it negotiated no longer carries the line rate.

A busy run's equal-throttle fallback uses the same test. A link that cannot
carry the line rate but trained at its maximum is not down-trained. It is the
advisory `rnic_pcie_undersized`, never `high`.

When the negotiated link is healthy, unread, at its maximum, or below the line
rate with both maxima unread, the verdict is `medium`. The evidence says which
case applies and that an RNIC-wide throttle was not ruled out. Check the RNIC's
slow-start and Tx-window settings before replacing hardware. A busy run reports
nothing in those cases.

### Overload

An overloaded UPI/memory diagnosis needs an abnormal link first. Bus
utilization at or above `--util-high` only explains why a link that tomography
already isolated as abnormal is slow. A busy but healthy memory channel or
inter-socket bus is no cause, and an abnormal one below the threshold is a
failure.

### Flapping

Memory-channel, inter-socket-bus and package-mesh flapping (§4.3) needs the
link `gray` in `--flap-window` consecutive loopback tests. It is reported only
while the current run still sees the link `gray`.

- A run that tests the link without graying it (a normal or abnormal path
  reaches it) resets the streak, even when the link ends up `uncertain`.
- A run that tests nothing through the link, such as a busy run whose reduced
  probe set leaves it out, keeps the streak without adding to it.

The streak lives in the engine, so it spans runs of the `hostping` daemon. A
one-shot run (`hostpingctl diagnose`, `hostping --once`) starts from zero.
`--state-dir DIR` (daemon only, opt-in) keeps the streaks and the idle-run
cadence in `DIR/state.json` across a daemon restart within the same boot and
topology, when the last run ended at most `--flap-window` × `--idle-interval`
ago. See [Stopping, upgrading and rolling back](operations.md#stopping-upgrading-and-rolling-back).

### Slow verbs

ToN'24 §VI-C: slow verbs. Each loopback probe times the verbs it calls before
measuring. It reports them per path in the JSON `verb_ns` object
(nanoseconds), next to the path's `endpoint_kind`:

- `gpu_alloc`: device lookup and allocation of the GPU buffer. GPU endpoints
  only.
- `mr_reg`: memory registration, summed over the probe's MRs (one on the GPU
  buffer, or two on host buffers).
- `qp_setup`: creating both loopback QPs and bringing them to RTS, retries
  over candidate GIDs included.
- `mem_warmup`: not a verb but the `--mem-warmup` fill that ran before a
  memory path was measured. Present only when the flag is set.

A failing GPU can still move data at full rate once registered, so neither
latency nor bandwidth shows slow registration. `gpu_mr_registration_slow`
does.

Each GPU's `mr_reg` is summarised by the lower median of its readings over the
RNICs that probed it: the middle value, or the lower of the two middle values
for an even count. It is compared against the median of the other GPUs'
values on the host, and only when at least three other GPUs have a timing to
compare against. The GPU crosses when it is at least 4× that median and at
least 1 ms above it. A ratio alone would turn µs-scale jitter into findings.

A GPU gets one reading per RNIC that probes it, so on hosts with few RNICs per
GPU it has few readings. Healthy GPUs occasionally take tens of times longer
on a single registration, and the lower median moves only when more than half
of a GPU's readings are slow.

The cause is reported only when the same GPU crosses in 2 consecutive idle
runs. An idle run that judges the GPU without crossing resets its streak. A
run that does not judge it (busy mode, too few siblings, no reading) keeps the
streak without adding to it. The evidence gives the lower median, its sample
count and the number of consecutive idle runs. Like the gray streaks, the
streak lives in the daemon's engine, is rolled back with a discarded idle run,
and is kept by `--state-dir`. A one-shot run never reports it. Confidence is
`medium` when the GPU was slow from every one of at least two RNICs, and `low`
otherwise.

The cause is judged on idle runs only. Under load a registration competes with
the workload for the GPU and its driver, so single registrations on a
saturated but healthy host take several times the idle median. Busy mode's
reduced probe set leaves each GPU a single reading with no median to absorb
that. `verb_ns` and `hostping.verb.duration` (unless `--metrics-verb-durations=false`)
are still reported in every mode.
The diagnosis is advisory. It never changes a path or link status, so
Algorithm 1 is unaffected.

### Latency increase

NSDI'23 §3.2 / §4.1.1: latency increase. `path_latency_abnormal` reports idle
paths whose `latency_status` is `abnormal` while nothing else explains them. A
path whose bandwidth is `abnormal` belongs to the bandwidth causes, and a GPU
path covered by `acs_enabled` / `ats_disabled` already has its GPUDirect
detour named.

The paths are grouped so one problem is one finding: every judged path of a
distance (typically a `LAT` set below what the host measures), else every
judged path to one endpoint, else per RNIC. A path the paired latency recheck
cleared counts as normal there.

When a path is named depends on what it was judged against:

- Against its siblings, a path is named only once it read `abnormal` in 3
  consecutive idle runs. It is named on the third of them, about two idle
  intervals after the first run that sees it. This count is its
  `latency_streak`, and the evidence says `3 consecutive idle runs`. A run
  whose recheck cap left the path out holds the streak and names nothing. In a
  one-shot run the path is named when its recheck confirmed it
  (`one-shot run`).
- Against your `LAT`, it is named on the first run.

Confidence is `medium` when every path in the finding was judged against your
`LAT`, and `low` when any rests on the sibling median. The diagnosis is
advisory like `gpu_mr_registration_slow`. No hop is isolated, and path and
link statuses are unchanged.

### RNIC and fabric

RNIC connectivity failure, intermittent timeout and ToR switch anomaly follow
ToN'24 §IV-C-2. Each mutual pair gets a timeout ratio, `1 − recv/sent`. The
ratio is 1 when the QP never connected. A pair that reports no probes sent has
no ratio and is skipped. Each RNIC is judged over all of its pairs:

| Code | Confidence | When |
| --- | --- | --- |
| `rnic_connectivity_failure` | high | The RNIC times out on every pair: it is down or misrouted (ToN #13). A dead pair between two RNICs that both reach someone else is reported on that pair, naming both. |
| `rnic_intermittent_timeout` | high | The RNIC's mean ratio exceeds `--timeout-th` (default 0.1) without being total, as with sudden timeouts from a flapping RNIC (ToN #15/#16). The mean is over its pairs that answered at least one probe, leaving out pairs with a down peer. A peer whose only timeouts are with a worse RNIC is not flagged. Two RNICs with only each other to probe are both named. |
| `tor_switch_anomaly` | medium | Every RNIC that has a pair times out on every pair, over at least two same-rail pairs. One shared component explains that better than as many independent RNIC failures, so the RNICs are not blamed one by one. |
| `rnic_cross_rail_unreachable` | medium / low | `--mutual-scope=host` only; see below. |

Under `--mutual-scope=host` the pairs that cross rails are judged separately,
because whether two rails route to each other is a property of the fabric that
the host cannot see. A cross-rail failure on its own never makes an RNIC down
or satisfies the ToR rule. An RNIC is down only when it has a same-rail pair
and every one of its pairs times out. A cross-rail pair that answers proves
both its RNICs are up.

A partially answered cross-rail pair does route, so it takes part in the
intermittent rule. It does so at `medium` when all of the RNIC's lossy pairs
cross rails. Pairs that time out completely across rails are grouped by
reachability: RNICs linked by a chain of pairs that answered form one group.
They are reported as `rnic_cross_rail_unreachable`:

| Pattern | Confidence | Reading |
| --- | --- | --- |
| Some cross-rail pairs answer, and a group of RNICs reaches no RNIC outside it | medium | The group is cut off from the rest of the host, for example RNICs cabled to the wrong switch ports and left on an isolated subnet (ToN #14). Every group but the largest is named. When the largest is tied, every group is. A dead RNIC without a same-rail pair looks the same. |
| One cross-rail pair times out while both RNICs reach others | medium | The route between those two subnets. |
| No cross-rail pair answers at all | low | The rails do not reach each other, uniformly. Isolated rails look like this by design, and so does a ToR or fabric routing fault, so it is one note naming every RNIC involved. |

## Drift against the host's own history

Every verdict above compares one run with a threshold that is 20% wide
(`--abnormal-th`) and was measured once: a Fig.4 default, or a calibrated
floor shared by a hardware class. Hardware also degrades below that
threshold. A GPU or RNIC that runs hotter than it used to throttles earlier,
a link's signal margin decays into retries, and a firmware, driver or kernel
update costs a few percent. A path that has lost 8% reads `normal` on every
run.

`--drift-tracking` (daemon only, opt-in, needs `--state-dir`) keeps each
path's idle readings over months and compares the path with itself. It
changes no path status, link status or cause. The daemon reports what it
finds in a section of its own, described under
[How drift is reported](#how-drift-is-reported).

It is opt-in for two reasons. Its thresholds have been exercised on the
simulator and on synthetic series only, not on RDMA hardware. It also adds
eight series per path.

### What enters the history

Only a confirmed idle-trigger run of the daemon feeds the history. These do
not:

- a run the idle hold discarded ([Triggers](#triggers)), whose readings were
  taken on a host that turned busy;
- a busy-mode run, which has no idle readings;
- an idle-mode run that a mutual-probe alarm started. `--idle-gate-command`
  does not gate it, so it can land in a pause of a scheduler job, which is
  the case the gate exists for;
- a one-shot run (`hostpingctl diagnose`, `hostping --once`,
  `hostpingctl calibrate`);
- a run during which a CPU package was loaded
  ([CPU load](#cpu-load-on-an-idle-host)). Load on a package slows the paths
  through it without making them `abnormal`.

Within a run, a path contributes a reading only when the run judged it
clean. Left out are:

- a path that is `abnormal` on bandwidth, or whose `latency_status` is
  `abnormal`. A fault must not become the reference, and the existing
  diagnoses already report it;
- a path that carries `bw_recheck`. The reading the history would store is
  the sweep's, which its own paired re-read either overruled or confirmed as
  a fault;
- a path whose latency the recheck or the locality check cleared
  (`recheck_cleared`, `locality_shift`), or that is `cpu_busy`. The sweep
  reading was high for the time or the NUMA node it was taken in;
- a path that is `uncertain` with `host_shift`, `cpu_busy`, `rnic_busy` or
  `no_path`. A path that is `uncertain` with `non_affinitive`,
  `below_ceiling` or `no_ceiling` is kept. It met its baseline, and the
  reason only says that a baseline alone does not prove it healthy
  ([Baselines](#baselines)). Its reading is as good as that of a `normal`
  path, and a path that sits `below_ceiling` is one whose level is worth
  following;
- a path with no bandwidth, p50 or p99 reading, or with one outside 1 to
  10^18 (bit/s, ns), which no probe reads.

A reading is three signals taken by one probe: the bandwidth, and the
small-message latency p50 and p99. A path that stops giving clean readings
keeps its reference and becomes unknown.

A reading depends on the probe settings it was taken with. `--small-msg` is
the message the latency is the latency of, `--large-msg` and `--small-msg`
together give the bandwidth (Eq.1), `--iters` is the number of samples the
p50 and p99 are drawn from, and `--mem-warmup` changes what a memory path
reads. A reference taken with other settings is not a reference for today's
readings. The history therefore records these settings per path (the warm-up
for memory paths only), and a path whose settings differ from the recorded
ones starts a new history, with one log line. Comparing across the change
would report every path as drifted hardware on the day an operator changed a
flag, and the findings would never clear. No other flag changes what a clean
reading measures.

The history so far is not dropped when the settings change. It is set aside
with the path, and the path takes it up again when the settings are changed
back. A changed flag is more often a slip in a configuration file, or a
change that is rolled back, than a decision, and dropping at once made one
run with `--iters 256` cost months of history, with nothing kept and no way
back. The history set aside is dropped once the new settings have been in
use on 7 days with a run, the time the new history takes to form its own
reference. One history is set aside per path: a third set of settings lets
the oldest go. The same grace covers a build that changes a default or the
way the settings are recorded, which would otherwise start every path of
every host over at once, with no way back on a rollback.

### Daily values

The history does not keep runs. It keeps one value per signal per UTC day:
the median of that day's readings.

A day is the unit because the number of runs says nothing about elapsed
time. An idle host adds 288 runs a day at the default `--idle-interval`, and
a host that is idle for an hour a week adds a dozen. Consecutive runs are
also not independent: a memory subsystem that sits in a slower state stays
there for minutes ([Bandwidth recheck](#bandwidth-recheck)). A daily median
gives every day one vote and removes the time of day.

A day keeps at most 16 readings. When it holds 16, every other one is
dropped and from then on every second reading is kept, then every fourth,
and so on. The kept readings stay evenly spread over the day, and their
median is an order statistic of real readings. A streaming estimate would
need tuning and is not exact for a day with five runs.

A path keeps its last 30 daily values, whatever their dates. A day counts
once it is over, so the verdict of a path changes at most once a day.

The window is counted in daily values and not in calendar days, and nothing
leaves it for its age. A window of 30 calendar days would be emptied by one
run under a clock that reads a month ahead ([Clock](#clock)), and a host that
was off for a month would come back without the days its next verdict is
compared with. Whether old days may still be judged is a separate rule: only
days within the last 14 calendar days count as recent
([Drift verdict](#drift-verdict)).

### Reference

A path's reference is the median of its first 7 daily values, per signal.
It is formed once and then kept.

- It is the path's own level, not a baseline. A baseline is one value per
  distance class, and a calibrated one is a floor for a hardware class
  ([Calibration](#calibration)). Healthy paths of one class differ by several
  percent, so no class value can show that one path lost 5%.
- It does not move. A reference that followed the recent weeks would follow
  a slow drift and never see it. Against a fixed one, a decay of 5% over six
  months is reported when it has added up to 5%.
- It needs 7 days with a clean reading. They need not follow each other: a
  host that is idle on one day a week forms its reference in seven weeks.
- A changed `--baseline-file` does not reset it. A fleet file is edited for
  reasons that have nothing to do with a host, such as a section for another
  hardware class, and a reset costs at least ten days in which nothing can be
  judged.
- A kernel, firmware or hostping update does not reset it. A regression
  after an update is one of the things tracking is there to show. The update
  is recorded instead ([Software changes](#software-changes)).
- A change of the probe settings does reset it, for the paths the setting
  applies to ([What enters the history](#what-enters-the-history)).
- A path that reads better than its reference is `stable`, with a negative
  change. The reference is not raised. A rule that raised it would turn one
  unusually good week into a drift finding for the weeks after it.

A path is identified by what it physically is: the PCI address of its RNIC,
the PCI address of its GPU or the ID of its memory node together with the
number of memory nodes, and its distance. RNIC and endpoint IDs are positions
in the sorted device lists, so excluding or adding one device renumbers the
others, and a history keyed by ID would continue under another path. A device
at another PCI address, a path whose distance changed, and every memory path
after sub-NUMA clustering is turned on or off start a new history. GPU paths
keep theirs across such a change, because they are the same hardware.

What tracking cannot see:

- A host that was already degraded when tracking began. Its reference is the
  degraded level. The distance baselines are the only check on it.
- A device replaced by the same model at the same PCI address. Its paths
  continue the old history, and a replacement that reads lower is reported
  as a step on the day of the replacement. Reset the history after such a
  replacement ([operations](operations.md#tracking-slow-drift)).

The history of a path the topology no longer has is kept in case the device
comes back (a GPU that fell off the bus, an RNIC excluded for a while). It is
dropped once the daemon has observed idle runs on more than 90 days without
the path. Days are counted by runs, not by the calendar, for the reason the
window is: one run under a clock that reads ahead is one day.

### Drift verdict

Each path has a `drift` status after every tracked run:

- `unknown`, with one of these reasons:
  - `collecting_reference`: fewer than 7 daily values so far.
  - `few_recent_days`: fewer than 3 daily values after the reference within
    the last 14 calendar days. The tracking is young, the host was off or
    busy, or the path keeps being left out.
  - `clock_behind`: see [Clock](#clock).
  - `not_tracked`: the history holds 2048 paths and all of them are in the
    topology.
  - `history_blocked`: see [History file](#history-file).
- `stable`: every signal reads within the threshold of its reference.
- `drifted`: at least one signal does not.

Unknown is never "no drift". The earliest verdict comes with the run of the
11th day: 7 days of reference, 3 recent days, and the day they are judged
on.

The recent level of a signal is the median of the last 7 daily values that
lie after the reference and within the last 14 calendar days. Its change is
how far it lies on the worse side of the reference, as a fraction of the
reference: lower for bandwidth, higher for the latencies. A signal becomes
drifted when its change reaches its threshold, the larger of:

- `--drift-th` (default 0.05, between 0.01 and 0.5), and
- three times the scatter of the path's daily values, as a fraction of the
  reference ([Scatter](#scatter)).

It stops being drifted when both of these hold:

- its change is back inside half the threshold, and
- at most one of its recent days still reads worse than the reference by
  the whole threshold.

The first is on the median of the recent days and the second on the days
themselves, and each is there for a reason:

- Half the threshold, because a path that sits near the threshold must not
  change its verdict with every day's noise. A path that hovers between
  half the threshold and the threshold keeps the verdict it had.
- The single days, because a device that is degraded on some days and fine
  on others has a recent median that jumps between its two levels as the
  share of bad days in the week changes. A rule on the median alone would
  report the path and take the report back again and again while the device
  is as degraded as before. Two bad days among the recent seven keep the
  verdict.
- The single days by the whole threshold and not by half of it, because
  noise must be able to leave. A healthy path that was reported for a low
  estimate of its scatter has, once the estimate is right, single days at
  half the threshold all the time: half the threshold is one and a half
  times its scatter. Counted by half, such verdicts last a median of 14 to
  19 days instead of 6 to 7, and the longest 43 to 76 days instead of 18 to
  29 ([On synthetic series](#on-synthetic-series)).

The threshold is computed from the path's window with every run, for a
drifted signal as for any other. An earlier form froze it at the value it
had when the signal drifted, so that a degradation could not raise it by its
own movement, and let it rise only by scatter seen on the better side of the
reference. That kept false verdicts for months, and some for good. A false
verdict comes from a reference week that happened to be good, and such a
path has no days on the better side of its reference. And the threshold that
was frozen was often taken from a window of 10 to 20 values, which is too
few to know a path's scatter by. What keeps a degradation from raising its
own threshold is now in how the scatter is read ([Scatter](#scatter)), and
does not depend on the reference.

The verdict before a gap is remembered through the gap, but a path without
3 recent days is `unknown`, not what it was.

Medians do the outlier handling. One bad run does not move its day, and
three bad days in seven do not move the recent level or the reference.

The threshold in force is reported, because the rule above cannot be read
off `--drift-th` alone. Every judged path has it per signal
(`hostping.path.drift.threshold_ratio`), and every finding has it together
with the number of recent days that read worse by it (`threshold`,
`worse_days`, `recent_days`). A change above `--drift-th` that is not
reported is a path whose threshold is higher, and a finding whose change is
below its threshold is a signal that has not left yet.

When a signal stops being drifted, the log says which of two things
happened. It `recovered` when its change is back below half the threshold it
drifted at, which is kept in the history for this. Otherwise it `is no
longer counted as drifted`, with the threshold now in force: `--drift-th`
was raised, or the path has shown that it scatters. The path has not moved
back in that case, and the log must not say that it has.

### Scatter

The scatter guards against a threshold that lies inside a path's own noise.
It is an estimate of the standard deviation of the path's daily values
around their level, read from the window once the window holds 8 values.

It starts from the day-to-day scatter: the mean absolute difference between
consecutive daily values, without the largest fifth of the differences,
divided by 0.790 (the value of that mean for independent normal values with
a standard deviation of 1). Differences of neighbours see neither a slow
trend, whose share of one difference is small, nor a step, which is one
large difference and is among those left out. The estimate can therefore be
taken from the very days that drift. The mean of the differences is used
and not their median, because it varies less from one window to the next:
an estimate that comes out too small now and then is what reports noise as
drift.

Noise moves a path to both sides of its level. Degradation moves it between
two levels. A device that is degraded on some days and fine on others moves
as much from day to day as a noisy path does. That movement is the
degradation, and counting it as scatter is what let a path that read 15% low
on two days out of three raise its own threshold past 15% and be reported as
recovered. The day-to-day scatter therefore counts only as far as the path's
own days bear it out: up to a few times the larger of two estimates of the
scatter that the days themselves show.

- Against the reference: how far the path's best days (the 10th percentile
  of the window, counted from the better end) lie on the better side of the
  reference, divided by 1.2816, the distance of that percentile from the
  mean of a normal distribution in standard deviations. It is 0 when the
  best days are no better than the reference. This is what shows a path
  that swings around its reference between two levels.
- Among the days at one end of the window: how far the best days lie from
  the good days (the 25th percentile), and how far the worst days (the 90th
  percentile) lie from the bad days (the 75th), each divided by 0.6071, the
  distance between those two percentiles of a normal distribution. The
  smaller of the two counts. A path that only scatters has its days spread
  out at both ends. A path with a healthy and a degraded level has days
  that sit together at one end at least, whatever the share of its degraded
  days: with fewer healthy days than a quarter, the worse end is the tight
  one. Degraded days of varying depth do not hide healthy days that sit
  together, because the better end is then the tight one. This estimate
  does not depend on the reference. A reference is a median of 7 values and
  lies off the path's true level by a share of the scatter, and where it
  lies on the better side, the first estimate sees no scatter at all.

In a young window the good days are the 7th best value instead, and the bad
days the 7th worst, with the distance between percentiles to match, until
the window holds 25 values and the quarter reaches that far. A quantile
between the best two or three of 10 values is too rough to hold a threshold
up, and the first verdicts of a path would report noise. Seven is the
number of reference days: while they are in the window, and were healthy,
the 7th best value is a healthy one, so a degradation that begins right
after the reference is still told from scatter.

How far the day-to-day scatter may exceed what the days show is 4 times for
a signal that is not drifted and 3 times for one that is. The estimate
among the days of one end is rough: for 30 normal values it comes out below
a third of their true scatter in 6% of the windows, and below a quarter in
2%. With 3 times for both, a healthy path can be reported whenever the
estimate comes out below a third, and the drifted path-days of healthy
paths are 1.1 to 1.7 times those of 4 and 3
([On synthetic series](#on-synthetic-series)). With 4 times for both, a
degradation on some days is let go more easily on a path whose healthy days
scatter: with healthy days that scatter by 1% and a path that reads 15% low
on 55% of its days, the path is `drifted` on 75% of the days instead of
84%. So it takes more to be reported than to stay reported.

The scatter of the 7 reference values is not used. The first form of this
rule took the larger of it and the window's, so that a path which reads at
two levels from day to day was not reported when the lower level took over.
Seven values make a rough estimate, and one that never expired: two days
that read 10% low among the seven raised the threshold of the path to about
12% for good, and nothing showed it.

What these choices cost:

- A path that read at a lower level on a minority of its reference days and
  reads there on most days now is reported, at a threshold of `--drift-th`.
  Seven reference days cannot tell a path with two healthy levels
  ([operations](operations.md#hosts-with-dynamic-uncore-or-memory-power-management))
  from a device that is degraded on some days, and the tracker takes the
  pattern for the second. The first form took it for the first, which hid
  a throttling device. Where the two levels are healthy, the finding stays
  until the lower level is rare again; raise `--drift-th` above the distance
  between the levels there. A synthetic path that reads at two levels 8%
  apart, each on half of its days, is `drifted` on 27% of its days. A path
  that swings to both sides of its reference is not affected, once its
  window shows the swing: one that reads 6% low and 6% high in turn after a
  quiet reference week can be reported with its first verdict, on two low
  days out of three, and is taken back the day after.
- A device that is degraded on a minority of days is reported in the weeks
  in which its bad days are the majority of the recent seven, and the
  report is taken back in a week with one bad day or none. On synthetic
  paths that read 15% low on 30% of their days, a path is `drifted` on 32%
  of the days and its verdict is taken back 2.5 times in four months. At
  55% of the days it is `drifted` on 90% of the days and taken back 1.4
  times, and at 75% on all of them and taken back 0.1 times. Under the
  first form the path at 55% was `drifted` on 31% of the days, and was
  logged as recovered 5.2 times.
- A degradation on some days is told from scatter by the healthy days that
  sit together. The more they scatter themselves, the larger it has to be:
  about 12 times their scatter to be reported, and 9 times to stay
  reported. A path that reads 15% low on 55% of its days is `drifted` on
  90% of the days when its healthy days scatter by 0.5%, and on 84% when
  they scatter by 1%. With healthy days that scatter by 2%, a loss of 15%
  on a share of days that grows to 70% is `drifted` on 58% of the days once
  the share has grown, and its verdict is taken back 1.4 times in 80 days.
  With the threshold frozen it stayed reported on 78% of them: this is what
  not freezing the threshold costs. A second series, measured apart from
  the one above, puts the loss on 65% of the days from the start. The share
  of days on which the path is `drifted`, by the loss and by the scatter of
  the healthy days (0.5%, 1%, 2%, 3%): a loss of 15% gives 97%, 94%, 48%
  and 18%; a loss of 10% gives 97%, 71%, 16% and 5%; a loss of 8% gives
  95%, 49%, 8% and 2%. From a scatter of 2% on, this is about what the
  first form gave (48%, 25% and 13% at 2%). A loss that stays is not
  affected: with a scatter of 2%, a step of 8% is `drifted` on every day.
  And a degradation without levels, a
  loss that is different every day and spread evenly from none to much, has
  no days that sit together: it reads as a noisy path, and is reported only
  when its median passes three times its day-to-day scatter.
- Low days among the 7 reference days hold the first verdicts up while the
  window is young, because the 7th best value is then not a healthy one. A
  lasting loss of 8% right after a reference week with two days 10% low is
  reported on day 17 instead of day 11. They do not hold anything up once
  the window has grown past them.
- A host whose level differs by weekday can form its reference on the
  better days and be reported on the others. On synthetic hosts that read
  6% higher at weekends, none of 300 is reported when every day is read, or
  when every day is read during the reference and only weekdays later. When
  most of the 7 reference days are weekend days and only weekdays are read
  later, 83 of 300 are. The first form reported none of them,
  because the scatter of the reference covered the weekday level.

The factor of three on the scatter is on the scatter of single days, not on
that of the two medians being compared, which is about two thirds of it. The
threshold is therefore about 4.5 standard deviations of the comparison.

### Shape

A drifted signal carries the shape of its change inside the window of 30
daily values.
The shape separates the causes the operator looks for:

- `step`: the best single step through the window accounts for at least two
  thirds of the change, and fits the window better than a straight line
  does. The step is the split of the window, with at least 3 days on each
  side, that leaves the least total absolute deviation from the medians of
  its two sides. The line is the Theil–Sen fit (the median slope between
  every two days), and "better" compares the total absolute deviation left
  by each. `step_on` is the first day at the new level. A step points at one
  event: an update, a replaced or reseated part.
- `gradual`: not a step, and the Mann–Kendall trend test over the daily
  values rejects "no trend" at the one-sided 1% level. This is aging or a
  slow thermal rise.
- `sustained`: neither. The signal reads worse than its reference throughout
  the window. The change is older than the window, or too slow to resolve in
  30 days.
- `unknown`: the window holds fewer than 8 daily values.

The step is fitted over whole sides and not over a few days around the
split. With a few days, day-to-day scatter of the size the noise guard
admits would produce a step of that size somewhere in the window. The
comparison with a line is what keeps a decline that began inside the window
from reading as a step in its middle: its best step carries well over half
of the change, but a line describes it better.

### On synthetic series

No hardware series exists yet to set these constants by. The tests hold
them to synthetic ones instead (`internal/drift/noise_test.go`): a level, a
decay or a step, one reading a day, with independent normal scatter of the
daily values. The same generator over 1000 paths each gives:

| Series | Scatter 0.5% | 1% | 2% | 3% | 5% |
| --- | --- | --- | --- | --- | --- |
| Level only, one year: paths ever `drifted` | 0 | 0 | 1 | 4 | 10 |
| Decay of 0.3% a day: paths found within 40 days | 1000 | 1000 | 996 | 822 | |
| Decay: day of the decay it is found on (median of those found) | 21 | 21 | 24 | 31 | |
| Decay, 40 days in: findings read `gradual` | 100% | 100% | 99% | 93% | |
| Decay, 25 days in (the window still holds days before it): `gradual` | 100% | 97% | 73% | 65% | |
| Step of 8%: paths found within 30 days | 1000 | 1000 | 990 | 691 | |
| Step of 8%: days until it is found (median) | 4 | 4 | 5 | 10 | |

A healthy path that is reported matters by how long it stays reported, not
only by whether it ever is. Healthy paths with noise only, 2000 of each kind
over one year, under the three forms the rule has had: the first (the
scatter as it came, a verdict let go on the median alone), the second (the
threshold frozen when the signal drifted, a verdict let go on single days),
and this one.

| Healthy paths, noise only | First | Frozen | Now |
| --- | --- | --- | --- |
| All three signals scatter by 2%: paths ever `drifted` | 8 | 14 | 9 |
| Drifted path-days | 57 | 627 | 80 |
| Days a verdict lasts, median and longest | 6, 18 | 26, 176 | 6, 18 |
| Bandwidth and p50 scatter by 1%, p99 by 5%: paths ever `drifted` | 18 | 34 | 15 |
| Drifted path-days | 170 | 1538 | 185 |
| Days a verdict lasts, median and longest | 6, 35 | 24, 185 | 7, 24 |
| p99 scatters log-normally by 5%: paths ever `drifted` | 32 | 35 | 24 |
| Drifted path-days | 190 | 1932 | 223 |
| Days a verdict lasts, median and longest | 4, 29 | 23, 355 | 7, 29 |
| 200 hosts of 40 paths, p99 log-normal by 3%, 5%, 10%: host-days with a path reported | 0.6%, 0.8%, 0.9% | 5.2%, 7.2%, 7.7% | 0.85%, 1.0%, 1.0% |

Under the frozen threshold 5 of the 2000 paths of the last kind were still
`drifted` when the year ended; now none is, in any of the three. The same
three kinds, 500 paths each, are a test
(`TestNoiseVerdictsEndAndDegradationStays`), together with a path that reads
15% low on two days out of three, which the first form reported and took
back, and which this one reports six days after it begins and keeps
reported.

Read with care:

- The first table scatters the bandwidth only. A path has three signals,
  and each can be the one that is reported. With all three scattering by
  1%, 2% and 3%, 0, 6 and 28 of 1000 paths are reported within a year.
- A path whose daily medians scatter by 3% cannot show a step of 8%
  reliably, because the threshold is then about 9%. That is the price of
  the noise guard, and the `change_ratio` series still shows the level.
- A young decay under a scatter of 2% or more reads as `step` in a quarter
  of the cases and more. The shape of a finding is evidence, not a verdict.
- Scatter that is skewed to the worse side, as a tail latency is, is spread
  out less at its better end than normal scatter of the same size, and the
  better end is then the one that counts ([Scatter](#scatter)). With a
  log-normal p99 whose logarithm scatters by 0.05, 0.1, 0.2 and 0.3, 9, 9,
  9 and 12 of 1000 paths are reported within a year.
- Scatter that is not independent from day to day is not noise to this
  rule. A level that wanders by ±2% over a quarter (a sine with a period of
  90 days, a random phase and a scatter of 0.5%) is not reported. One that
  wanders by ±3% is reported on 283 of 1000 paths within a year, for 10% of
  the days, and one that wanders by ±4% on 433, for 18% of the days: the
  paths whose reference week fell near the top of the wander, in the weeks
  near its bottom. Tracking cannot tell such a wander from a drift that
  reverses: both are a path that reads worse than in its reference week.
  Where healthy paths wander like that, raise `--drift-th`.

### Temperature

A finding says what the temperature of the path's devices did between the
reference days and the recent days. A path that slowed while a device on it
runs hotter is consistent with thermal throttling, which reverses when the
temperature does. One that slowed at a steady temperature is not explained
that way.

The monitor read no temperature before this. The tracker reads only sensors
that belong to a device on the path, found by the device's own PCI address:

- the hwmon devices registered under the PCI function
  (`/sys/bus/pci/devices/<BDF>/hwmon/hwmon*/temp*_input`). An RNIC driver
  that exposes its sensors puts them there, and so does the DRM driver of an
  AMD GPU. Reading them needs no privilege.
- `nvidia-smi --query-gpu=pci.bus_id,temperature.gpu`, for a GPU without a
  hwmon device. The NVIDIA driver registers none. This is one more bounded
  `nvidia-smi` run per idle run, keyed by PCI address like the utilization
  query.

A device with several sensors (an RNIC's ASIC and its plugged modules) is
represented by the hottest. A reading outside −50 to 200 °C is a missing or
faulted sensor and is dropped. Board, CPU and DIMM sensors are not read,
because nothing in sysfs says which path's hop they sit on. A memory
endpoint therefore has no temperature, and for a memory path only the RNIC
is compared.

The temperatures are read once, when an idle-trigger run ends, while the
devices are as warm as the probes left them. They go through the same daily
medians as the readings. A finding's `temperature.status` is:

- `rose`: a device reads at least 5 °C hotter in the recent days than in the
  reference days.
- `steady`: every device of the path that can have a sensor (the RNIC, and a
  GPU endpoint) was read on both sides, and none rose.
- `unknown`, with `<device>: no_sensor`, `no_reference_reading` or
  `no_recent_reading`: a device was not read on one side. A device that was
  not read is never taken as steady.

`devices` lists the two temperatures of every device that was compared.

This is a correlation and is reported as one. hostping does not conclude
"thermal throttling" from it. The 5 °C step is a fixed constant, far above
the 1 °C resolution of the sensors, and has not been validated on hardware.
Under `--sim` there is no sensor and the status is always `unknown`.

### Software changes

With each tracked run the daemon reads the kernel release
(`/proc/sys/kernel/osrelease`) and each RNIC's firmware version (`fw_ver` of
its verbs device), and knows its own build (version and commit). A value
that differs from the stored one is recorded with the day it was first seen.
A value that cannot be read is not a change, and neither is a build that
cannot name itself (a development build without a version and a commit).

The hostping build is recorded because another build may read the same
hardware differently: a changed probe, another default. Unlike a change of
the probe settings it does not start a new history. Most upgrades change
nothing about the readings, and a regression that comes with one should be
seen against the reference from before it.

The history keeps the last 4 changes of each component: of the kernel, of
hostping, and of each RNIC's firmware. A single list of the last 16, as an
earlier form had, lets two firmware updates of a host with eight RNICs push
out the kernel change that a finding is about.

A report names the changes once, for the whole drift section: those recorded
since the oldest reference behind one of its findings began, so that a
`step` can be matched against the update that came with it. Firmware changes
of several RNICs from one version to another on one day are one entry with
the number of RNICs. Naming them in every finding made a report with 32
findings 63 kB. A section carries the 16 newest entries and counts the rest
in `software_changes_omitted`. A report without a finding names none. GPU
driver versions and RNIC driver versions are not read.

### Clock

Days are counted by the wall clock, which can be wrong. A host can boot with
a reset RTC and read years behind until time synchronization corrects it, or
read ahead for the same reason, and the daemon is not ordered after time
synchronization. The history must come through both without an operator.

- A clock that reads ahead for a run or two leaves readings dated in the
  future. They cost nothing while the clock is wrong: the window is counted
  in daily values and stale paths by days with a run, so nothing ages out
  ([Daily values](#daily-values)). The paths are `unknown` with
  `few_recent_days`, because the days before the jump are more than 14
  calendar days back, and a log line names the jump. Once the clock is
  corrected, it reads earlier than the newest day of the history.
- A clock that reads earlier than what the history holds: one of the two is
  wrong, and a single run cannot tell which. What happens depends on what
  is dated after the clock.
- Only unfinished days, the readings of days that were never closed: they
  are dropped at once, with one log line, and tracking goes on in the same
  run. A day that is not over cannot be continued under an earlier date,
  and it holds one day's readings at most. This is what a run or two under
  a clock that read ahead leave behind. It is also what a run under a clock
  that reads a few hours behind, across midnight, costs: the readings of
  the day so far. The log line says what the clock reads now and blames
  neither side.
- Finished days: they are a history, and may well be right. Nothing is
  recorded under the clock, nothing is dropped, and every path is `unknown`
  with `clock_behind`. Recording would put today's readings before days
  that already exist. When the clock is past the history again, tracking
  goes on as if nothing had happened. An earlier form dropped at once
  whatever was dated after the clock and spanned fewer than 2 days, as
  taken under a clock that had read ahead. One run under a clock that read
  two days behind, on the day after a reference was completed, then cost
  every path its reference.
- A clock that stays behind finished days for 2 days is taken to be right
  after all, and the history ahead of it to have been recorded under a
  wrong clock. The daily values dated after it are dropped, and a path
  whose reference reaches past it starts over. One log line says how much
  went. The day the clock was first seen behind is kept in the history
  file, so the 2 days do not start over with every restart of the daemon.
- A clock that steps back onto a day that is already closed adds nothing to
  that day.

What is dropped is only readings dated after the clock. The reference and
the daily values from before the wrong dates are kept, so one run under a
wrong clock does not cost a host the weeks it took to form them.

A software change that is dated after the clock is kept, and dated the day
of the clock. It was recorded with a run whose readings go, but it is a
fact about the host, seen no later than now. Dropping it with the readings
would lose it for good: the stored version is already the new one, so the
change would never be seen again, and a step after a kernel update whose
first run came before time synchronization would be reported without the
update. A reboot is when both happen. The day a verdict began is moved the
same way.

A host that is powered off for weeks looks like a clock that jumped ahead,
and is handled the same way: its paths are judged again, against the
reference and the window from before, once 3 days have been read.

### History file

The history is `DIR/drift.json`, next to the daemon's `DIR/state.json` and
separate from it. The state file holds a few runs of evidence about one boot
and one topology, and the daemon discards it whole after a reboot, a topology
change or `--flap-window` × `--idle-interval` without a run. A history of
months must survive all three. A build without drift tracking also rewrites
the state file without fields it does not know, so a rollback would erase a
history kept inside it. Such a build never touches `drift.json`.

The file has its own schema version, 1. Any change to it, an added field
included, takes a new version. At start the daemon reads it as follows:

- No file: a new history starts.
- A newer version than the build knows: the file is left exactly as it is,
  and every path reports `history_blocked` until the build is upgraded or
  the file is removed. Rewriting it would lose what the newer build kept, on
  a downgrade that may be rolled forward again. A file that cannot be read
  is treated the same way.
- Anything else the build cannot use (truncated, corrupt, written by
  something else, a value outside what the tracker writes, such as a
  bandwidth or latency outside 1 to 10^18): the file is
  renamed to `drift.json.rejected`, replacing an earlier one, one log line
  says why, and a new history starts. A damaged file never heals, so leaving
  tracking off would need an operator on every such host. Keeping one
  set-aside file means repeated damage cannot fill the directory.

The parser rejects unknown fields and checks every bound the tracker relies
on, and a fuzz target holds it to that. A file larger than 64 MiB is not
read. The bounds on a value are those of a reading: at least 1 (bit/s, ns)
and at most 10^18. A positive value below that, which only a hand edit or a
damaged file can hold, would make the change against it infinite, and JSON
cannot carry that number: the report of every idle run would fail to encode.
The fuzz target also encodes the report section of every history it accepts.
As a second guard, a drift section that cannot be encoded is left out of the
report, with a log line, so that the rest of the report is still written.

The history is bounded:

- per path, the probe settings, the reference, at most 30 daily values, at
  most 16 readings of the current day and the verdict memory: about
  3.5 kB with the whole numbers hostping reads (bit/s, ns), and below 8 kB
  whatever the numbers. A path that has a history set aside after a change
  of probe settings holds two of them. A full history of 2048 such paths,
  with every software change it can hold, is below 36 MB, inside the 64 MiB
  the daemon reads;
- at most 2048 paths. When the history is full, the path the topology has
  lacked for the most days makes room. A path of the topology is never
  dropped for one. A topology with more paths than that leaves the rest
  `not_tracked`;
- at most 4 software changes per component.

The file is replaced atomically, as the state file is. Within a day it is
written at most every 30 minutes, since only the readings of the current day
change. It is written at once when a day rolls over, a verdict changes or a
software change is seen, and on shutdown. A daemon that is killed loses at
most 30 minutes of the current day's readings. A temporary file that a
killed daemon left behind is removed by the next write.

### How drift is reported

A drift finding is not a cause, and `causes` never names one.

- `causes` explains the abnormal paths of one run. A drifted path is within
  its baseline in that run.
- `hostping.diagnosis.count` counts causes per run, and the bundled alerts
  count runs within 30 minutes. A drift verdict is a state that lasts weeks.
  As a cause it would be counted 288 times a day on an idle host, and never
  reach two runs in 30 minutes on a host that is idle once a day.
- A report with no cause still means no intra-host bottleneck was found.

It is reported through:

- the report's `drift` section, on every tracked run: the number of paths
  that are `stable`, `drifted` and `unknown`, the unknown paths per reason,
  one finding per drifted signal with its change, its threshold, both
  levels, their dates, the shape and the temperature evidence, and the
  software changes since the oldest reference
  ([metrics.md](metrics.md#drift-section)). A report carries the 32 largest
  findings and counts the rest in `findings_omitted`, so an update that
  moves every path does not add a finding per path to every report. Such a
  section is about 16 kB;
- `hostping.path.drift.status_code`, `hostping.path.drift.reason_code`,
  `hostping.path.drift.change_ratio` and
  `hostping.path.drift.threshold_ratio`, which exist only with
  `--drift-tracking`;
- one log line when a signal drifts and one when it stops being drifted;
- the `HostpingPathDrift` alert, at severity `info`. It counts the last
  state of each path within 2 hours, so that a daemon restart, after which
  the gauges are absent until the next idle run, neither resolves it nor
  fires it a second time.

Reports of other runs carry no `drift` section. Exit codes, existing causes
and existing alerts are the same with and without the flag.

## Mutual probe

### Mutual probe transports and schedule

By default every engine run (and every one-shot `diagnose`) probes each pair
in a burst of `--mutual-iters` (64) round trips. Each round trip is allowed
`--mutual-timeout` (500 ms) for its reply. `--mutual-transport` selects the
transport:

- `rc` (default): the RC SEND ping-pong this probe has always used, known to
  work on RDMA hardware. Its limitation is the transport's retransmission
  (`retry_cnt = 7`, about half a second before the QP gives up). An isolated
  lost probe is retransmitted and never reaches the timeout ratio. A partial
  ratio appears only after an outage long enough to exhaust the retries, when
  the QP errors out and the remaining probes go unanswered. Sustained total
  loss is detected, but most of the short flaps that §IV-A-2 catches are not.
  See [RC bursts that fail](#rc-bursts-that-fail).
- `ud`: a UD request/reply, alternating which side sends the request. This is
  what the paper's timeout ratio needs, but it has not yet been exercised on
  RDMA hardware. A bug in it (queue key, address handle or GID choice, GRH
  offset) would read as every probe timing out, giving false
  `rnic_connectivity_failure` / `tor_switch_anomaly` causes on every host.
  `rc` stays the default until `ud` has been validated.

Once validated, the recommended setting is ToN'24's:
`--mutual-transport ud --mutual-interval 100ms --mutual-timeout 500ms --mutual-window 20s`.

An RC QP retransmits a lost packet for about half a second before it gives
up, so an isolated loss never reaches the ratio. Once its retries run out, the
QP is in the error state and every later probe on it fails. A UD probe has
neither behaviour. One lost packet is one timeout, and the QP keeps working.

Each UD probe carries its sequence number in the immediate data, so a reply
that arrives after its probe timed out is recognised as stale and never
credited to a later probe. Receive buffers are re-posted as soon as they
complete. An endpoint whose QP does report an error is reset (its queued
completions drained) before it is used again.

#### RC bursts that fail

Each RC work request carries its probe's number, so a completion that arrives
after its probe timed out is never credited to a later probe. A timeout alone
does not end the burst, because RC may still be retransmitting.

A completion error does end it. The QP is then in the error state and cannot
answer again. The round trips not run count as sent and unanswered, so the
timeout ratio is the same as if each had been waited for. The report's `mutual`
entry names the error in `error`, for example
`Wc: src send: transport retry counter exceeded (12)`. `src` and `dst` are the
entry's RNICs. For a pair that could not be connected at all, `error` is the
reason the live probe gave.

An error that an RNIC raises about its own work request, such as
`local protection error`, or a verbs call that fails says nothing about the
path. It ends the burst too, and only the round trips run before it count. If
none was answered, the pair has no `mutual` entry. It is then named in the log
with every other pair whose probe failed on this host, once per change:
`hostping: mutual pairs skipped count=1 reason="probe failed: LocalWc: dst recv: local protection error (4)" pairs=rnic0-rnic1`.

#### Scheduled probing

`--mutual-interval D` (default `0`, off) makes the daemon probe the way
ToN'24 §IV-A-2 does instead. It requires `--mutual-transport=ud`. With `rc`
the retransmission would hide the isolated losses the schedule is there to
count, so the combination is refused at startup instead of being silently
switched to `ud`. The recommended values are the paper's:
`--mutual-interval 100ms --mutual-timeout 500ms --mutual-window 20s` (the last
two are already the defaults).

Every RNIC then sends a 1-byte UD request to one random peer (drawn from the
`--mutual-scope` pairs) every `D`. A probe with no reply within
`--mutual-timeout` is a timeout. Each pair keeps the probes either side sent to
the other over the last `--mutual-window`, so its timeout ratio is
`1 − recv/sent` over about `2 × window / interval / peers` probes.

Once a first window has filled, the engine's runs take their mutual rows from
it, with cross-rail pairs marked as for the burst. The window is exported
every `--metric-interval`, so `hostping.mutual.timeout_ratio` follows the
probe and not the engine's run schedule.

When a full window shows a pair above `--timeout-th`, the monitor starts an
engine run with trigger `mutual_timeout`, in idle or busy mode as the host is.
The pair must have at least ten probes, unless it cannot be addressed at all.
Such a run starts at most once per window and never inside `--busy-cooldown`.

The schedule is opt-in for the same reason `ud` is: the UD transport has not
yet been exercised on RDMA hardware. If it were on by default, any transport
bug would read as lost probes on every host. The result would be a continuous
stream of false `rnic_intermittent_timeout` causes and of
`mutual_timeout`-triggered engine runs.

With the schedule on, the overhead is one request and one reply of a 1-byte
payload per RNIC per interval, roughly 100 bytes on the wire each. That is on
the order of a few kbit/s per RNIC at 100 ms, many orders of magnitude below
`Thplow`. The schedule cannot raise PFC pauses, and it keeps its receive
buffers posted, so it produces no out-of-buffer drops. The monitor therefore
needs no re-baselining for it, and the loop keeps running while the engine
probes. It uses its own UD QPs, separate from the loopback probe's RC QPs, so
the two never share queue state.

The loop busy-polls for at most 1 ms after each round, then sleeps on the
completion channel. A healthy intra-host round trip is microseconds, and
polling keeps its RTT exact. A reply that arrives only after that carries the
wake-up latency too. An RNIC whose endpoint cannot be opened (no device or
RoCEv2 GID) is left out of the pairs instead of being counted as timing out,
and is retried every 30 s. If no endpoint opens, the daemon logs it and keeps
the burst.

### Rail-optimized hosts and `--mutual-scope`

The mutual-probe diagnoses need a mutual measurement. Under the default
`--mutual-scope=rail`, two RNICs are paired only when they share an IPv4
subnet or a typed GID rail, or, with `--mutual-infiniband`, an InfiniBand
subnet prefix. A rail-optimized host has one subnet per rail, so every RNIC
sits alone on its own subnet. Such a host has no qualifying pair: no
`hostping.mutual.*` series is exported and none of those diagnoses can fire.
That is the topology, not a broken probe, so the engine says so once per
fabric set (keys elided here; the real line lists every one):

```
hostping: mutual probe has no RNIC pairs (scope=rail rnics=8 fabrics=[… 8 distinct keys …]); pairing needs a shared IPv4 subnet or typed GID rail (--mutual-scope=host pairs across rails that route to each other), so RNIC connectivity and packet drop diagnoses are unavailable
```

The IPv4 subnet is the address and prefix length configured on the netdev
that backs the RoCEv2 GID, read when the topology is discovered. A /24 keeps
the key form `v4:a.b.c.0`. Any other prefix length is spelled
`v4:<network>/<len>`, for example `v4:10.0.0.64/26`.

Two RNICs in one /24 but on different /26s are therefore on different rails.
They reach each other only through a gateway, so rail scope does not pair
them. Paired, they would time out on every run and report a false
`tor_switch_anomaly`. A prefix wider than /24 is one L2 subnet too, so
`v4:10.0.0.0/16` pairs every RNIC in it. A /32 pairs nothing in rail scope. If
the prefix cannot be read (no such interface, or the GID's address is not on
it), discovery logs it once for that RNIC and falls back to the /24.

One key per RNIC is that rail-optimized layout. A single `"unknown"` key
instead means no RoCEv2 GID (or, on InfiniBand, no ACTIVE port with a LID)
was found. That is a different problem, and no scope works around it; see the
Live mutual probe row of [Implementation by path](#implementation-by-path).

Probing across rails does not measure a different kind of path than probing
within one. A same-rail pair also leaves the host through the RNIC and turns
around at the switch. ToN'24's RNIC-to-RNIC probing goes through the ToR on
the assumption that every RNIC of the host hangs off the same ToR.

`--mutual-scope=host` pairs every RNIC of the host on that assumption. This
restores the ToN diagnoses on a rail-optimized host. It also brings back a
case that rail scope excludes by construction there: an RNIC cabled to the
wrong switch port that ends up on an isolated subnet (ToN #14). Where such an
RNIC keeps an address in its peers' subnet, it is still paired in rail scope
and already reported as unreachable.

Host scope only makes sense when all rails route to each other through the
ToR or the fabric. On a fabric whose rails are isolated by design, every
cross-rail pair times out, which is the low-confidence note under
[RNIC and fabric](#rnic-and-fabric). An expected-reachability matrix per rail
pair, to tell designed isolation from a fault, is not implemented. The
loopback diagnoses are unaffected by either scope.

## Bus utilization

NSDI'23 §4.1.2 / ToN'24 §IV-A-3 read bus utilization to tell an overloaded hop
from a failed one. Each source is optional. A hop that no source reads is
unknown:

- it is absent from the report's `utilization`,
- it writes no `hostping.bus.utilization` sample,
- it shows as `util=unknown` in evidence, and
- it is never taken as overloaded.

Unknown is never reported as 0. A link that was read on an earlier run and is
unknown now keeps its last gauge sample, as OpenTelemetry gauges do. The
report of the current run is authoritative.

| Hop | Live source | Notes |
| --- | --- | --- |
| RNIC PCIe (`pcie.<rnic>`) | max(rx, tx) port byte rate from the counters the monitor already polls, ÷ the hop's capacity | A **lower bound**. It misses loopback the RNIC turns around without reaching the port (hostping's probes, a workload's intra-host RDMA), PCIe protocol overhead (TLP headers, work-request/completion DMA, doorbells), other PCI functions on the same physical link (a second port of the card), and bursts shorter than `--metric-interval`. It errs toward missing an overload, not inventing one. No vendor counter replaces it. The RNIC driver exposes no PCIe byte counter in sysfs or `ethtool -S`, only the percentage of time PCIe was stalled, which stayed at 0 while loopback paths were degraded by host contention. Its PCIe performance register, read with root through the vendor's register tool, counted no data during a known ~50 GB/s loopback. |
| GPU PCIe (`pcie.<gpu>`) | `nvidia-smi dmon -s t -c 1` (NVML PCIe rx/tx, MB/s), max(rx, tx) ÷ the hop's capacity | Covers every transfer on the GPU's link, but NVML samples it over a short window, so it is a snapshot. Refreshed at most every `--gpu-util-interval`. NVIDIA only. |
| Memory (`mem.N`) | Opt-in: `--uncore-util` reads the Intel uncore IMC PMUs through `perf_event_open`, (reads + writes) bytes over the poll interval ÷ the operator's `--mem-channel-capacity` | See [Memory utilization](#memory-utilization). Unknown without both flags, on AMD, without perf access, and under sub-NUMA clustering when the start-up mapping of IMCs to NUMA nodes is not clear. |
| Inter-socket bus (`upi.A-B`) | Opt-in: `--uncore-util` reads the Intel uncore UPI PMUs, the data sent in the busier direction over the poll interval ÷ the operator's `--upi-capacity` | See [Inter-socket utilization](#inter-socket-utilization). Unknown without both flags, on AMD (xGMI), without perf access, and on a processor whose UPI flit size hostping has not measured, unless `--upi-bytes-per-flit` gives it. An abnormal link with unknown utilization is reported as a failure. |
| Package mesh (`mesh.A-B`, sub-NUMA clustering) | none | Always unknown, in `--sim` too. Its capacity is unknown as well (`capacity_bps` 0, `capacity_assumed`). An abnormal link is `snc_mesh_failure`. |

The denominator is the hop's `capacity_bps`. For device PCIe hops it comes
from discovery (what the link can train to). Memory and inter-socket links
have no capacity in sysfs, so discovery fills a nominal constant and marks it
`capacity_assumed` (see `hostpingctl topology`). It does the same for a switch
hop and for a PCIe hop whose capability it could not read. An assumed hop gets
no utilization, because a rate divided by a guessed capacity could turn a busy
link into an overloaded one.

`--mem-channel-capacity` and `--upi-capacity` replace the constant with the
operator's number and clear `capacity_assumed`. Each takes `BW` for every link
of the kind or `LINK=BW` for one link. The flag is repeatable, and the
per-link value wins. Values are in bits (`400Gbps`, `400Gb/s`) or bytes
(`200GB/s`, `186GiB/s`). A bare `200GB` is rejected because only the case of
the `b` would tell bits from bytes. A link ID the topology does not have is an
error. The capacity also bounds that link's path ceiling, as any hop capacity
does.

- A `mem.N` link is one NUMA node's memory, so its capacity is the bandwidth
  of all channels behind that node, reads and writes together. That is
  channels × transfer rate × 8 B for DDR, or a measured peak.
- An `upi.A-B` link stands for every physical UPI link between the two
  packages, so its capacity is their combined data bandwidth in one direction.
  The links are full duplex. That is links × per-link data rate, or a measured
  peak.

Utilization describes the load that triggered the run, not the run itself.
The RNIC and memory rates are the counter delta of the poll that started the
run. The first poll after any run is re-baselined, so these rates never
contain hostping's own probe traffic. GPU PCIe is read right before the probes
start.

### Memory utilization

With `--uncore-util`, the agent opens the IMC CAS counters that the kernel
names under `/sys/bus/event_source/devices/uncore_imc_<n>/events`:
`cas_count_read` and `cas_count_write`, or their `_sch<k>` sub-channel
variants. It encodes them from the PMU's `format/` fields and converts counts
to bytes with the event's `.scale` and `.unit` (64 B per CAS).

On Granite Rapids each channel has two DDR5 sub-channels with separate CAS
events (`event=0x05` and `event=0x06`). A kernel that publishes only
`cas_count_read` / `cas_count_write` as `event=0x05` counts sub-channel 0
alone, so the agent also opens the `event=0x06` twin of each and sums both.

Each PMU's `cpumask` names one CPU per package or die. The counters of every
IMC box on that die are summed and given to the `mem.N` link of the die's one
NUMA node. Counters stay open across polls. Each poll reads them, and the
utilization handed to a run is the delta of the poll that triggered it. The
first poll after a run is a new baseline, so hostping's own loopback traffic
to DRAM is never read back as load. An interval in which a counter was
multiplexed off the PMU or failed to read leaves the die unknown for that run.

The reader starts with the agent. When it cannot start, it logs why and leaves
memory unknown. It never stops the agent. It needs:

- Linux, and an Intel CPU whose uncore driver exposes `uncore_imc_<n>`. AMD's
  data fabric / UMC PMUs are not read.
- `CAP_PERFMON` (or `CAP_SYS_ADMIN`) or `kernel.perf_event_paranoid <= 0`,
  because uncore events are system-wide.
- A `--mem-channel-capacity` for the link. Without it the link is not read.
- Under sub-NUMA clustering, a clear start-up mapping, described next.

Under sub-NUMA clustering a die holds several NUMA nodes, each served by its
own IMC boxes, and neither sysfs nor the box numbers say which. Measured on
Emerald Rapids and Granite Rapids, a node's boxes are neither contiguous nor
in the same order across generations. So when the reader starts, it writes and
reads back 1 GiB bound to each node of such a die in turn (`mbind`,
transparent huge pages, freed right after). It gives each box to the node
whose touch moved its CAS count at least four times more than any other
node's did.

The mapping is used only when every box falls to one node that way, every
node gets a box, and each node's boxes counted at least a quarter of the
touched bytes. Otherwise the die's `mem.N` links stay unknown and the start-up
log says why. Host traffic during the mapping lands on every node alike, so it
can make the mapping fail but cannot assign a box to the wrong node. The touch
costs a few hundred milliseconds per node, once.

### Inter-socket utilization

With `--uncore-util`, the agent also opens `UNC_UPI_TxL_FLITS.ALL_DATA` (the
data flits a link sends, `event=0x02,umask=0x0f`) on every
`/sys/bus/event_source/devices/uncore_upi_<n>` PMU. The kernel names no UPI
events, so the event is encoded from the PMU's `format/` fields. Each PMU's
`die<N>` files (`upi_M,die_E`) say which package a link reaches. The data each
package sends to another is summed over the links between them. A `upi.A-B`
link's utilization is the busier of its two directions ÷ `--upi-capacity`.
Polling, re-baselining after a run and multiplexing are handled as for
memory.

How many bytes one count carries cannot be read from the system. perf's
`upi_data_transmit_bw` metric and Intel PCM both assume 64/9 B (nine flits per
64-byte line). Measured against a known cross-socket read and non-temporal
write load, Sapphire Rapids (family 6, model 143) and Emerald Rapids (model
207) count twelve per 64-byte line. With 64/9 B their utilization would be
overstated by a third, and a busy bus would be reported as overloaded.
hostping therefore uses only ratios measured on the processor model, currently
those two at 64/12 B.

Granite Rapids is not measured. The kernels checked expose no UPI PMU for it,
so its links stay unknown. On another Intel model the link stays unknown and
the start-up log says so. An operator who has measured the ratio sets it with
`--upi-bytes-per-flit`. The ratio is the bytes moved by a known cross-socket
load ÷ the counts of `perf stat -a -e uncore_upi/event=0x2,umask=0xf/` over
the same interval. The reader needs:

- Linux, an Intel CPU whose uncore driver exposes `uncore_upi_<n>`, and the
  same perf access as memory. AMD's xGMI is not read.
- `--upi-capacity` for the link.
- On a host with more than two packages, a `die<N>` file for every link. The
  kernel leaves the file out for some links that do carry traffic, so a link
  without one is never taken as unwired. With two packages it can only reach
  the other one. With more, the traffic leaving its package cannot be
  attributed, and the links of that package stay unknown.

Under sub-NUMA clustering the inter-socket links are read as on any other
host, because they join packages and not NUMA nodes. The package mesh
(`mesh.A-B`) has no source.

## Simulation

`--sim` replaces discovery and the probes with the Fig.2 host of NSDI'23 and the paper's Eq. 1, and `--fault` injects the failures the papers describe. It needs no RNIC and also runs on macOS.

The mutual probe of the simulation runs `--mutual-iters` round trips. It loses the injected share of them, rounded down to whole probes: `drops` loses 5%, so 3 of 64 and none of fewer than 20. The scheduled mutual probe (`--mutual-interval`) loses each probe with that probability instead. With `--topology-file`, a link without `capacity_bps` has an unknown capacity and does not limit a path unless a fault slows it. The slowest of the other links, the RNIC's `line_rate_bps` and the baseline of the path's distance do. A path must have a bandwidth: `--sim` rejects a file in which no link of a path has a `capacity_bps` and its RNIC has no `line_rate_bps`.

```bash
# Healthy Fig.2 host
./bin/hostpingctl diagnose --sim

# NSDI Fig.8 / Fig.10 faults
./bin/hostpingctl diagnose --sim --fault rnic_pcie:rnic0
./bin/hostpingctl diagnose --sim --fault gpu_pcie:gpu0
./bin/hostpingctl diagnose --sim --fault mem:mem0
./bin/hostpingctl diagnose --sim --fault upi
./bin/hostpingctl diagnose --sim --fault rp:rp.0
./bin/hostpingctl diagnose --sim --fault acs
./bin/hostpingctl diagnose --sim --fault ats:rnic0
./bin/hostpingctl diagnose --sim --fault 'overload_upi;busy:rnic0,rnic2'
./bin/hostpingctl diagnose --sim --fault overload_mem:mem0

# RNIC slow start and Tx window: diagnosed only under --sim
./bin/hostpingctl diagnose --sim --fault slow_start:rnic0
./bin/hostpingctl diagnose --sim --fault tx_window:rnic0

# ToN'24 §VI-C: GPU memory registration far slower than its siblings'.
# One run shows it in verb_ns.mr_reg; the cause needs two consecutive idle
# runs, so it is reported by the daemon, not by a one-shot diagnose.
./bin/hostpingctl diagnose --sim --fault slow_mr:gpu3

# ToN'24 mutual probe faults
./bin/hostpingctl diagnose --sim --fault connect_fail:rnic0   # RNIC unreachable
./bin/hostpingctl diagnose --sim --fault flap:rnic1           # intermittent timeouts
./bin/hostpingctl diagnose --sim --fault tor                  # every RNIC times out
./bin/hostpingctl diagnose --sim --fault drops:rnic0          # packet drops
# rail-optimized Fig.2 (one rail per RNIC), probed across rails; rnic3 on an isolated subnet
./bin/hostpingctl diagnose --sim --topology fig2-rails --mutual-scope host --fault isolate:rnic3

# Fig.2 with sub-NUMA clustering (two NUMA nodes per package): a fault in the
# package mesh between NUMA nodes 0 and 1 is snc_mesh_failure, not upi_failure
./bin/hostpingctl diagnose --sim --topology fig2-snc --fault mesh:0-1
./bin/hostpingctl diagnose --sim --topology fig2-snc --fault upi

# NSDI'23 §3.2: a hop that adds 1 µs of latency but costs no bandwidth
./bin/hostpingctl diagnose --sim --fault lat:pcie.gpu3

# A GPU whose compute mode is not Default is skipped, not probed
./bin/hostpingctl diagnose --sim --fault compute_mode:gpu3   # or compute_mode:gpu3=Prohibited

# Passive PCIe monitoring (daemon only). gpu3's link counts 1000 link errors a
# minute against a budget of 16: a suspect after one minute, a passive report
# with pcie_link_errors after three, with no probe sent for it. The link keeps
# its bandwidth, so the idle runs find no bottleneck at it.
./bin/hostping --sim --pcie-interval 10s --fault aer:pcie.gpu3
./bin/hostping --sim --pcie-interval 10s --fault aer:pcie.gpu3=12   # within the budget: nothing
# A link that trained narrow. The simulated host is idle, so its first idle run
# reports it (high, with the bandwidth it measured) and no passive report
# repeats it. With the idle runs held off, as on a host that starts none, the
# passive report names it at medium from the second passive sample on.
./bin/hostping --sim --pcie-interval 10s --fault gpu_pcie:gpu3
./bin/hostping --sim --pcie-interval 10s --idle-gate-command /bin/false --fault gpu_pcie:gpu3

# Not a fault: cross_root paths across rp.0+rp.1 read at the same_switch level
# (a platform whose P2P route between some root-port pairs costs nothing)
./bin/hostpingctl calibrate --sim --fault fast_rp:rp.0,rp.1 --runs 3 --interval 0 --out fast.json
./bin/hostpingctl diagnose --sim --fault fast_rp:rp.0,rp.1 --baseline-file fast.json   # healthy
./bin/hostpingctl diagnose --sim --baseline-file fast.json   # fast route lost: those paths abnormal
```

## References

- Kefei Liu et al., [*Hostping: Diagnosing Intra-host Network Bottlenecks in RDMA Servers*](https://www.usenix.org/conference/nsdi23/presentation/liu-kefei), USENIX NSDI 2023.
- Kefei Liu et al., [*Diagnosing End-Host Network Bottlenecks in RDMA Servers*](https://doi.org/10.1109/TNET.2024.3416419), IEEE/ACM Transactions on Networking 32(5), 2024.
