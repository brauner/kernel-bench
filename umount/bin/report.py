#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Tabulate the logs of an umount-bench run directory.

  report.py RUNDIR [--kernels TAG,TAG,...] [--suite NAME] [--base TAG] [--all-phases]

The first kernel (of --kernels, of matrix.log, or of first appearance) is the
baseline every delta refers to.  Sections appear for the records the logs
contain: throughput (TD) with the per-operation profiler figures (TDP+FPROF),
scale phases (SB), profiled scale tags (FPROF), pinned memory (PIN), memory
counters (MEM), perf report sections and selftest results, and last the run
summary with the kernel complaints.
"""
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import benchlog  # noqa: E402

MODES = ["nsdeath", "nsuserns", "dissolveflat", "dissolvechain", "dissolveone", "dissolveheld",
         "dissolvechainheld", "mountumount", "lazytree", "detachlocked"]
SCALE_MODES = ["bind", "sbmount", "nsdeath", "held", "detach", "propns", "overlap", "time"]
FUNCTIONS = ["umount_tree", "propagate_umount", "namespace_unlock", "dissolve_on_fput",
             "synchronize_rcu_expedited", "mntput_no_expire_slowpath",
             "mntput_final_locked", "mntput_unmounted",
             "mnt_get_count", "vacate_mount", "vacant_mount_released", "vacant_mount_put",
             "free_vacant_mount", "cleanup_mnt", "shrink_dentry_list", "copy_tree", "clone_mnt"]


def rank(name, order):
    return (order.index(name), name) if name in order else (len(order), name)


def head(title):
    print(f"\n===== {title}")


def throughput(logs, kernels, base):
    td = benchlog.group(benchlog.records(logs, "TD"), lambda d: (d["m"], int(d["w"])))
    if not td:
        return
    head("throughput: kops/s, median of n runs [min..max], delta vs " + base)
    width = 32
    print(f"{'mode':<18}{'w':>3} | " + " | ".join(k.center(width) for k in kernels))
    for (m, w) in sorted(td, key=lambda k: (rank(k[0], MODES), k[1])):
        by_k = benchlog.group(td[(m, w)], lambda d: d["k"])
        vals = {k: [float(d["kops"]) for d in by_k.get(k, [])] for k in kernels}
        b = benchlog.summary(vals[base])[0] if vals.get(base) else None
        print(f"{m:<18}{w:>3} | " + " | ".join(
            benchlog.cell(vals[k], None if k == base else b, width) for k in kernels))
    bad = [(d["k"], d["m"], d["w"], d["errors"], d.get("wexit", "0")) for d in benchlog.records(logs, "TD")
           if int(d["errors"]) or int(d.get("wexit", 0))]
    if bad:
        print(f"runs with failed operations or workers: {bad[:10]}{' ...' if len(bad) > 10 else ''}")
    profiled(logs, kernels, "TDP")


def profiled(logs, kernels, anchor_kind):
    """Per-operation function profiler figures: FPROF lines joined to the TDP record of their mode."""
    anchors = benchlog.group(benchlog.records(logs, anchor_kind), lambda d: (d["m"], d["k"]))
    fprof = benchlog.group(benchlog.records(logs, "FPROF"), lambda d: (d["tag"], d["k"]))
    if not anchors:
        return
    head("function profiler: calls and microseconds per operation (single worker, profiler on)")
    for m in sorted({m for m, _ in anchors}, key=lambda m: rank(m, MODES)):
        ks = [k for k in kernels if (m, k) in anchors]
        ops = {k: sum(int(d["allops"]) for d in anchors[(m, k)]) for k in ks}
        kops = {k: benchlog.summary([float(d["kops"]) for d in anchors[(m, k)]])[0] for k in ks}
        print(f"\n--- {m}   (kops with the profiler on: " + ", ".join(f"{k} {kops[k]:.2f}" for k in ks) + ")")
        print(f"{'function':<28}" + "".join(f"{k + ' calls/op':>18}{'us/op':>9}" for k in ks))
        fns = {d["fn"] for k in ks for d in fprof.get((m, k), [])}
        for fn in sorted(fns, key=lambda f: rank(f, FUNCTIONS)):
            row = f"{fn:<28}"
            for k in ks:
                hits = sum(int(d["hits"]) for d in fprof.get((m, k), []) if d["fn"] == fn)
                us = sum(float(d["us"]) for d in fprof.get((m, k), []) if d["fn"] == fn)
                row += f"{hits / ops[k]:18.2f}{us / ops[k]:9.2f}" if hits and ops[k] else f"{'-':>18}{'':>9}"
            print(row)


def scale(logs, kernels, base, all_phases):
    sb = [d for d in benchlog.records(logs, "SB") if "phase" in d]
    if not sb:
        return
    fails = [d for d in benchlog.records(logs, "SB") if "phase" not in d]
    rows = benchlog.group(sb, lambda d: (d["mode"], int(d["N"]), int(d.get("K", 0)), d["phase"]))
    width = 28
    head("scale: milliseconds per phase, median of n runs [min..max], delta vs " + base)
    print(f"{'mode':<8}{'N':>9}{'K':>8}  {'phase':<14}" + "".join(k.center(width) for k in kernels))
    last = None
    for key in sorted(rows, key=lambda k: (rank(k[0], SCALE_MODES), k[1], k[2], k[3])):
        mode, n, kk, phase = key
        if phase == "create-mkdir" and not all_phases:
            continue
        by_k = benchlog.group(rows[key], lambda d: d["k"])
        vals = {k: [float(d["ms"]) for d in by_k.get(k, [])] for k in kernels}
        b = benchlog.summary(vals[base])[0] if vals.get(base) else None
        if last and last != mode:
            print()
        last = mode
        print(f"{mode:<8}{n:>9}{kk:>8}  {phase:<14}" + "".join(
            benchlog.cell(vals[k], None if k == base else b, width, 1) for k in kernels))
    if fails:
        print("\nfailed phases: " + "; ".join(f"{d['k']} {d['mode']} N={d['N']}" for d in fails[:10]))


def profiled_tags(logs, kernels):
    """FPROF lines whose tag is not a tdbench mode: scale phases, heldprof runs."""
    modes = {d["m"] for d in benchlog.records(logs, "TDP")}
    fprof = [d for d in benchlog.records(logs, "FPROF") if d["tag"] not in modes]
    if not fprof:
        return
    head("function profiler: calls and milliseconds during a tagged run")
    by_tag = benchlog.group(fprof, lambda d: d["tag"])
    for tag in sorted(by_tag):
        ks = [k for k in kernels if any(d["k"] == k for d in by_tag[tag])]
        print(f"\n--- {tag}")
        print(f"{'function':<28}" + "".join(f"{k + ' calls':>16}{'ms':>9}{'us/call':>9}" for k in ks))
        fns = {d["fn"] for d in by_tag[tag]}
        for fn in sorted(fns, key=lambda f: rank(f, FUNCTIONS)):
            row = f"{fn:<28}"
            for k in ks:
                hits = sum(int(d["hits"]) for d in by_tag[tag] if d["k"] == k and d["fn"] == fn)
                us = sum(float(d["us"]) for d in by_tag[tag] if d["k"] == k and d["fn"] == fn)
                row += f"{hits:>16d}{us / 1e3:9.1f}{us / hits:9.2f}" if hits else f"{'-':>16}{'':>18}"
            print(row)


def pinned(logs, kernels):
    pin = benchlog.records(logs, "PIN")
    if not pin:
        return
    head("pinned memory: what a held root keeps (pinbench)")
    fields = ["mnt_cache", "shmem_inode", "dentry", "slab_kb", "sunreclaim_kb", "percpu_kb", "usop", "errors"]
    print(f"{'kernel':<10}{'mode':<7}{'N':>8} {'phase':<9}" + "".join(f"{f:>14}" for f in fields))
    for k in kernels:
        for d in pin:
            if d["k"] == k:
                print(f"{k:<10}{d['mode']:<7}{int(d['N']):>8} {d['phase']:<9}" + "".join(f"{d.get(f, ''):>14}" for f in fields))


def memory(logs, kernels):
    mem = benchlog.records(logs, "MEM")
    if not mem:
        return
    head("memory counters")
    fields = ["memfree_kb", "slab_kb", "percpu_kb", "mnt_cache"]
    print(f"{'kernel':<10}{'tag':<14}" + "".join(f"{f:>14}" for f in fields))
    for k in kernels:
        for d in mem:
            if d["k"] == k:
                print(f"{k:<10}{d['tag']:<14}" + "".join(f"{d.get(f, ''):>14}" for f in fields))


def stress(logs, kernels):
    st = benchlog.records(logs, "STRESS")
    if not st:
        return
    head("stress: correctness reproducers (hits are failures)")
    print(f"{'kernel':<10}{'test':<16}{'iters':>8}{'hits':>8}  other")
    for k in kernels:
        for d in st:
            if d["k"] == k:
                other = " ".join(f"{f}={v}" for f, v in d.items() if f not in ("k", "test", "iters", "hits", "_round"))
                print(f"{k:<10}{d['test']:<16}{d['iters']:>8}{d['hits']:>8}  {other}")


def text_sections(logs, kernels):
    """perf report sections, selftest TAP lines and stress progress, per kernel in column order."""
    perf = re.compile(r"^(===== PERF|-----|\s+[0-9.]+%|perf version|\[k\])")
    tap = re.compile(r"^(=== (BEGIN|END)|ok |not ok |# Totals|# SKIP|--- loop devices)")
    progress = re.compile(r"^[a-z_]+: ")
    for k in kernels:
        for log in logs:
            if log.tag != k and not any(d["k"] == k for _, d in log.records):
                continue
            lines = [l for l in log.text if perf.match(l)]
            if any(l.startswith("===== PERF") for l in lines):
                head(f"perf: {k} ({os.path.basename(log.path)})")
                print("\n".join(lines))
            lines = [l for l in log.text if tap.match(l)]
            if any(l.startswith("=== BEGIN") for l in lines):
                head(f"selftests: {k} ({os.path.basename(log.path)})")
                print("\n".join(lines))
            if log.of("STRESS"):
                head(f"stress progress: {k} ({os.path.basename(log.path)})")
                print("\n".join(l for l in log.text if progress.match(l)))


def runs(logs):
    head("runs")
    print(f"{'log':<40}{'kernel':<30}{'ended':>6}{'records':>9}{'garbled':>9}{'complaints':>12}")
    for log in logs:
        print(f"{os.path.basename(log.path):<40}{log.kernel or '?':<30}{'yes' if log.ended else 'NO':>6}"
              f"{len(log.records):>9}{log.garbled:>9}{len(log.complaints):>12}")
    for log in logs:
        for line in log.complaints[:5]:
            print(f"  {os.path.basename(log.path)}: {line[:160]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rundir", help="directory of logs (or one log)")
    ap.add_argument("--kernels", help="column order, comma separated (default: matrix.log, then first appearance)")
    ap.add_argument("--suite", help="only the logs of this suite")
    ap.add_argument("--base", help="baseline kernel (default: the first column)")
    ap.add_argument("--all-phases", action="store_true", help="include the create-mkdir phases of scalebench")
    args = ap.parse_args()

    logs = benchlog.load(args.rundir, args.suite)
    if not logs:
        sys.exit(f"no logs in {args.rundir}")
    kernels = benchlog.kernel_order(logs, args.rundir, args.kernels)
    if not kernels:
        sys.exit("no records in the logs")
    base = args.base or kernels[0]
    if base not in kernels:
        sys.exit(f"baseline {base} is not one of {kernels}")
    throughput(logs, kernels, base)
    scale(logs, kernels, base, args.all_phases)
    profiled_tags(logs, kernels)
    pinned(logs, kernels)
    memory(logs, kernels)
    stress(logs, kernels)
    text_sections(logs, kernels)
    runs(logs)


if __name__ == "__main__":
    main()
