# hostping

[![AI Generated](https://img.shields.io/badge/AI%20Generated-Claude-orange?logo=anthropic)](https://claude.ai/claude-code)
[![CI](https://github.com/yuuki/hostping/actions/workflows/ci.yml/badge.svg)](https://github.com/yuuki/hostping/actions/workflows/ci.yml)
[![Security](https://github.com/yuuki/hostping/actions/workflows/security.yml/badge.svg)](https://github.com/yuuki/hostping/actions/workflows/security.yml)
[![Release](https://img.shields.io/github/v/release/yuuki/hostping)](https://github.com/yuuki/hostping/releases/latest)
[![License](https://img.shields.io/github/license/yuuki/hostping)](LICENSE)
[![Go Version](https://img.shields.io/github/go-mod/go-version/yuuki/hostping)](go.mod)

hostping diagnoses bottlenecks inside an RDMA server. It measures latency
and bandwidth between each RDMA network interface (RNIC) and host or GPU
memory. When several slow paths share a PCIe link, memory channel or
inter-socket bus, hostping can identify that component in a JSON report.

## Architecture

![A hardware monitor triggers loopback and RNIC-to-RNIC probes. The analyzer turns the results into JSON reports and OpenTelemetry metrics.](docs/architecture.svg)

[Follow a live run through the daemon](docs/design.md#architecture)

## Try it without RDMA hardware

[Install a Linux package](docs/operations.md#install) or
[build from source](docs/building.md). Simulation requires no RNIC, GPU or
special privileges. Linux binaries still load `libibverbs.so.1`.

Run these commands with the installed CLI, or use `./bin/hostpingctl`
after a source build. The second run injects a PCIe fault on `rnic0`.

```sh
hostpingctl diagnose --sim
hostpingctl diagnose --sim --fault rnic_pcie:rnic0
```

In the second report, look for
[`rnic_pcie_failure`](docs/runbook.md#rnic_pcie_failure) in `causes`.
For a live host, [check the discovered devices](docs/operations.md#first-live-run)
before starting the daemon.

## Documentation

- [Operations](docs/operations.md) covers requirements, installation, systemd and calibration.
- [Metrics and reports](docs/metrics.md) describes JSON output, Prometheus and OTLP.
- [Runbook](docs/runbook.md) explains diagnosis codes and alerts.
- [Design](docs/design.md) covers probes, classification and [known limitations](docs/design.md#known-limitations).
- [Building](docs/building.md) and [releasing](docs/releasing.md) cover the development workflow.

hostping is pre-1.0. Check the [changelog](CHANGELOG.md) for changes to
flags, metrics and report fields. See [Contributing](CONTRIBUTING.md) for
pull requests and [Security](SECURITY.md) for private reports.

## License

This independent implementation of the [Hostping papers](docs/design.md#references)
is unaffiliated with their authors.

Licensed under the [Apache License 2.0](LICENSE). See [PATENTS.md](PATENTS.md)
for reported third-party patent information and the limits of the license's
patent grant.
