#!/usr/bin/env python3
"""Check the Quint models in specs/ against the expectations in their manifest.

The manifest lists the models (.qnt files), each with its checks. A check names
an instance of its model (a Quint module), what it must satisfy
(invariants, or one temporal property) and how the model checker must end:

    pass       the properties hold;
    violation  a counterexample exists. The instance lacks a mechanism, or the
               property lacks an assumption: a passing check above does not
               hold vacuously;
    reachable  a counterexample exists for a claim that a situation never
               occurs, so the model can get there.

The backend is TLC (every reachable state of the finite instance) unless the
check says "apalache" (every execution of up to "steps" steps).

Quint comes from specs/package-lock.json (npm ci). Apalache, whose release also
contains the TLC that Quint runs, is a pinned release whose SHA-256 digest is
checked before it is unpacked. Needs Node.js 20, Java 21 and the Python standard
library. Adapted from scripts/quint/check.py of github.com/yuuki/rpingmesh.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request

APALACHE_URL = "https://github.com/apalache-mc/apalache/releases/download/v{version}/apalache.tgz"
# The simulator behind "quint run", which the Quint of package-lock.json wants in
# QUINT_HOME. Pinned here for the platform of CI; elsewhere Quint downloads it
# itself, without a digest check.
EVALUATOR_VERSION = "v0.8.0"
EVALUATOR_URL = ("https://github.com/informalsystems/quint/releases/download/evaluator/{version}/"
                 "quint_evaluator-x86_64-unknown-linux-gnu.tar.gz")
EVALUATOR_SHA256 = "774020b648a887f511d040fd564a8223c62a996b80f8dc50ea24d8630235be51"
STATES_RE = re.compile(r"(\d+) states generated, (\d+) distinct states found, (\d+) states left on queue")
DEPTH_RE = re.compile(r"depth of the complete state graph search is (\d+)")
TLC_VIOLATION_RE = re.compile(r"Error: (Invariant \w+ is|Temporal property \w+ was) violated")
TEMPORAL_OPERATORS = {"always", "eventually", "next", "weakFair", "strongFair", "leadsTo"}
KEYS = {"main", "expect", "backend", "steps", "invariants", "temporal", "note"}


@dataclasses.dataclass(frozen=True)
class Check:
    spec: str
    main: str
    expect: str
    invariants: tuple[str, ...] = ()
    temporal: str = ""
    backend: str = "tlc"
    steps: int = 0
    note: str = ""

    @property
    def label(self) -> str:
        names = [self.temporal] if self.temporal else self.invariants
        what = names[0] if len(names) == 1 else f"{len(names)} invariants"
        return f"{self.main}: {what}"


def parse_manifest(data: dict) -> list[Check]:
    """Validate a manifest and return the checks of all its models."""
    checks = []
    for model in data["models"]:
        if unknown := set(model) - {"spec", "checks"}:
            raise ValueError(f"unknown keys of a model {sorted(unknown)}")
        spec = model["spec"]
        if not model["checks"]:
            raise ValueError(f"{spec} has no checks")
        checks += [parse_check(spec, f"{spec}: check {i}", item) for i, item in enumerate(model["checks"])]
    if not checks:
        raise ValueError("the manifest has no checks")
    return checks


def parse_check(spec: str, where: str, item: dict) -> Check:
    if unknown := set(item) - KEYS:
        raise ValueError(f"{where}: unknown keys {sorted(unknown)}")
    check = Check(**{**item, "spec": spec, "invariants": tuple(item.get("invariants", ()))})
    if check.expect not in ("pass", "violation", "reachable"):
        raise ValueError(f"{where}: expect must be pass, violation or reachable")
    if bool(check.invariants) == bool(check.temporal):
        raise ValueError(f"{where}: give either invariants or temporal")
    # Several properties are checked as one conjunction, so a violation
    # would not say which of them it is about.
    if check.expect != "pass" and len(check.invariants) > 1:
        raise ValueError(f"{where}: a {check.expect} check names one property")
    if check.backend not in ("tlc", "apalache"):
        raise ValueError(f"{where}: backend must be tlc or apalache")
    if (check.backend == "apalache") != (check.steps > 0):
        raise ValueError(f"{where}: steps are for apalache, which needs them")
    if check.temporal and check.backend != "tlc":
        raise ValueError(f"{where}: temporal properties are checked with tlc")
    return check


def check_temporal(checks: list[Check], source: str) -> None:
    """Refuse a temporal check of something else than a temporal property: TLC
    would look at it in the initial state only, and pass."""
    code = re.sub(r"//[^\n]*", "", source)
    bodies = {}
    for definition in re.split(r"^(?=\s*(?:pure|val|def|temporal|action|var|const|type|module|import|nondet)\b)",
                               code, flags=re.MULTILINE):
        if m := re.match(r"\s*temporal\s+(\w+)(.*)", definition, re.DOTALL):
            bodies[m.group(1)] = m.group(2)
    # A definition is temporal when it uses a temporal operator, or one that does.
    temporal: set[str] = set()
    while found := {name for name, body in bodies.items() if name not in temporal
                    and set(re.findall(r"\w+", body)) & (TEMPORAL_OPERATORS | temporal)}:
        temporal |= found
    if wrong := {c.temporal for c in checks if c.temporal} - temporal:
        raise ValueError(f"no temporal properties: {sorted(wrong)}")


def verdict(check: Check, status: int, output: str) -> tuple[bool, str]:
    """Whether a run ended as the check expects, and what it established.

    Only a property violation counts as a counterexample: a deadlock, a type
    error or a crash of a tool is never the expected outcome.
    """
    clean = status == 0 and "[ok] No violation found" in output
    found = status != 0 and "found a counterexample" in output
    if check.backend == "apalache":
        if check.expect == "pass":
            return clean, f"no violation in up to {check.steps} steps"
        return found and re.search(r"state invariant \d+ violated", output) is not None, "counterexample"
    states = STATES_RE.findall(output)
    distinct = int(states[-1][1]) if states else 0
    if check.expect == "pass":
        # Quint turns TLC's deadlock check off, so a model that cannot take a
        # step would pass: more than the initial state must have been seen,
        # and nothing may be left to explore.
        done = clean and "Model checking completed. No error has been found." in output
        depth = DEPTH_RE.search(output)
        return done and distinct > 1 and states[-1][2] == "0" and depth is not None, \
            f"all {distinct} states, depth {depth.group(1) if depth else '?'}"
    # A property that the initial state violates says nothing about the steps.
    return found and TLC_VIOLATION_RE.search(output) is not None and "violated by the initial state" not in output, \
        f"counterexample after {distinct} states"


def command(quint: pathlib.Path, check: Check, port: int, apalache_version: str) -> list[str]:
    # A server of its own keeps a run from reusing that of another version.
    cmd = [str(quint), "verify", "--backend", check.backend, "--apalache-version", apalache_version,
           "--server-endpoint", f"127.0.0.1:{port}", "--main", check.main, check.spec]
    if check.backend == "apalache":
        cmd += ["--max-steps", str(check.steps)]
    if check.temporal:
        return cmd + ["--no-invariant", "--temporal", check.temporal]
    return cmd + ["--invariants", *check.invariants]


def sha256_of(path: pathlib.Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def ensure_release(dist: pathlib.Path, url: str, sha256: str) -> None:
    """Unpack a pinned release archive into dist, unless it is there."""
    marker = dist / ".sha256"
    if marker.exists() and marker.read_text().strip() == sha256:
        return
    dist.parent.mkdir(parents=True, exist_ok=True)
    print(f"downloading {url}", flush=True)
    with tempfile.TemporaryDirectory(dir=dist.parent) as tmp:
        archive = pathlib.Path(tmp) / "release.tgz"
        with archive.open("wb") as out, urllib.request.urlopen(url, timeout=300) as resp:
            shutil.copyfileobj(resp, out)
        if (got := sha256_of(archive)) != sha256:
            raise SystemExit(f"{url}: SHA-256 {got}, want {sha256}")
        staging = pathlib.Path(tmp) / "dist"
        with tarfile.open(archive) as tar:
            tar.extractall(staging, filter="data")
        (staging / ".sha256").write_text(sha256 + "\n")
        shutil.rmtree(dist, ignore_errors=True)
        os.replace(staging, dist)


def ensure_quint(specs: pathlib.Path) -> pathlib.Path:
    """Install the Quint version that specs/package-lock.json pins."""
    stamp = specs / "node_modules" / ".lock.sha256"
    want = sha256_of(specs / "package-lock.json")
    if not stamp.exists() or stamp.read_text().strip() != want:
        subprocess.run(["npm", "ci", "--no-audit", "--no-fund", "--ignore-scripts"], cwd=specs, check=True)
        stamp.write_text(want + "\n")
    return specs / "node_modules" / ".bin" / "quint"


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# The process groups that are running, to stop them on Ctrl-C.
running: set[int] = set()
running_lock = threading.Lock()


def stop_all() -> None:
    with running_lock:
        for pid in running:
            try:
                os.killpg(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def run(cmd: list[str], cwd: pathlib.Path, env: dict[str, str], timeout: float) -> tuple[int | None, str]:
    """Run cmd in its own process group, which is killed as a whole on a
    timeout (the model checkers are child processes); the status is then None."""
    proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, start_new_session=True)
    with running_lock:
        running.add(proc.pid)
    try:
        output, _ = proc.communicate(timeout=timeout)
        return proc.returncode, output
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        output, _ = proc.communicate()
        return None, output
    finally:
        with running_lock:
            running.discard(proc.pid)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("manifest", type=pathlib.Path)
    parser.add_argument("--apalache-version", required=True)
    parser.add_argument("--apalache-sha256", required=True)
    parser.add_argument("--quint-home", type=pathlib.Path, required=True)
    parser.add_argument("--install-only", action="store_true", help="install Quint with its simulator and stop")
    parser.add_argument("--only", default="", help="run only the checks whose model file or label contains this text")
    parser.add_argument("--jobs", type=int, default=2, help="checks to run at the same time")
    parser.add_argument("--timeout", type=float, default=900, help="seconds allowed for one check")
    args = parser.parse_args(argv)

    specs = args.manifest.resolve().parent
    checks = parse_manifest(json.loads(args.manifest.read_text()))
    for spec in {c.spec for c in checks}:
        check_temporal([c for c in checks if c.spec == spec], (specs / spec).read_text())
    checks = [c for c in checks if args.only in f"{c.spec} {c.label}"]
    if not checks:
        print(f"no check matches {args.only!r}", file=sys.stderr)
        return 1
    quint = ensure_quint(specs)
    home = args.quint_home.resolve()
    if args.install_only:
        if (platform.system(), platform.machine()) == ("Linux", "x86_64"):
            ensure_release(home / f"rust-evaluator-{EVALUATOR_VERSION}",
                           EVALUATOR_URL.format(version=EVALUATOR_VERSION), EVALUATOR_SHA256)
        return 0
    # Where Quint looks for it.
    ensure_release(home / f"apalache-dist-{args.apalache_version}",
                   APALACHE_URL.format(version=args.apalache_version), args.apalache_sha256)
    env = dict(os.environ, QUINT_HOME=str(home))
    for spec in sorted({c.spec for c in checks}):
        subprocess.run([str(quint), "typecheck", spec], cwd=specs, env=env, check=True)
    # Two servers that start at the same time fail to create this directory.
    (specs / "_apalache-out" / "server").mkdir(parents=True, exist_ok=True)

    def one(check: Check) -> tuple[bool, str, str]:
        start = time.monotonic()
        status, output = run(command(quint, check, free_port(), args.apalache_version), specs, env, args.timeout)
        ok, result = (False, "") if status is None else verdict(check, status, output)
        if not ok:
            result = f"timed out after {args.timeout:g}s" if status is None else "got something else"
        line = f"{check.label}: want {check.expect}, {result} " \
               f"({check.backend}, {time.monotonic() - start:.0f}s)"
        return ok, line, output

    failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(args.jobs, 1)) as pool:
        try:
            for ok, line, output in pool.map(one, checks):
                print(f"{'ok  ' if ok else 'FAIL'} {line}", flush=True)
                if not ok:
                    failed += 1
                    # All of it: a counterexample is hundreds of lines long.
                    print(output, file=sys.stderr, flush=True)
        except KeyboardInterrupt:
            pool.shutdown(wait=False, cancel_futures=True)
            stop_all()
            raise
    print(f"{len(checks) - failed} of {len(checks)} checks ended as expected")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
