#!/usr/bin/env python3
"""Compare the complete state graph of each Lean instance with that of its Quint twin.

For every instance of specs/checks.json, TLC dumps the graph of the TLA+ that Quint
compiles the model to, and `lake exe parity` prints the graph of the Lean model. The two
must have the same states, with every field, and the same transitions.
Needs the tools of make test-quint. Goes away with Quint.
"""
import argparse
import concurrent.futures
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
TOKEN = re.compile(r'\s*(<<|>>|\|->|:>|@@|"[^"]*"|-?\d+|\w+|[\[\]{}(),])')
NODE = re.compile(r'^(-?\d+) \[label="((?:[^"\\]|\\.)*)"', re.M)
EDGE = re.compile(r'^(-?\d+) -> (-?\d+)', re.M)


def parse(text: str):
    """A TLA+ value as Python data: records as dicts, sets as sorted lists, variants as their tag."""
    tokens = TOKEN.findall(text)
    pos = 0

    def value():
        nonlocal pos
        tok = tokens[pos]
        pos += 1
        if tok == "<<":
            return items(">>")
        if tok == "{":
            return sorted(items("}"))
        if tok == "(":  # a function: k :> v @@ k :> v
            out = {}
            while True:
                key = value()
                assert tokens[pos] == ":>", tokens[pos]
                pos += 1
                out[key] = value()
                pos += 1
                if tokens[pos - 1] == ")":
                    return [out[k] for k in sorted(out)]
        if tok == "[":
            out = {}
            while True:
                key = tokens[pos]
                assert tokens[pos + 1] == "|->"
                pos += 2
                out[key] = value()
                pos += 1
                if tokens[pos - 1] == "]":
                    break
            if len(out) == 1 and isinstance(only := next(iter(out.values())), dict) and only == {"tag": "UNIT"}:
                return next(iter(out)).lower()
            return out
        if tok in ("TRUE", "FALSE"):
            return tok == "TRUE"
        return tok[1:-1] if tok[0] == '"' else int(tok)

    def items(close):
        nonlocal pos
        out = []
        while tokens[pos] != close:
            out.append(value())
            if tokens[pos] == ",":
                pos += 1
        pos += 1
        return out

    return value()


def canonical(state) -> str:
    return json.dumps(state, sort_keys=True)


def lean_state(line: str) -> str:
    s = json.loads(line)
    for r in s["written"] if "written" in s else []:
        if "kind" in r:
            r["events"].sort()
    lower = lambda v: {k: lower(x) for k, x in v.items()} if isinstance(v, dict) else \
        [lower(x) for x in v] if isinstance(v, list) else v.lower() if isinstance(v, str) else v
    return canonical(lower(s))


def quint_state(text: str) -> str:
    text = re.sub(r"\\n", " ", text).replace('\\"', '"').replace("\\\\", "\\")
    s = parse(text.split(" = ", 1)[1])
    if "named" in s:  # events that have not happened yet, which Lean leaves out
        assert not any(s["named"][s["counted"]:])
        s["named"] = s["named"][:s["counted"]]
    return canonical(s)


def compare(model: str, main: str, jar: str, env: dict) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        tla = subprocess.run(
            [str(ROOT / "specs/node_modules/.bin/quint"), "compile", "--target", "tlaplus", "--main", main,
             "--server-endpoint", f"127.0.0.1:{20000 + os.getpid() % 20000}", model + ".qnt"],
            cwd=ROOT / "specs", env=env, capture_output=True, text=True, check=True).stdout
        (tmp / f"{main}.tla").write_text(tla[tla.index("-----"):])
        (tmp / f"{main}.cfg").write_text("INIT q_init\nNEXT q_step\nCHECK_DEADLOCK FALSE\n")
        subprocess.run(["java", "-Xmx3g", "-cp", jar, "tlc2.TLC", "-dump", "dot", "g.dot", "-config", f"{main}.cfg",
                        f"{main}.tla"], cwd=tmp, capture_output=True, text=True, check=True)
        dot = (tmp / "g.dot").read_text()
    quint = {i: quint_state(label) for i, label in NODE.findall(dot)}
    lines = subprocess.run([str(ROOT / "lean/.lake/build/bin/parity"), model, main],
                           capture_output=True, text=True, check=True).stdout.split("\n")
    gap = lines.index("")
    lean = [lean_state(line) for line in lines[:gap]]
    # Joined rounds stutter in collective_round.qnt; stuttering is implicit in Lean.
    stutter = model == "collective_round"
    edges_q = {(quint[a], quint[b]) for a, b in EDGE.findall(dot) if not (stutter and a == b)}
    edges_l = {(lean[int(a)], lean[int(b)]) for a, b in (line.split() for line in lines[gap + 1:] if line)}
    states_q, states_l = set(quint.values()), set(lean)
    same = states_q == states_l and edges_q == edges_l and len(states_l) == len(lean) and len(states_l) > 1
    text = f"{model} {main}: {len(states_q)} / {len(states_l)} states, {len(edges_q)} / {len(edges_l)} transitions"
    if not same:
        for what, a, b in (("states", states_q, states_l), ("transitions", edges_q, edges_l)):
            text += f"\n  {what}: {len(a - b)} only in Quint, {len(b - a)} only in Lean"
            for only in (a - b, b - a):
                if only:
                    text += f"\n    {min(only)}"
    return same, text


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--jar", required=True, help="the apalache.jar, which contains TLC")
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("only", nargs="*", help="MODEL or MODEL:INSTANCE")
    args = ap.parse_args()
    env = dict(os.environ, QUINT_HOME=str(ROOT / ".cache/quint"))
    jobs = []
    for spec in json.loads((ROOT / "specs/checks.json").read_text())["models"]:
        model = spec["spec"].removesuffix(".qnt")
        for name in dict.fromkeys(c["main"] for c in spec["checks"]):
            if not args.only or model in args.only or f"{model}:{name}" in args.only:
                jobs.append((model, name, str(pathlib.Path(args.jar).resolve()), env))
    with concurrent.futures.ProcessPoolExecutor(args.jobs) as pool:
        ok = True
        for same, text in pool.map(compare, *zip(*jobs)):
            print("same     " if same else "DIFFERENT", text, flush=True)
            ok = ok and same
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
