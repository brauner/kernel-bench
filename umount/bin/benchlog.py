# SPDX-License-Identifier: GPL-2.0
"""Parse umount-bench console logs into records.

A log is the serial console of one VM run.  The suites print one record per
line, "KIND key=value ...", timestamps and kernel messages in between:

  TD     tdbench run                 TDP    tdbench run under the function profiler
  SB     scalebench phase            FPROF  one profiled function (tag= names the run)
  PIN    pinbench phase              MEM    memory counters (tag= names the point)
  STRESS the summary of a stress program

Everything else is kept as text (perf report sections, selftest TAP lines,
kernel complaints).  The kernel tag comes from the record's k= field, the file
name SUITE-TAG[-rN].log fills it in for logs without one.
"""
import glob
import os
import re
import statistics

TIMESTAMP = re.compile(r"^\[ *\d+\.\d+\] ")
KV = re.compile(r"(\S+?)=(\S*)")
FILENAME = re.compile(r"^(?P<suite>[a-z]+)-(?P<tag>.+?)(?:-r(?P<round>\d+))?\.log$")
COMPLAINT = re.compile(r"BUG:|WARNING:|Oops|KASAN|UBSAN|Kernel panic|hung task|soft lockup|"
                       r"sleeping function|circular locking|corruption|refcount_t")
# the fields a record must carry to count; console lines torn by a printk are dropped
REQUIRED = {
    "TD": ("m", "w", "kops", "allops", "errors"),
    "TDP": ("m", "w", "kops", "allops", "errors"),
    "SB": ("mode", "N"),
    "PIN": ("mode", "N", "phase"),
    "FPROF": ("tag", "fn", "hits", "us"),
    "MEM": ("tag",),
    "STRESS": ("test", "iters", "hits"),
}
NUMERIC = ("kops", "allops", "ms", "hits", "us", "N", "iters")
KINDS = tuple(REQUIRED)


class Log:
    """One console log: its records, its text and what the file name says."""

    def __init__(self, path):
        self.path = path
        m = FILENAME.match(os.path.basename(path))
        self.suite = m.group("suite") if m else None
        self.tag = m.group("tag") if m else None
        self.round = int(m.group("round")) if m and m.group("round") else 0
        self.kernel = None
        self.ended = False
        self.complaints = []
        self.records = []
        self.garbled = 0
        self.text = []
        self._parse()

    @staticmethod
    def _valid(kind, d):
        if any(f not in d for f in REQUIRED[kind]):
            return False
        try:
            for f in NUMERIC:
                if f in d:
                    float(d[f])
        except ValueError:
            return False
        return not d["k"].startswith("[")

    def _parse(self):
        with open(self.path, errors="replace") as f:
            for raw in f:
                line = TIMESTAMP.sub("", raw.rstrip("\n"))
                kind, _, rest = line.partition(" ")
                if kind in KINDS:
                    d = dict(KV.findall(rest))
                    d.setdefault("k", self.tag or "?")
                    d["_round"] = self.round
                    if self._valid(kind, d):
                        self.records.append((kind, d))
                    else:
                        self.garbled += 1
                elif "===== BENCH START" in line:  # BIOS escape codes may precede it
                    d = dict(KV.findall(line[line.index("===== BENCH START"):]))
                    self.kernel = d.get("kernel")
                    self.suite = self.suite or d.get("suite")
                    self.tag = self.tag or d.get("k")
                elif "===== BENCH END" in line:
                    self.ended = True
                else:
                    self.text.append(line)
                    if COMPLAINT.search(line):
                        self.complaints.append(line)

    def of(self, kind):
        return [d for k, d in self.records if k == kind]


def load(rundir, suite=None):
    """All logs of a run directory (or one file), oldest round first."""
    paths = [rundir] if os.path.isfile(rundir) else sorted(glob.glob(os.path.join(rundir, "*.log")))
    logs = [Log(p) for p in paths if os.path.basename(p) != "matrix.log"]
    if suite:
        logs = [l for l in logs if l.suite == suite]
    return sorted(logs, key=lambda l: (l.round, l.path))


def kernel_order(logs, rundir=None, explicit=None):
    """Column order: --kernels, else matrix.log's kernel lines, else first appearance."""
    if explicit:
        return [k for k in explicit.split(",") if k]
    order = []
    matrix = os.path.join(rundir, "matrix.log") if rundir and os.path.isdir(rundir) else None
    if matrix and os.path.exists(matrix):
        with open(matrix) as f:
            for line in f:
                if line.startswith("# kernel "):
                    tag = line.split()[2]
                    if tag not in order:
                        order.append(tag)
    for log in logs:
        for _, d in log.records:
            if d["k"] not in order:
                order.append(d["k"])
    return order


def records(logs, kind):
    return [d for log in logs for d in log.of(kind)]


def group(recs, key):
    """{key(record): [records]} in first-seen order."""
    out = {}
    for d in recs:
        out.setdefault(key(d), []).append(d)
    return out


def summary(values):
    """(median, n, min, max) of a list of floats."""
    return statistics.median(values), len(values), min(values), max(values)


def cell(values, base=None, width=30, digits=2):
    """'  6.36 n=15 [6.3..6.5] +0.2%' padded to width; '-' when empty."""
    if not values:
        return "-".center(width)
    med, n, lo, hi = summary(values)
    s = f"{med:8.{digits}f}"
    if n > 1:
        s += f" n={n} [{lo:.{max(digits - 1, 0)}f}..{hi:.{max(digits - 1, 0)}f}]"
    if base is not None and base:
        s += f" {100 * (med - base) / base:+.1f}%"
    return s.ljust(width)
