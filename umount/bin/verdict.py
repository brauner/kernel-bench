#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Slower, faster or equal: one line per benchmark cell of a run, with the percentage.

  verdict.py RUNDIR... [--base TAG] [--other TAG] [--threshold PCT]

Throughput cells (TD records, kops/s) count higher as faster, scale cells
(SB records, milliseconds per phase) count lower as faster.  A cell is
equal when the other kernel's median is within PCT of the base's (default
2) or when the two medians each lie inside the other kernel's min..max
spread.  Single-run cells (n=1) have no spread and are marked as such.
"""
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import benchlog  # noqa: E402
from report import MODES, SCALE_MODES, rank  # noqa: E402


def cells(rundir):
    """(run, kind, mode, cell, sortkey, kernel, value, direction) for every record of a run."""
    logs = benchlog.load(rundir)
    run = os.path.basename(rundir.rstrip("/"))
    out = []
    for d in benchlog.records(logs, "TD"):
        w = int(d["w"])
        out.append((run, "throughput", d["m"], f"w={w}", (rank(d["m"], MODES), w, ""), d["k"], float(d["kops"]), "higher"))
    for d in benchlog.records(logs, "SB"):
        if "phase" not in d:
            continue
        n, k = int(d["N"]), int(d.get("K", 0))
        cell = f"N={n}" + (f" K={k}" if k else "") + f" {d['phase']}"
        out.append((run, "scale", d["mode"], cell, (rank(d["mode"], SCALE_MODES), n, k, d["phase"]), d["k"], float(d["ms"]), "lower"))
    return out


def verdict(base, other, direction, threshold):
    bmed, bn, blo, bhi = benchlog.summary(base)
    omed, on, olo, ohi = benchlog.summary(other)
    delta = 100 * (omed - bmed) / bmed if bmed else 0.0
    inside = bn > 1 and on > 1 and blo <= omed <= bhi and olo <= bmed <= ohi
    if abs(delta) <= threshold or inside:
        v = "equal"
    elif (delta > 0) == (direction == "higher"):
        v = "faster"
    else:
        v = "slower"
    return delta, v, (bmed, bn, blo, bhi), (omed, on, olo, ohi)


def fmt(s, digits):
    med, n, lo, hi = s
    if n > 1:
        return f"{med:.{digits}f} [{lo:.{digits}f}..{hi:.{digits}f}] n={n}"
    return f"{med:.{digits}f} n=1"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rundirs", nargs="+")
    ap.add_argument("--base", default=None, help="baseline kernel tag (default: first of the first run)")
    ap.add_argument("--other", default=None, help="the kernel to judge (default: the second tag)")
    ap.add_argument("--threshold", type=float, default=2.0, help="percent within which a cell is equal (default 2)")
    a = ap.parse_args()

    recs = [r for rd in a.rundirs for r in cells(rd)]
    tags = []
    for r in recs:
        if r[5] not in tags:
            tags.append(r[5])
    base = a.base or (tags[0] if tags else None)
    other = a.other or next((t for t in tags if t != base), None)
    if not base or not other:
        sys.exit("need two kernels, found: " + ", ".join(tags))

    groups = benchlog.group(recs, lambda r: (r[0], r[1], r[2], r[3], r[4], r[7]))
    order = {rd: i for i, rd in enumerate(os.path.basename(x.rstrip("/")) for x in a.rundirs)}
    rows = []
    for key in sorted(groups, key=lambda k: (order.get(k[0], 99), k[4])):
        run, kind, mode, cell, _, direction = key
        vals = benchlog.group(groups[key], lambda r: r[5])
        b = [r[6] for r in vals.get(base, [])]
        o = [r[6] for r in vals.get(other, [])]
        if not b or not o:
            continue
        delta, v, bs, os_ = verdict(b, o, direction, a.threshold)
        rows.append((run, mode, cell, kind, bs, os_, delta, v))

    unit = {"throughput": "kops/s", "scale": "ms"}
    print(f"{other} against {base}: faster/slower/equal per cell, equal within {a.threshold:g}% or inside "
          f"each other's spread; throughput in kops/s (higher is faster), scale phases in ms (lower is faster)\n")
    print(f"{'run':<10}{'mode':<18}{'cell':<28}{base:>30}{other:>30}{'delta':>9}  verdict")
    last = None
    for run, mode, cell, kind, bs, os_, delta, v in rows:
        if last and last != (run, mode):
            print()
        last = (run, mode)
        digits = 2 if kind == "throughput" else 1
        print(f"{run:<10}{mode:<18}{cell:<28}{fmt(bs, digits):>30}{fmt(os_, digits):>30}{delta:>+8.1f}%  {v}")
    tally = {v: sum(1 for r in rows if r[7] == v) for v in ("faster", "slower", "equal")}
    print(f"\ntally: {len(rows)} cells, {tally['faster']} faster, {tally['slower']} slower, {tally['equal']} equal")
    for v in ("faster", "slower"):
        lst = sorted((r for r in rows if r[7] == v), key=lambda r: -abs(r[6]))
        if lst:
            print(f"{v}: " + ", ".join(f"{r[0]}/{r[1]}/{r[2]} {r[6]:+.1f}%" + (" (n=1)" if r[5][1] == 1 else "") for r in lst))
    single = [r for r in rows if r[7] != "equal" and r[5][1] == 1]
    if single:
        print(f"note: {len(single)} of the non-equal cells are single runs (n=1), where a 10..16% swing between runs of the same kernel is known")


if __name__ == "__main__":
    main()
