# Changelog

All notable changes to this project are documented in this file. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project uses [Semantic Versioning](https://semver.org/). A release's section
becomes the notes of its GitHub Release (see
[docs/releasing.md](docs/releasing.md)).

## [Unreleased]

### Added

- Formal models in [specs/](specs/README.md), in Quint, of the two reports of
  an uncorrectable PCIe error, of the streaks across idle runs and restarts,
  and of the synchronization of a collective round. `make test-quint` checks
  them, and the Go tests replay executions of the first two against the daemon
  loop.
- A `mutual` entry of the report has an `error` field: why a live pair could
  not be connected, or what ended the RC mutual probe's burst early, for example
  `Wc: src send: transport retry counter exceeded (12)` (#96).
- The log names the RNIC pairs whose mutual probe failed on the host itself and
  the reason, once per change. They were left out of the report silently (#96).

### Changed

- A local completion error of the RC mutual probe, such as a protection error,
  or a failed verbs call no longer counts as lost probes. It could lead to a
  false `rnic_connectivity_failure`. Such a pair keeps the round trips measured
  before the error, or is left out of the report when none was answered. Its
  `hostping.mutual.*` gauges then keep their last values (#96).
- `--sim` runs in Go only. The Zig probe library no longer has a simulated
  mode, so a live probe cannot return a simulated reading. The `sim*` fields of
  `hostping_loopback_req` and `hostping_mutual_req`, `hostping_sim_latency_ns`
  and `hostping_sim_bandwidth_bps` are removed from the C ABI, and the
  remaining fields have moved (#80).
- `--sim --fault drops:…` loses 5% of the mutual probes for every
  `--mutual-iters`. It lost 3/64, rounded down again, for values other than 64:
  4 of 100, and none of 20. The scheduled mutual probe loses 5% as well, not
  3/64. Reports of a burst with the default are the same (#80).
- `--sim` rejects a `--topology-file` with a path that has no bandwidth: one
  on which no link has a `capacity_bps` and whose RNIC has no
  `line_rate_bps`. It reported 197 Gb/s for such a path (#80).
- `hostpingctl eq` computes in Go and prints `"via": "go"` (#80).

### Fixed

- An uncorrectable PCIe link error is now named by two reports also when a
  newer one on the same link replaces it before any report has named it. It was
  named only once, and not at all if a third one followed before a report. The
  packaged alert rules need a code in two reports. This could happen when the
  report of an idle run was discarded. The evidence of `pcie_link_errors` can
  now have more than one `previous uncorrectable window (…)`. As before, a
  passive report that cannot be written is not retried, and a restart forgets
  the errors that are still owed a report.
- The RC mutual probe no longer counts a completion that arrives after its
  probe timed out as a later probe's, which gave an RTT that was too short. It
  ends a burst at the first completion error instead of waiting out every
  remaining `--mutual-timeout` (up to 32 s per pair at the defaults), and it
  destroys its QPs before it releases their buffers (#96).
- `--sim` with a `--topology-file` finds a slow link also when another link of
  the path has no `capacity_bps`, such as the package mesh of a discovered
  host. One such link hid the capacities of all the others, so the path read at
  the RNIC's line rate and an injected fault was not found (#100).

## [0.4.0] - 2027-01-01

### Changed

- The probe library returns a separate code for each port failure:
  `HOSTPING_ERR_NO_LID`, `HOSTPING_ERR_PORT_NOT_ACTIVE`,
  `HOSTPING_ERR_PORT_UNUSABLE`, `HOSTPING_ERR_DEVICE_QUERY` and
  `HOSTPING_ERR_NO_ROUTE`. `HOSTPING_ERR_PORT` now means only that there is no
  active RoCEv2 GID. `hostping_loopback_res` has a new field, `round_fault`,
  for a `hostping_collective` failure that belongs to no path. The binaries no
  longer read the kind of a probe failure from the error text, which has not
  changed (#82).
- The Zig probe library is linked into `hostping` and `hostpingctl`, so they
  cannot run with probe code from another build. The tarball and packages no
  longer contain `libhostping_probe.so`, and both binaries now link
  `libibverbs.so.1` directly. A binary with a file capability no longer needs
  an `ldconfig` entry; see [Upgrades](docs/operations.md#stopping-upgrading-and-rolling-back)
  for removing an old one (#81).

### Fixed

- The `zig` label of `hostping.build.info` and the `zig probe` part of the
  version output show the version of the build. They were always `0.2.0`
  (#81).
- When `ibv_query_device` fails, the skip reason is now a probe error with the
  error number the call returned, for example `probe failed: Device: errno=5`
  (#84). It was `no active rocev2 gid: Device`, although no GID had been read.
  An unknown failure from the probe library is now a generic probe error, not
  a missing GID (#82).
- When a port or a GID cannot be read and no usable address is found, the skip
  reason is now a probe error that names the failed call, for example
  `probe failed: QueryPort: errno=5; ibv_query_port port 1` or
  `probe failed: QueryGid: errno=5; ibv_query_gid port 1 index 3`. It was
  `no active rocev2 gid: Gid`, or an InfiniBand port reason. An empty GID entry
  is still a normal reading, and a device with a usable port is probed as
  before (#83).

## [0.3.0] - 2026-12-23

### Added

- On a live host, `hostpingctl topology` lists [GPU interconnects and CXL
  memory](docs/design.md#gpu-interconnects-and-cxl-memory) where available.
  The optional `gpu_peers` and `cxl_memory` arrays and GPU
  `c2c_enabled` field describe NVLink and XGMI connections, CXL memory
  devices and C2C mode. Discovery omits uncertain GPU connections and
  uninitialized CXL partition sizes. `--topology-file` validates the new
  fields when present. Probes and diagnoses are unchanged. The new discovery
  sources have been tested with fixtures only.
- `hostpingctl diagnose --collective-stress` compares solo and synchronized
  multi-RNIC loopbacks on a drained host. The optional `collective` report
  section gives per-path and shared-link ratios. The new advisory code
  `collective_contention` flags asymmetric losses. Try
  `--sim --fault contention:pcie.rnic0` with the flag. The probe library
  adds `hostping_collective` to the C ABI. Install the CLI and library
  together.
- `hostping.collective.contention_timestamp` lets the bundled Prometheus
  rule distinguish one-shot stress reports with equal cause counts.
- `--pcie-replay` collects NVIDIA GPU PCIe replay increments and sample
  validity alongside `--pcie-interval` on live Linux daemons. Replay counts
  have no effect on diagnoses or probe scheduling (#70).

### Fixed

- Targeted PCIe probes use the current poll's findings. The new per-link
  `aer_valid` and `error_budget_valid` gauges distinguish lost AER readings
  and expired budgets from a quiet link (#69).
- `hostpingctl diagnose` and `once` reject unexpected positional arguments
  and `--fault` without `--sim`. Use `--collective-stress=false` or omit the
  flag to disable stress. The maintenance mode requires complete load
  samples and verifies peer WRITE completions throughout measurement.

## [0.2.7] - 2026-12-18

### Added

- `--drift-tracking` (daemon, opt-in, needs `--state-dir`): the daemon keeps
  each path's idle bandwidth and small-message latency (p50, p99) over months
  in `DIR/drift.json` and reports a path that reads worse than its own first
  week, while it is still within its baseline: hardware that ages or runs
  hotter, or a regression after an update. A path is `drifted` when
  the median of its last 7 idle days is `--drift-th` (new flag, default 0.05)
  worse than its reference, or three times its day-to-day scatter if that is
  more. The threshold is computed from the last 30 idle days with every run.
  Movement between a healthy and a degraded level does not count as
  scatter while the loss is large against the scatter of the healthy days
  (about 12 times it to be reported, 9 times to stay reported), so a device
  that is degraded on some days and fine on others does not raise its own
  threshold then. Where the healthy days scatter by 2% or more it does: a
  path that reads 15% low on two days in three is reported on about half of
  the days only. The path is `stable` again when that
  median is back inside half the threshold and at most one of those days
  still reads worse by the whole threshold. Until it has been
  read on 7 idle days and 3 more it is `unknown`, with the reason. A finding
  says whether the change is a `step` (with its date), `gradual` or
  `sustained`, what the temperature of the path's RNIC and GPU did between
  the two periods (`rose`, `steady`, or `unknown` with the reason), which
  threshold it is held against and how many of the recent days read worse.
  The section names the kernel, hostping and RNIC firmware changes seen
  since the reference. Only confirmed idle-trigger runs feed the history,
  and only paths the run judged clean. A change of `--small-msg`,
  `--large-msg`, `--iters` or, for memory paths, `--mem-warmup` starts the
  paths it applies to over, because readings taken with other probe settings
  are not comparable; the history so far is kept on 7 days with a run and
  taken up again if the flag is changed back. See
  [Drift against the host's own history](docs/design.md#drift-against-the-hosts-own-history)
  and [Tracking slow drift](docs/operations.md#tracking-slow-drift). The
  thresholds and the temperature readings have not been exercised on RDMA
  hardware.
- With `--drift-tracking`, the report of each confirmed idle-trigger run
  carries a `drift` section, and four series are exported:
  `hostping.path.drift.status_code`, `hostping.path.drift.reason_code`,
  `hostping.path.drift.change_ratio` and
  `hostping.path.drift.threshold_ratio`, the threshold each change is held
  against (8 series per path). A drift finding is not a cause: `causes`,
  path and link statuses, exit codes and the existing alerts are unchanged.
- `HostpingPathDrift` alert (severity `info`) and the
  `hostping:path_drift_status:count` recording rule in
  `contrib/prometheus/hostping-rules.yml`, with a runbook section. The alert
  holds the last state of each path for 2 hours, so a daemon restart neither
  resolves it nor fires it again.
- Device temperatures for the drift findings are read from the hwmon sensors
  under each RNIC's and GPU's PCI function and, for a GPU without one, from
  `nvidia-smi` (one more bounded run per idle run, only with
  `--drift-tracking`).
- Passive PCIe link monitoring, opt-in with `--pcie-interval D` (daemon only,
  off by default). Without sending a probe, the hardware monitor reads the
  negotiated link of every RNIC and GPU and the kernel's AER link-error
  counters (`aer_dev_correctable`, `aer_dev_nonfatal`, `aer_dev_fatal`) at
  both ends of the PCIe links the probes cross, every `D`:
  - A link that trained below its capability is reported between engine runs,
    by the existing `rnic_pcie_failure` / `gpu_pcie_failure` down-train rules
    and at their `medium` for config space alone, once it read the same on two
    samples. A host that stays loaded without PFC pauses or drops no longer
    has to go idle first.
  - New cause `pcie_link_errors`: across its last 30 one-minute windows an
    end of a link counted more correctable link errors (the largest of its
    rows Receiver Error, Bad TLP, Bad DLLP, REPLAY_NUM Rollover, Replay Timer
    Timeout) than a bit error ratio of `--pcie-ber` (default `1e-12`) allows
    at the link's negotiated speed and width, by more than three standard
    deviations of that allowance, in three windows in a row or at three
    separate times, and still so with the two largest bursts left out; or an
    end counted a Data Link Protocol Error or a Surprise Down. The budget is
    no sharp threshold: in a Gen4 x16 simulation (budget 15.36
    a minute) the monitor reported no findings at or below budget, a third of
    the time at 17 a minute and nearly always from 18. One burst of errors,
    or two, is a logged hint, not a cause. A link faster than 32 GT/s is
    judged for uncorrectable errors only. The cause stands while the windows
    hold more errors than the budget allows them. It is always `medium`,
    changes no path or link status and no other cause, and the packaged
    alerting rules ticket it without paging. A bottleneck the probes measure
    at the same link is reported next to it under its own code.
  - Each PCI function has its own rate history. A gap or reset preserves
    confirmed uncorrectable errors. When no end has a complete window,
    `pcie_links` omits `errors_per_minute`. Each new window with uncorrectable
    errors triggers a report, even during the preceding event's repeat
    interval. Denying an idle probe still allows passive reports.
  - These causes are written between runs as a report with `"trigger"` and
    `"mode"` `"passive"`, empty `paths` and `links`, at once and then once per
    `--idle-interval` while they stand, also while the monitor's polls fail
    (an RNIC that left the bus). An uncorrectable link error is a cause of
    its own, reported at once also on a link whose error rate already
    stands, and named by two reports even when its finding has ended before
    the second, so one error opens a ticket under the packaged rules at the
    default `--idle-interval`. A passive report counts in
    `hostping_diagnosis_count_total` and in no run or liveness series; one
    that cannot be written adds to
    `hostping_engine_run_failed_total{stage="report"}`.
  - New report field `pcie_links` (omitted when empty): the standing findings
    with the counters behind them. New metrics
    `hostping_pcie_link_errors_total{link,severity}` and
    `hostping_pcie_link_error_budget{link}`.
  - A counter is evidence only as a difference between two samples. The first
    sample, a counter that went down (the device was enumerated again) and a
    function that stopped reading are baselines or unknown, never zero, and
    the totals counted before the daemon started are never read.
- `--pcie-probe-interval D` (opt-in, needs `--pcie-interval`): on a host that
  is not idle, a PCIe link with a passive finding starts a busy-mode run with
  trigger `pcie_link` that sweeps only the RNICs whose probes cross that link
  (plus up to two unloaded RNICs as references for the bandwidth recheck), at
  most once per link and `D` and never inside `--busy-cooldown`. Such a run
  rewrites `hostping_link_status_code` and `hostping_link_abnormal_count` only
  for the links it tested, and leaves `hostping_endpoint_skipped` at the last
  full run's count.
- `--sim` fault `aer:<link>` (`aer:pcie.gpu3`, or `aer:pcie.gpu3=12` for a
  rate per minute): the AER counters of an RNIC or GPU link count link errors,
  for the daemon with `--pcie-interval`.

Not validated on hardware: the passive reading was developed against the
kernel's documented sysfs format and fixtures of it. AMD uncore and IOMMU
counters, which the same proposal asked for, are not read;
[docs/design.md](docs/design.md#what-is-not-read) says why.

### Changed

- `hostping.status_code.info` has 37 series instead of 28 on every host: the
  codes of the two new drift gauges are named there with and without
  `--drift-tracking`. The Fig.2 `--sim` host scrapes 620 `hostping_*` series
  instead of 611.

### Fixed

- A daemon that was killed while writing a file in `--state-dir` (a crash, a
  power loss) left a temporary file (`.state.json-*.tmp`) behind, and
  nothing removed it. The next write now removes the temporary files of the
  same file that are older than a minute.

## [0.2.6] - 2026-12-12

### Changed

- The binaries are built with Go 1.27.5, the 2026-12-08 security release,
  which fixes `encoding/json`, `encoding/json/v2`, `mime`, `mime/multipart`
  and `net/http`, and with Zig 0.17.1. Source builds need Go 1.27.5 and
  Zig 0.17.1 (see `mise.toml`).
- Update Go module dependencies: OpenTelemetry Go v1.48.0 (Prometheus
  exporter v0.70.0), `google.golang.org/grpc` v1.86.0, `golang.org/x/crypto`
  v0.61.0 and `golang.org/x/sys` v0.51.0. The development tools pinned in the
  `Makefile` move to golangci-lint v2.16.0, govulncheck v1.11.0, zizmor
  1.33.1 and gh-actions-lock v0.5.1.
- The README now starts with a simulated diagnosis. Installation and live
  checks are in the [operations guide](docs/operations.md), and the
  [design guide](docs/design.md) lists known limitations.

### Fixed

- The help of `--metrics-verb-durations`, `docs/metrics.md`,
  `docs/operations.md` and an earlier entry of this file named the slow
  memory registration diagnosis `gpu_slow_mr_reg`. Its cause code is
  `gpu_mr_registration_slow`, as before; only the texts change.

## [0.2.5] - 2026-11-11

### Changed

- The binaries are built with Go 1.27.4, the 2026-11-10 security release,
  which fixes an HTTP/1 server panic in `net/http` (CVE-2026-97054) and code
  execution at build time through cgo flags and directives (CVE-2026-97033
  to CVE-2026-97043). Source builds need Go 1.27.4 (see `mise.toml`).
- Update Go module dependencies.

### Fixed

- An RNIC byte or PFC pause-duration counter that is reset between two polls
  (a driver reload, counters cleared by hand) is no longer read as a wrap, a
  delta of nearly 2^32 or 2^64 that made the RNIC busy, discarded a held
  idle-mode run or started a PFC run. As for drop counters, a decrease is a
  wrap only from the upper half of the 32- or 64-bit range. A reset leaves
  that poll's throughput or pause ratio unknown: the RNIC is neither idle nor
  busy on it, so the host is not idle, and the gauge is not written. The new
  reading is the next baseline.
- `/metrics` no longer fails as a whole (HTTP 500 for every series), and an
  OTLP export no longer fails, when an RDMA device or netdev name is not
  valid UTF-8, which the kernel allows. `hostping_rnic_info` and
  `hostping_topology_node_info` export such a name with each invalid byte
  sequence replaced by U+FFFD; UTF-8 names are unchanged.
- An `nvidia-smi` or `ethtool` call that leaves a child process holding its
  output open (a wrapper script, say) no longer holds the poll loop past the
  call's timeout: the output is read for at most one more second after the
  command was killed or exited.
- A negative `--timeout` or `--mutual-timeout` no longer wraps around to a
  probe timeout of about 49.7 days: it means the default, as a
  sub-millisecond one already did. One longer than 49.7 days is capped there.
- A `--baseline`, `--baseline-file`, `--mem-channel-capacity` or
  `--upi-capacity` value of 2^64 or more is rejected as out of range; one
  that rounds to 2^64 was read as 2^63.
- An `nvidia-smi dmon` PCIe throughput that reads as `NaN` or `Inf` is
  unreadable (the GPU's PCIe link stays unknown) instead of becoming a `NaN`
  or infinite utilization.
- A sysfs CPU list naming more than 2^20 CPUs is rejected as malformed
  instead of being expanded without bound; one ending at the largest integer
  never finished.

## [0.2.4] - 2026-11-05

### Changed

- Split the analyzer's timeout, cross-rail, root-port, overlap and
  down-train rules, the monitor's SNC counter mapping and the Zig UD sweep
  into smaller steps, with tests that pin their causes, evidence and order.
  Diagnoses are unchanged.

## [0.2.3] - 2026-11-04

### Security

- `/etc/default/hostping`, where an OTLP bearer token can be set, is now
  installed with mode 0600, and the package's post-install script removes
  group and other access from an existing copy.
- UD mutual probe (`--mutual-transport=ud`): an endpoint now accepts only
  datagrams sent by the session's own QPs (a request from the QP its tag
  names, a reply to the endpoint its tag names), so a forged reply cannot
  hide a failure and a forged request is not answered. The Q_Key is random
  per process instead of fixed, and the probe sequence starts at a random
  value.
- UD mutual probe: a receive completed in error (such as an oversized
  datagram) no longer resets the QP unless the QP itself has failed, so one
  bad datagram cannot discard the probes in flight, and one wait handles a
  bounded number of completions per endpoint, so a request flood cannot keep
  it from returning.

## [0.2.2] - 2026-11-03

### Changed

- Update Go module dependencies (Go 1.27.3).

## [0.2.1] - 2026-10-22

### Added

- `--drop-ignore-rnic` names RNICs (RNIC ID, IB device name or PCI address,
  matched in canonical form)
  whose drop counters start no busy-mode run and are not reported as
  `rnic_packet_drops`, such as a storage NIC that drops under its clients'
  load. They are still probed, paired and exported, and their drops still
  count as load. A name that matches no RNIC fails start-up.
- `--lossless-priorities` lists the 802.1p priorities PFC protects. A
  per-priority drop counter (`rx_prio0_buf_discard`, `rx_prio0_discards`) on
  any other priority starts no busy-mode run and is reported as the new
  advisory `rnic_lossy_class_discards` at `low` confidence, routed to
  `HostpingAdvisoryDiagnosis` (info) by the shipped rules. Without the flag
  every priority counts, as before.

### Changed

- The `rnic_packet_drops` evidence names each counter that moved, for example
  `rnic9 discard/OOB delta=120 (rx_prio3_discards=120)`. The ConnectX port
  aggregate `rx_discards_phy`, the sum of `rx_prioN_discards`, is counted
  only for what those counters do not account for, so the delta no longer
  counts such a discard twice. `hostping_rnic_drop_delta` still sums every
  drop counter.
- Each drop counter is differenced on its own. A decrease is a wrap only from
  the upper half of the counter's range; any other decrease is a reset and
  becomes the new baseline. A poll on which a drop counter appears or
  vanishes leaves the drops unread for that poll, so the host is not idle on
  it, instead of reading as a wrap. Where per-priority counters exist, the
  part of `rx_discards_phy` they do not explain counts only once it has held
  for two polls, so the driver reading the two apart cannot raise a drop.

## [0.2.0] - 2026-10-21

### Changed

- The binaries are built with Go 1.27.3, which carries the `crypto/x509`
  fix for GO-2026-6809 (CVE-2026-111943) that the metrics listener's TLS
  path reaches. Source builds need Go 1.27.3 (see `mise.toml`).
- `--iters` now rejects 0 and values above 512 when the flags are parsed
  (`0 out of range [1, 512]`). Before, the help text said "at most 512" but
  the probe silently ran 8 iterations for 0 and 512 for anything larger.
- `--small-msg` must be at least 1 byte, like `--large-msg`; a 0-byte WRITE
  measures nothing.
- The `hostping.mutual.rtt`, `hostping.mutual.loss_ratio` and
  `hostping.mutual.timeout_ratio` descriptions (the Prometheus `HELP` lines)
  no longer say "same-rail": with `--mutual-scope=host` every RNIC pair is
  measured. Names, units and values are unchanged.
- The RNIC port whose counters the monitor reads is now the port discovery
  keys the device on: the first `ACTIVE` port by number, whatever its
  number. Before, the monitor tried only ports 1 to 4 and fell back to port
  1, so an RNIC whose active port is 5 or higher had its pauses, drops and
  throughput read from a down port. RNICs with ports 1 to 4 are unaffected.

### Fixed

- GPU utilization, compute mode, `nvidia-smi dmon` PCIe throughput and the
  DRM `gpu_busy_percent` fallback now match GPUs on the full PCI address,
  domain included. Two GPUs at the same `bus:dev.fn` in different PCI
  domains were read as one GPU, the later line of `nvidia-smi` winning.
- A report's `elapsed_ns` is taken from the same clock reading as the
  elapsed time it is derived from; the two differed by a few microseconds.
- The uncore lines logged at start (`hostping: uncore: <link> stays unknown:
  …` and the sub-NUMA clustering lines) come out in a fixed order instead
  of map order.
- A `--sim` daemon whose mutual probe is scheduled (`--mutual-interval`)
  stops as soon as it is asked to, instead of sleeping out the simulated
  probe interval first.

## [0.1.7] - 2026-10-20

### Changed

- `--idle-gate-command` now tells a denial from a gate that could not decide.
  Exit 1 still skips the idle run as `reason="denied"`. Any other non-zero
  exit (2 or higher, including a shell's 126/127) also skips it but counts as
  `reason="error"`, so `HostpingIdleGateFailing` fires. Before, every non-zero
  exit counted as `denied`. A gate whose scheduler query failed fast, such as
  the Slurm example with slurmctld unreachable, then read as a host held by a
  job: no alert fired, `HostpingNoSuccessfulRun` was suppressed, and idle
  diagnosis stopped silently. The Slurm example in
  [Keeping idle runs out of scheduler jobs](docs/operations.md#keeping-idle-runs-out-of-scheduler-jobs)
  now exits 2 when `hostname` or `squeue` fails. A gate that denies with a
  status other than 1 must switch to exit 1, or it alerts.

### Fixed

- An `--idle-gate-command` that exits in time but leaves a background child
  holding its stderr open no longer counts as `reason="timeout"` when
  `--idle-gate-timeout` passes while the daemon waits up to 1s for that
  stderr to close. Its own exit status decides: 1 is `denied` and any other
  non-zero status is `error`. Before, such a gate that denied or failed after
  running for more than `--idle-gate-timeout` minus 1s (4s with the default)
  read as a hung gate. A gate the timeout killed still counts as `timeout`.

## [0.1.6] - 2026-10-19

### Added

- `--idle-gate-command PATH` and `--idle-gate-timeout` (default `5s`, at most
  `20s`): the daemon runs `PATH` right before each idle-trigger run and skips
  the run unless it exits 0, so a site can keep the idle full mesh out of a
  scheduler job's allocation. The utilization-based idle verdict cannot tell a
  job's quiet stretch from a free host. A non-zero exit, a timeout or an exec
  failure skips the attempt until the next `--idle-interval`. Busy-mode and
  mutual-alarm runs, `hostpingctl diagnose` and `calibrate` are not gated.
  Skips count in `hostping_engine_idle_gate_skipped_total{reason}` (`denied`,
  `timeout`, `error`). `HostpingNoSuccessfulRun` now leaves out gate-skipped
  hosts, and the new `HostpingIdleGateFailing` alert fires on `timeout` and
  `error`. See
  [Keeping idle runs out of scheduler jobs](docs/operations.md#keeping-idle-runs-out-of-scheduler-jobs).

## [0.1.5] - 2026-10-16

### Added

- `--latency-floor` (default `500ns`, at most `10us`): the least excess over
  the sibling median a path's small-message latency must show, on top of
  `--abnormal-th`, to be latency-abnormal against its siblings. The sweep, the
  paired recheck and the locality check all apply it. Raise it on a platform
  whose healthy paths move by more than 500 ns between runs, where
  `latency_status` otherwise flags a different healthy path every few runs.
- `hostping.path.latency_streak` (`hostping_path_latency_streak{rnic,endpoint}`):
  each path's `latency_streak`, the consecutive idle runs that read its latency
  `abnormal` against its siblings. `hostping_path_latency_status_code` is per
  run, so one healthy path reading high in a single run flips it; a dashboard
  or alert can require `hostping_path_latency_streak >= 3`, the persistence
  the daemon needs before it names a cause. One series per path: a Fig.2 sim
  host gains 40, from 571 to 611. See
  [Latency streak](docs/operations.md#latency-streak).

## [0.1.4] - 2026-10-13

### Added

- `hostping.topology.node.info` and `hostping.topology.edge.info`
  (`hostping_topology_node_info`, `hostping_topology_edge_info`): the host's
  intra-host topology as a graph, for Grafana's Node Graph panel. A node is a
  CPU package, a NUMA node under sub-NUMA clustering, a memory node, a root
  port, a PCIe switch, an RNIC or a GPU; an edge is one link, directed from
  the CPU side to the device side, whose `link` attribute joins
  `hostping_link_status_code` and `hostping_bus_utilization`. Cascaded
  switches hang off the switch above them, following the sysfs parent chain.
  Both are fixed at start-up and exported from the first scrape, with `--sim`
  and `--topology-file` too. A Fig.2 sim host gains 47 series (24 nodes, 23
  edges), from 524 to 571. See
  [Topology graph](docs/operations.md#topology-graph).
- Topology links carry `upstream`, the switch or root port a PCIe device or
  switch hop hangs off (`hostpingctl topology`, the topology file).

## [0.1.3] - 2026-10-13

### Changed

- The README is reduced to an overview, install and usage. The reference
  material it held moved to `docs/design.md` (measurement, classification,
  diagnoses, mutual probe, bus utilization, simulated faults),
  `docs/metrics.md` (metrics and reports) and `docs/building.md`. The
  tarball and packages ship `design.md`, `metrics.md` and `runbook.md` next to
  `operations.md`.

### Added

- `--metrics-verb-durations` (default `true`): `false` stops exporting
  `hostping.verb.duration` (`hostping_verb_duration_microseconds`), which is
  3 of the 10 series of a GPU path and 2 of the 9 of a memory path, the
  largest per-path share on a host with many RNICs. A Fig.2 sim host drops
  from 524 to 412 `hostping_*` series. The probes still time the verbs; the
  report's `verb_ns` and the `gpu_mr_registration_slow` diagnosis are unaffected.

## [0.1.2] - 2026-10-13

### Changed

- **Breaking:** the one-hot state gauges are replaced by code gauges, one
  series per path or link whose value is the code of its current state. A
  path exported 22 state series and a link 4; now 4 and 1. A Fig.2 sim host
  drops from 1285 to 524 `hostping_*` series, and a 10-RNIC host with 120
  paths and 67 links by about 2,300.

  | Removed (0.1.1) | Replacement (0.1.2) |
  | --- | --- |
  | `hostping.path.status{rnic,endpoint,status,reason}` (`hostping_path_status`) | `hostping.path.status_code{rnic,endpoint}` (1 normal, 2 uncertain, 3 abnormal) and `hostping.path.uncertain_reason_code{rnic,endpoint}` (0 none, 1 no_path, 2 rnic_busy, 3 non_affinitive, 4 below_ceiling, 5 no_ceiling, 6 host_shift, 7 cpu_busy) |
  | `hostping.path.latency_status{rnic,endpoint,status,reason}` (`hostping_path_latency_status`) | `hostping.path.latency_status_code{rnic,endpoint}` (1 normal, 2 unknown, 3 abnormal) and `hostping.path.latency_reason_code{rnic,endpoint}` (0 none, 1 user_baseline, 2 siblings, 3 busy, 4 few_siblings, 5 no_path, 6 no_reading, 7 recheck_cleared, 8 locality_shift, 9 cpu_busy) |
  | `hostping.link.status{link,status}` (`hostping_link_status`) | `hostping.link.status_code{link}` (1 normal, 2 uncertain, 3 abnormal, 4 gray) |

  There is no option to keep the old series. To migrate, rewrite
  `hostping_path_status{status="abnormal"} == 1` as
  `hostping_path_status_code == 3`, and a `status`/`reason` selector as an
  `==` on the matching code gauge (combine a status and a reason with `and`).
  A `status` or `reason` label for legends and alerts comes from joining
  `hostping_status_code_info` (below) with `count_values`.
  docs/operations.md, "Status codes", has the code table, the full migration
  table, PromQL and Grafana value mapping examples. The codes are fixed: a new
  state gets a new code and none is renumbered. The report JSON and
  `hostpingctl` output are unchanged.

### Added

- `hostping.status_code.info{metric,code,status|reason}`
  (`hostping_status_code_info`): always 1, 28 series exported from start-up,
  naming every code of the code gauges.
- Recording rules `hostping:path_status:count`,
  `hostping:path_uncertain_reason:count` and `hostping:link_status:count` in
  `contrib/prometheus/hostping-rules.yml`: paths and links per state on each
  host, labelled by name.

## [0.1.1] - 2026-10-12

### Added

- `hostping.rnic.info` (`hostping_rnic_info`) and `hostping.endpoint.info`
  (`hostping_endpoint_info`): identity gauges, always 1 and exported from
  start-up, that map the `rnicN` and `gpuN`/`memN` IDs on every other series
  to the physical device. RNICs carry `device` (IB device name), `pcie_bdf`,
  `netdev`, `link_layer`, `fabric`, `socket` and `numa`; endpoints carry
  `kind`, `index`, `socket`, `numa` and, for GPUs, `pcie_bdf` and
  `root_port`. Dashboards and alerts can now key on the device with
  `* on (instance, rnic) group_left (device, pcie_bdf) hostping_rnic_info`.
  Existing series keep their labels. RNICs dropped by `--exclude-rnic` get no
  series.

### Fixed

- The series count formula in docs/operations.md: a path to a GPU exports 28
  series and one to memory 27, not 26 and 25.

## [0.1.0] - 2026-10-12

First release.

### Added

- `hostping` daemon and `hostpingctl` CLI: an independent implementation of
  Hostping (NSDI '23, ToN '24) that measures intra-host latency and bandwidth
  with RNIC loopback probes over host memory and, through GPUDirect RDMA, GPU
  memory, and RNIC-to-RNIC connectivity with mutual probes (same rail by
  default, across rails with `--mutual-scope=host`).
- Diagnoses from the papers (RNIC/GPU PCIe, memory channel, UPI and CPU root
  port failures, memory flapping, ACS, ATS, RNIC slow start, Tx window,
  overloaded UPI/memory), localized with Algorithm 1, plus idle and busy run
  modes triggered by PFC pauses and drops, and sub-NUMA clustering support.
- `--sim` mode that runs the NSDI Fig.2 topology and injected faults without
  RDMA hardware.
- OpenTelemetry metrics through a Prometheus `/metrics` endpoint (optional TLS
  and basic auth) and OTLP push, JSON reports, Prometheus alerting rules with
  unit tests, and a runbook.
- Release artifacts for linux-amd64: a tarball, a `.deb` and an `.rpm`, each
  with the systemd unit, built against glibc 2.28 and requiring
  `libibverbs` from rdma-core 32 or newer.

