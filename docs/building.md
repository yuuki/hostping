# Building hostping

Building needs Go 1.27 and Zig 0.17 (`mise.toml`). Live probes also need
`libibverbs` (Linux). The Zig probe library is a static archive that cgo links
into both binaries.

After a change in `zig/` or `include/`, also one that came with a `git pull`,
build with `make` (`make bin`, `make test`, or
`make zig` before a plain `go build` or `go test`). Go does not notice a
changed archive by itself. `zig build`, which `make` runs, therefore also
writes the archive's hash to `internal/zigprobe/probe_stamp.c`, a generated
file that git ignores. The changed hash makes Go link again.

An undefined symbol `hostping_abi_…` at link time means that the archive in
`zig/zig-out` is from another version of the C structs. Run `make zig`.

The Linux container is the default development environment. It links
`libibverbs` the same way a real RDMA host does. `--sim` still needs no NIC.

```bash
# macOS: start the Linux VM if needed
colima start               # or Docker Desktop
make docker-setup          # image + test + bin
make docker-test
make docker-bin
make docker-bin-amd64      # ELF x86_64 for real RDMA hosts → bin/linux-amd64/
make docker-dist VERSION=1.2.3   # release tarball, .deb, .rpm + SHA256SUMS → dist/
make docker-shell          # interactive Linux toolchain
```

On Apple Silicon, `make docker-*` forces `--platform linux/arm64`. That
overrides a host `DOCKER_DEFAULT_PLATFORM=linux/amd64`, which would otherwise
run Zig under Rosetta and fail.

Cursor and VS Code can also use **Reopen in Container** with `.devcontainer/`.

## Version stamping

`make bin` and `make bin-linux-amd64`, and therefore `make docker-bin*`, stamp
both binaries with two values. The probe library is stamped with `VERSION` too:

- `VERSION`, from `git describe --tags --always --dirty`
- `COMMIT`, from `git rev-parse --short HEAD`

Override them for a release build, for example
`make docker-bin-amd64 VERSION=1.2.3 COMMIT=abc1234`. A plain `go build` falls
back to the module version and VCS stamping, and to `devel` / `unknown`
without them. `hostping --version` and `hostpingctl version` print the result:

```
hostping 1.2.3 (commit abc1234, zig probe 1.2.3, go1.27.5)
```

`zig probe` is the version of the linked probe library, `devel` when
`zig build` ran without a `-Dversion` value. The `zig` label of
`hostping.build.info` has the same value.

## Locating a crash in the probe code

A Zig panic prints its message and the function names, but `???:?:?` instead
of the file and line. The Zig 0.17 standard library cannot read the DWARF 5
data that Go writes into the same binary. The line data is there, so look up
the printed address with LLVM's symbolizer, in the binary that crashed:

```bash
llvm-symbolizer --obj=bin/linux-amd64/hostping 0x407e0b
```

GNU `addr2line` and `go tool addr2line` do not resolve these addresses.

## Output locations

`make docker-bin` writes Linux ELF binaries for the container's architecture
into `bin/`, and the probe archive into `zig/zig-out`. `make docker-bin-amd64`
writes `x86_64` binaries into `bin/linux-amd64/`. Copy that directory onto the
host.
`libibverbs` comes from the target OS. Rebuild with a native `make bin` if you
need Darwin binaries again.

The `x86_64` build links against glibc 2.28 (`GLIBC_VERSION` in the
Makefile), so it runs on glibc 2.28 or newer. The target host also needs
`libibverbs.so.1` from rdma-core 32 or newer. CUDA and HIP libraries are
loaded with `dlopen` only when present.

`make docker-dist VERSION=X.Y.Z` builds the release tarball, `.deb`, `.rpm`
and `SHA256SUMS` locally. [releasing.md](releasing.md) covers the artifact
layout and how to cut a release.

## Native macOS (optional, `--sim` only)

Apple Silicon can build and run `--sim` (the Fig.2 host) without Docker. Live
sysfs and ibverbs access stays Linux-only and fails closed.

1. Xcode Command Line Tools: `xcode-select --install`
2. [mise](https://mise.jdx.dev/): `brew install mise` (and `mise activate` in your shell)
3. `make setup`

Zig 0.14 and 0.15 do not link the build runner on current Apple Silicon macOS.
Use the pinned Go 1.27.5 and Zig 0.17.1 from `mise.toml`.

## Code complexity

CI measures Cognitive and Cyclomatic Complexity with
[cccc](https://github.com/moznion/cccc) on pull requests and pushes to `main`
(`.github/workflows/complexity.yml`) and tracks them with
[octocov](https://github.com/k1LoW/octocov) as custom metrics: the number of
functions and the total, maximum, median and 90th percentile of each score. A
pull request gets a comment comparing them with `main`, each push to `main`
stores a report in the `octocov` branch, and the job summary ranks the 20 most
complex functions. Nothing fails on a score: the numbers point at hotspots and
show trends, such as a component taking on too much, instead of being a target.
`cccc.toml` lists what is not analyzed, such as tests and generated or vendored
code. To check locally, install cccc (a [release
binary](https://github.com/moznion/cccc/releases) or `cargo install cccc-cli`)
and run `make complexity`, which ranks the most complex functions.

## Checks before a pull request

`make check` runs what the required CI jobs check without root, RDMA hardware
or Docker: golangci-lint (with gofmt and staticcheck), `go vet`,
`go mod tidy -diff`, `zig fmt --check`, actionlint and zizmor on the
workflows, the coverage of `.github/workflows/actions.lock` (`make lock-actions`
updates it after a `uses:` line changed), and `zig build test` plus the Go tests with `-race`. `make test-fuzz`,
`make bench` and `make vuln` run the fuzz targets, the benchmarks and
govulncheck; `make help` lists every target. [AGENTS.md](../AGENTS.md) says
which extra checks a change needs; [CONTRIBUTING.md](../CONTRIBUTING.md) is
the short version.

## Formal models

[lean/](../lean/README.md) has formal models of three parts that depend on the
order of events, and proofs of their properties: the two reports of an
uncorrectable PCIe error, the streaks across idle runs and restarts, and the
synchronization of a collective round. `make test` compares the code with committed
executions and needs no extra tool. The other checks need Lean 4, which
[elan](https://github.com/leanprover/elan) installs at the version in
`lean/lean-toolchain`. `make test-lean` checks the proofs, and `make test-traces`
records new random executions of the code and replays them in the models. CI
(`models.yml`) runs both on pull requests that change the models or the code they
describe, every week, and when the workflow is started by hand.
