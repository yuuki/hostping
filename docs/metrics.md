# Metrics and reports

hostping writes each diagnosis as a JSON report and exports its measurements
as metrics over Prometheus and OTLP.

## Examples

```bash
# Daemon: Prometheus /metrics on :9464, optional OTLP
export OTEL_EXPORTER_OTLP_ENDPOINT=localhost:4317
./bin/hostping --sim --metrics :9464

# One-shot runs (hostpingctl diagnose, hostping --once) export nothing unless
# --metrics / --otlp (or OTEL_EXPORTER_OTLP_ENDPOINT) is given.
./bin/hostping --sim --once --metrics :9464

# Reports as one JSON line each, to stdout and/or appended to a file
./bin/hostpingctl diagnose --sim --report-format=json | jq .causes
./bin/hostping --sim --report-file reports.jsonl --report-format=none

# Daemon: keep flapping streaks and the idle cadence across a restart (Linux)
./bin/hostping --sim --state-dir /var/lib/hostping

# Daemon: also track each path against its own idle history (opt-in)
./bin/hostping --state-dir /var/lib/hostping --drift-tracking
```

## Reports

Each confirmed report goes to stdout as JSON. Diagnoses and other log lines go
to stderr.

`--report-format` picks the stdout form:

- `pretty`: indented. The default for one-shot runs.
- `json`: one compact object per line. The daemon's default, so journald and
  log shippers see one entry per report.
- `none`

The default depends on the run kind. It does not depend on whether stdout is a
terminal.

`--report-file PATH` additionally appends every report to `PATH` as one JSON
line. The file is created 0640 and reopened per report, so logrotate needs no
signal.

Every report carries `reported_at` (UTC), `version` and `commit` next to its
own fields. A discarded idle-mode run reaches neither output. See
[Logs and reports under journald](operations.md#logs-and-reports-under-journald).

With `--pcie-interval` the daemon also writes **passive reports**: what the
kernel's view of the PCIe links proves without a probe. Such a report has
`"trigger":"passive"` and `"mode":"passive"`, empty `paths` and `links`, and
its `causes` are a link that trained below its capability
(`rnic_pcie_failure`, `gpu_pcie_failure`) or `pcie_link_errors`. Every report
made while a link has a passive finding, passive or not, lists the findings
in `pcie_links`: per link its `state` (`suspect`, `sustained`,
`uncorrectable`); `errors_per_minute` of the last window (omitted when no end
was measured throughout the window) against `budget_per_minute` (absent when the rate has no budget: the negotiated link
is unread or faster than 32 GT/s); the judged windows the finding looks back
over, `recent_windows` (at most 30), with `recent_errors_per_minute` across
them against `recent_budget_per_minute`, what the budget allows them (the
budget of each window, rounded up, weighted by its length); how many of them
were over the budget, `over_budget_windows`, in `over_budget_runs` separate
times and at most `over_budget_longest_run` in a row; `window_seconds`; and
per end (`bdf`, `port` for the port above the link) the `correctable` and
`uncorrectable` rows that moved in the last window. The latest and recent rates describe
one end selected after each end has been judged separately. A function with
a gap contributes only confirmed uncorrectable deltas. A `suspect` or
`sustained` entry always has `recent_errors_per_minute` above
`recent_budget_per_minute`: that is what it stands on. The two rates are
absent when no window was judged, and the first also when the windows counted
no error. The field is absent without a finding. The second report of an
uncorrectable link error can name the cause after its finding has ended, and
then lists no entry for the link, or the entry of the rate finding that
stands on it. A run started for
such a link has `"trigger":"pcie_link"` and holds only the paths of the RNICs
it swept. See
[Passive PCIe link monitoring](design.md#passive-pcie-link-monitoring).

### Collective report

Only `hostpingctl diagnose --collective-stress` adds `collective`. The
top-level `paths`, `links` and `abnormal_rnics` retain the solo verdicts.
Each entry in `collective.rounds` lists the communication `distance` and
the `paths` measured together. Join a path to its solo row by `rnic` and
`endpoint`.

- `bandwidth_bps` and `small_lat_ns_p50` are the concurrent measurements.
  `bandwidth_ratio` and `latency_ratio` divide them by the corresponding
  solo values. A bandwidth ratio of 0.6 means a 40% loss. A latency ratio
  of 1.5 means a 50% increase.
- `peer_bandwidth_ratio` and `peer_latency_ratio` are the reference medians
  when a comparison is possible. `asymmetric: true` adds one advisory
  `collective_contention` to `causes`. See the [thresholds](design.md#collective-stress).
- `link_ids` names the path's hops. The round's `shared_links` groups paths
  by hop `id` for hops with at least two paths, giving the count in `paths`
  and median ratios. These changes can reflect contention anywhere along
  those paths. They do not measure hop utilization.
- `collective.skipped` gives a reason for each solo path without a concurrent
  measurement. Paths missing from the solo sweep remain in `skipped_endpoints`.

The ratios appear only in JSON. Existing path gauges keep the solo values.
The diagnosis counter includes one advisory per asymmetric path. With
telemetry enabled, a run with any such path also writes a single
`hostping.collective.contention_timestamp` sample. The bundled alert uses
the distinct run end times observed in 30 minutes, since each CLI invocation
starts its counters from zero. Preserve the same job and instance labels
across runs. A short-lived process may exit before Prometheus scrapes the
result. Keep the JSON reports as the record of each maintenance run.

### Drift section

With `--drift-tracking`, the report of every confirmed idle-trigger run of
the daemon carries a `drift` object. Reports of other runs, and every report
without the flag, have none. It is advisory: `paths`, `links` and `causes`
are what they would be without it. See
[Drift against the host's own history](design.md#drift-against-the-hosts-own-history).

```json
"drift": {
  "stable": 38, "drifted": 1, "unknown": 1,
  "unknown_reasons": [{"reason": "few_recent_days", "paths": 1}],
  "findings": [{
    "rnic": "rnic1", "endpoint": "gpu3", "signal": "bandwidth",
    "shape": "gradual", "change": 0.071, "threshold": 0.05,
    "worse_days": 7, "recent_days": 7,
    "reference": 197000000000, "recent": 183000000000,
    "reference_from": "2026-08-01", "reference_to": "2026-08-07",
    "recent_from": "2026-10-22", "recent_to": "2026-10-28",
    "since": "2026-10-19",
    "temperature": {"status": "rose", "devices": [
      {"device": "rnic1", "reference_c": 55, "recent_c": 56},
      {"device": "gpu3", "reference_c": 61, "recent_c": 70}]}
  }],
  "software_changes": [
    {"on": "2026-09-30", "component": "firmware", "from": "28.39.1002", "to": "28.41.1000", "devices": 8},
    {"on": "2026-10-14", "component": "kernel", "from": "6.8.0-45-generic", "to": "6.8.0-48-generic"}
  ]
}
```

| Field | Meaning |
| --- | --- |
| `stable`, `drifted`, `unknown` | Tracked paths per drift status. A path is `drifted` when any of its signals is. |
| `unknown_reasons` | The unknown paths per reason: `collecting_reference`, `few_recent_days`, `clock_behind`, `not_tracked`, `history_blocked`. Absent when no path is unknown. |
| `findings` | One entry per drifted signal, the largest `change` first, at most 32. Absent when none. |
| `findings_omitted` | How many more findings there are than the report carries. Absent when 0. |
| `signal` | `bandwidth`, `latency_p50` or `latency_p99` (the small-message latency). |
| `change` | How far `recent` lies on the worse side of `reference`, as a fraction of `reference`: 0.07 is a bandwidth 7% lower or a latency 7% higher. |
| `threshold` | The `change` at which this signal is judged drifted: `--drift-th`, or more on a path whose idle days scatter. It is computed from the path's last 30 idle days with every run. See [Drift verdict](design.md#drift-verdict). |
| `worse_days`, `recent_days` | How many of the recent days read worse than `reference` by `threshold` or more, and how many recent days there are. The signal stays drifted while `change` is at least half of `threshold` or `worse_days` is 2 or more, which is why a finding can carry a `change` below its `threshold`. |
| `reference`, `recent` | The path's reference level and the median of its recent days, in bit/s for `bandwidth` and ns for the latencies. |
| `reference_from`, `reference_to`, `recent_from`, `recent_to` | First and last UTC day (`YYYY-MM-DD`) of the daily values behind each side. |
| `since` | UTC day the signal was first judged drifted. |
| `shape` | `gradual`, `step`, `sustained` or `unknown`; see [Shape](design.md#shape). |
| `step_on` | First UTC day at the new level. Only with `shape` `step`. |
| `temperature.status` | `rose`, `steady` or `unknown`; see [Temperature](design.md#temperature). |
| `temperature.reason` | Why the status is `unknown`: `<device>: no_sensor`, `no_reference_reading` or `no_recent_reading`. |
| `temperature.devices` | The devices of the path read on both sides, with `reference_c` and `recent_c` in °C. |
| `software_changes` | Once for the section, not per finding: the kernel, hostping and RNIC firmware changes recorded since the oldest reference behind a finding began, oldest first, at most 16 (the newest). Each has `on` (UTC day), `component` (`kernel`, `hostping` or `firmware`), `from` and `to`; a `firmware` entry also has `devices`, the number of RNICs that changed between these two versions that day. Absent when there is no finding or no change. |
| `software_changes_omitted` | How many older software changes there are than the report carries. Absent when 0. |

## Metrics

Each confirmed report records the report metrics. Each monitor poll records the
`hostping.rnic.*`, `hostping.cpu.busy` and `hostping.monitor.*` ones, and with
`--pcie-interval` each passive sample records the `hostping.pcie.*` ones. Every
instrument is a gauge (last value) except the `counter` rows.

The liveness metrics (`hostping.engine.last_*`,
`hostping.engine.run.failed` / `.discarded`, `hostping.monitor.*`) tell a stuck
agent from one with nothing to report. See
[operations.md](operations.md#liveness-and-staleness-alerts).

| Name | Type (unit) | Attributes | Meaning |
| --- | --- | --- | --- |
| `hostping.loopback.latency` | gauge (µs) | `rnic`, `endpoint` | Small-message loopback latency, p50 of the last run |
| `hostping.loopback.bandwidth` | gauge (bit/s) | `rnic`, `endpoint` | Bandwidth from Eq. 1 |
| `hostping.path.abnormal` | gauge (0/1) | `rnic`, `endpoint` | 1 when the path is abnormal |
| `hostping.path.status_code` | gauge (code) | `rnic`, `endpoint` | The path's current status: 1 `normal`, 2 `uncertain`, 3 `abnormal` |
| `hostping.path.uncertain_reason_code` | gauge (code) | `rnic`, `endpoint` | Why an uncertain path is uncertain: 1 `no_path`, 2 `rnic_busy`, 3 `non_affinitive`, 4 `below_ceiling`, 5 `no_ceiling`, 6 `host_shift`, 7 `cpu_busy`; 0 `none` on a normal or abnormal path |
| `hostping.path.latency_status_code` | gauge (code) | `rnic`, `endpoint` | The path's advisory small-message latency verdict: 1 `normal`, 2 `unknown`, 3 `abnormal` |
| `hostping.path.latency_reason_code` | gauge (code) | `rnic`, `endpoint` | What the latency verdict was judged against (1 `user_baseline`, 2 `siblings`; 7 `recheck_cleared` when the paired recheck cleared a sibling verdict, 8 `locality_shift` when the other RNICs on its NUMA node read as high) or why it was not judged (3 `busy`, 4 `few_siblings`, 5 `no_path`, 6 `no_reading`, 9 `cpu_busy`); 0 `none` on a path never classified |
| `hostping.path.latency_streak` | gauge (runs) | `rnic`, `endpoint` | Consecutive idle runs, this one included, that read the path's latency `abnormal` against its siblings (the report's `latency_streak`). The daemon names a cause from 3, so alert on `>= 3` rather than on `latency_status_code`, which one high run flips. 0 when this run did not read it so, on a verdict against a `LAT` you set (which needs no streak), and in a busy run, which judges no latency; see [Latency streak](operations.md#latency-streak) |
| `hostping.path.drift.status_code` | gauge (code) | `rnic`, `endpoint` | With `--drift-tracking`: the path's state against its own idle history: 1 `stable`, 2 `unknown`, 3 `drifted`. Written after every confirmed idle-trigger run; no series without the flag |
| `hostping.path.drift.reason_code` | gauge (code) | `rnic`, `endpoint` | With `--drift-tracking`: why the drift state is unknown: 1 `collecting_reference`, 2 `few_recent_days`, 3 `clock_behind`, 4 `not_tracked`, 5 `history_blocked`; 0 `none` on a stable or drifted path |
| `hostping.path.drift.change_ratio` | gauge (ratio) | `rnic`, `endpoint`, `signal` | With `--drift-tracking`: how far the path's recent idle days read on the worse side of its own reference, as a fraction of the reference, per `signal` (`bandwidth`, `latency_p50`, `latency_p99`). Positive is worse for every signal; negative is better. Not written while the state is unknown, so read it together with the status code: the exporter keeps the last value |
| `hostping.path.drift.threshold_ratio` | gauge (ratio) | `rnic`, `endpoint`, `signal` | With `--drift-tracking`: the `change_ratio` at which the signal is judged drifted: `--drift-th`, or more on a path whose idle days scatter (three times their day-to-day scatter). It is computed from the path's last 30 idle days with every run, so it moves with them. A `change_ratio` above `--drift-th` and below this is a path that scatters by more than it moved. Written and kept like `change_ratio` |
| `hostping.link.abnormal_count` | gauge | `link` | Algorithm 1 `abnormal_cnt`. A `pcie_link` run writes it only for the links it tested |
| `hostping.link.status_code` | gauge (code) | `link` | The link's current Algorithm 1 status: 1 `normal`, 2 `uncertain`, 3 `abnormal`, 4 `gray`. A `pcie_link` run (`--pcie-probe-interval`) sweeps a few RNICs and writes it only for the links it tested, so the others keep the last run's verdict |
| `hostping.bus.utilization` | gauge (0–1) | `link` | Intra-host bus utilization of the hop, sampled before the run; no sample when unknown (see [Bus utilization](design.md#bus-utilization)) |
| `hostping.mutual.rtt` | gauge (µs) | `src`, `dst` | RNIC↔RNIC round trip, p50 of the last run's burst, or over the probe window when `--mutual-interval` is set (the JSON `mutual` entry marks a cross-rail pair with `cross_rail`) |
| `hostping.mutual.loss_ratio` | gauge | `src`, `dst` | Simulated drop loss; on the live probe, whose losses are timeouts, 0, or 1 on a pair that cannot be reached |
| `hostping.mutual.timeout_ratio` | gauge (0–1) | `src`, `dst` | Probes with no reply within `--mutual-timeout`, `1 − recv/sent` (over `--mutual-window` when the schedule is on); 1 on a pair that cannot be reached, absent when no probe count was reported |
| `hostping.rnic.throughput` | gauge (bit/s) | `rnic` | Peak(rx,tx) bps; no sample on a poll whose byte counters were reset (see [Triggers](design.md#triggers)) |
| `hostping.cpu.busy` | gauge (0–1) | `numa`, `socket` | CPU busy fraction of the NUMA node over the poll interval, from `/proc/stat`; no sample when unread (see [CPU load](design.md#cpu-load-on-an-idle-host)) |
| `hostping.rnic.pause_duration_ratio` | gauge (ratio) | `rnic` | Tx pause seconds per second; `--pfc-high` (default 0.03 = 30 ms/s) compares against it |
| `hostping.rnic.drop.delta` | gauge | `rnic` | Packet drop counter delta over the last poll |
| `hostping.pcie.link.aer_valid` | gauge | `link` | From the first valid delta, 1 when at least one end supplied a delta on the latest passive sample, 0 on loss, reset or re-baselining of all ends. Polls between samples leave it unchanged |
| `hostping.pcie.link.error_budget_valid` | gauge | `link` | 1 when that sample has both a valid delta and a budget. Ignore the retained budget when 0 |
| `hostping.pcie.link.errors` | counter | `link`, `severity` | With `--pcie-interval`: what the AER link-error rows of the PCI functions at the two ends of the PCIe link counted since the daemon started, added up over the rows and both ends and read without a probe. One error can add to more than one row, so this is the kernel's count of row increments, not a number of errors; a finding counts an end by its largest row. `severity` is `correctable` (Receiver Error, Bad TLP, Bad DLLP, REPLAY_NUM Rollover, Replay Timer Timeout) or `uncorrectable` (Data Link Protocol Error, Surprise Down). It adds only differences between two consecutive samples, so what the kernel had counted before the daemon started is not in it. A link is written from its first differenced sample on, at 0 while quiet; after loss the total stays at its last value. A link without any valid delta has no series (see [Passive PCIe link monitoring](design.md#passive-pcie-link-monitoring)) |
| `hostping.pcie.link.error_budget` | gauge (errors/min) | `link` | With `--pcie-interval`: the correctable link errors per minute one end of the link may count at `--pcie-ber`, for the speed and width the link trained to. `pcie_link_errors` holds each end to this value rounded up, across its own last 30 windows and with a margin for chance (see [Findings](design.md#findings)), so a rate a little above it is no finding. No sample while the negotiated link is unread, for a link faster than 32 GT/s, or with `--pcie-ber 0` |
| `hostping.pcie.link.replays` | counter | `link` | With `--pcie-replay`, GPU NVML replay increments since daemon start, from the first comparable pair of samples. Gaps leave the total unchanged. Independent of AER |
| `hostping.pcie.link.replay_valid` | gauge | `link` | 1 when the latest sample has a comparable GPU replay delta (including zero), 0 for a baseline, gap, reset or replacement. Unmapped GPUs have no series |
| `hostping.verb.duration` | gauge (µs) | `rnic`, `endpoint`, `endpoint_kind`, `verb` | Execution time of the loopback probe's setup verbs (`gpu_alloc` on GPU endpoints only, `mr_reg`, `qp_setup`; `mem_warmup` on memory endpoints with `--mem-warmup`) in the last run. Not exported with `--metrics-verb-durations=false` |
| `hostping.endpoint.skipped` | gauge | `kind` | Endpoints (`gpu`/`memory`) whose loopback probes were skipped because registration failed, the GPU's compute mode is not `Default`, or an earlier loopback on the same InfiniBand RNIC failed at the port in that run; 0 when none. A `pcie_link` run, which sweeps a few RNICs, does not write it |
| `hostping.host.idle` | gauge (0/1) | — | 1 when the last run classified the host as idle |
| `hostping.engine.run.count` | counter | `trigger`, `mode` | Engine runs whose report was confirmed (held idle-mode runs count once confirmed). A passive report is no run and is not counted |
| `hostping.engine.last_run_timestamp` | gauge (s) | — | Unix time the last engine run ended, whatever its outcome; absent until the first run |
| `hostping.engine.last_success_timestamp` | gauge (s) | — | Unix time the last run whose report was confirmed and written ended; absent until then |
| `hostping.engine.run.failed` | counter | `stage` | Runs that failed: `engine` (the run returned an error) or `report` (a confirmed report could not be written to stdout or `--report-file`; a passive report of `--pcie-interval` that could not be written counts here too, although no run is behind it). 0 from start-up |
| `hostping.engine.run.discarded` | counter | `reason` | Idle-mode runs discarded because the clean poll after them found the host `host_busy` or `idle_unknown` (idle state unreadable). 0 from start-up |
| `hostping.engine.idle_gate.skipped` | counter | `reason` | Idle runs that `--idle-gate-command` kept from starting: `denied` (exit 1), `timeout` (no exit within `--idle-gate-timeout`) or `error` (exit 2 or higher: the gate could not decide; or it could not run, or was killed by a signal). 0 from start-up with a gate; not exported without one |
| `hostping.monitor.poll.errors` | counter | — | Monitor polls that returned an error (counters or GPU state unreadable). 0 from start-up |
| `hostping.monitor.last_poll_timestamp` | gauge (s) | — | Unix time of the last monitor poll that completed without error |
| `hostping.monitor.host_idle` | gauge (0/1) | — | 1 when the last clean poll found the host idle, 0 when busy or unclassified. Unlike `hostping.host.idle`, follows every poll rather than the last report |
| `hostping.collective.contention_timestamp` | gauge (s) | `code`, `confidence` | Unix end time of a stress run with a `collective_contention` finding. Absent on ordinary runs and runs without this finding. |
| `hostping.diagnosis.count` | counter | `code`, `confidence` | Root-cause events: one per cause of every report, the passive reports of `--pcie-interval` included |
| `hostping.build.info` | gauge | `version`, `commit`, `zig`, `go` | Always 1; names the running build. `zig` is the build version of the linked Zig probe library, the same as `version` in a release. Exported from start-up, before any run |
| `hostping.rnic.info` | gauge | `rnic`, `device`, `pcie_bdf`, `netdev`, `link_layer`, `fabric`, `socket`, `numa` | Always 1, one series per RNIC; maps the `rnic` ID the other series carry to the IB device name (`mlx5_N`), PCI address, netdev, port link layer (`Ethernet`/`InfiniBand`), mutual-probe pairing key (`fabric`, e.g. `v4:10.0.0.0`) and NUMA placement. An identifier discovery could not read is `unknown`. Exported from start-up; RNICs dropped by `--exclude-rnic` have none |
| `hostping.endpoint.info` | gauge | `endpoint`, `kind`, `index`, `socket`, `numa`, `pcie_bdf` (GPU only), `root_port` (GPU only) | Always 1, one series per loopback endpoint; maps `gpuN`/`memN` to the GPU's PCI address and CPU root port, or to the memory node. Exported from start-up |
| `hostping.topology.node.info` | gauge | `node`, `kind`, `title`, `socket`, `numa` (where single), `pcie_bdf` (PCI nodes) | Always 1, one series per node of the host topology graph: `socket`, `numa` (sub-NUMA clustering only), `memory`, `root_port`, `switch`, `rnic`, `gpu`. `node` is the ID the edges name. Exported from start-up (see [Topology graph](operations.md#topology-graph)) |
| `hostping.topology.edge.info` | gauge | `edge`, `link`, `source`, `target`, `kind`, `capacity_bps`, `negotiated_bps`, `capacity_assumed` | Always 1, one series per edge, `source` upstream (CPU side) of `target`. `link` is the `link` of `hostping.link.status_code` and `hostping.bus.utilization`, or `none` on a structural package→NUMA edge. Exported from start-up |
| `hostping.status_code.info` | gauge | `metric`, `code`, `status` or `reason` | Always 1, one series per code of the `*_code` gauges above (37 in all); names what `code` means on the gauge `metric` (the OpenTelemetry name, e.g. `hostping.path.status_code`). Status gauges' rows carry `status`, reason gauges' rows `reason`. Exported from start-up |

Loopback latency, mutual RTT and verb durations are gauges. The probe produces
one p50 per path (or RNIC pair) per run and calls each setup verb once. A
histogram would only bucket summary values, and its count would be a run
count.

Link and path status are code gauges. Each path or link has one series whose
value is the code of its current state, rewritten on every report. A link or
path that changes state changes that value and leaves no stale series behind.
The codes are fixed: a new state gets a new code, and no code is renumbered or
reused. Status codes start at 1, and reason codes use 0 for `none`.
[Status codes](operations.md#status-codes) has the full table, Grafana value
mappings and how to join `hostping.status_code.info` in PromQL.

`hostping.path.abnormal` keeps its meaning of 1 only when the path is
abnormal. It cannot express uncertain, which reads there as the same 0 as
normal.

`hostping.endpoint.skipped` follows the same rule as the status gauges. Every
kind is written on every report, so a recovered kind falls back to 0. The
failure reason is not an attribute. It is free-form probe text, so it would be
unbounded in cardinality and would strand a series behind every reason that
gets fixed. The reason is in the log line and the `skipped_endpoints` report
field instead.

The `hostping.mutual.*` gauges are absent altogether on a host where no RNIC
pair qualifies for the mutual probe. See [Diagnoses](design.md#diagnoses).

Per host the series count is roughly 10 per RNIC→endpoint path plus 3 per
link, and 8 more per path with `--drift-tracking`. See
[Series cardinality](operations.md#series-cardinality). For what
each `hostping.diagnosis.count` code means and which ones to page on, see the
[runbook](runbook.md).

## Endpoints

`--metrics` (default `:9464`) serves `/metrics` and `/healthz`. `/healthz`
returns 503 when the daemon's poll loop has stalled (see
[Liveness and staleness alerts](operations.md#liveness-and-staleness-alerts)).

The metrics endpoint is plain, unauthenticated HTTP unless
`--metrics-web-config` names a Prometheus exporter-toolkit web config (TLS,
basic auth). In production, bind it to a management address. An address that
cannot be bound fails the start.

`--metrics-verb-durations=false` stops exporting `hostping.verb.duration` to
both `/metrics` and OTLP. It is 3 of the 10 series of a GPU path and 2 of the 9
of a memory path, so it is the largest per-path share on a host with many
RNICs (see [Series cardinality](operations.md#series-cardinality)). The probes
still time the verbs: the report's `verb_ns` and the `gpu_mr_registration_slow`
diagnosis are unaffected.

OTLP is enabled by `--otlp` or `OTEL_EXPORTER_OTLP_ENDPOINT`. The transport
security depends on the endpoint:

- A non-loopback `host:port` uses TLS with the system roots.
- A loopback `host:port` uses plaintext.
- An `http://` or `https://` URL follows its scheme.

For a `host:port`, `--otlp-insecure` or the standard
`OTEL_EXPORTER_OTLP_INSECURE` overrides that choice. A plaintext collector on
another host therefore needs one of them. Settings that contradict each other
fail the start. `OTEL_EXPORTER_OTLP_CERTIFICATE` / `_HEADERS` are honoured.
See [operations.md](operations.md#metrics-endpoint).
