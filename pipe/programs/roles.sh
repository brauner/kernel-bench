#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# roles.sh PROGRAM ARGS...
#
# Where does each task of manytasks spend its time? Runs it once under perf record with
# call chains. For each task, in the order in which they were started (the first one is
# the program itself, which only waits):
#   TASK N TID CPU SHARE		the CPU it ran on most and its share of all cycles
#   FUNC N SELF WITH_CALLEES NAME	in % of the cycles of this task
# Needs root. By hand on a machine.
here=$(cd "$(dirname "$0")" && pwd)
data=$(mktemp)
trap 'rm -f $data' EXIT
perf record -q -D 600 -F 10000 -g -e cycles --sample-cpu -o $data "$here/$1" "${@:2}" | sed 's/^/RUN /'
perf script -i $data -F tid,cpu,period,ip,sym 2> /dev/null | python3 -c '
import collections, re, sys
total, cpus, own, incl = collections.Counter(), collections.defaultdict(collections.Counter), collections.Counter(), collections.Counter()
tid, period, stack = None, 0, []
def done():
    if tid is None:
        return
    total[tid] += period
    if stack:
        own[tid, stack[0]] += period
    for f in set(stack):
        incl[tid, f] += period
head = re.compile(r"^\s*(\d+)\s+\[(\d+)\]\s+(\d+)")
for line in sys.stdin:
    m = head.match(line)
    if m:
        done()
        tid, period, stack = int(m.group(1)), int(m.group(3)), []
        cpus[tid][int(m.group(2))] += period
    elif line.strip() and tid is not None:
        t = line.split(None, 1)
        stack.append(t[1].strip().split("+")[0].replace(" ", "_") if len(t) > 1 else "?")
done()
everything = sum(total.values())
for n, t in enumerate(sorted(total)):
    print("TASK %d %d %d %.1f%%" % (n, t, cpus[t].most_common(1)[0][0], 100 * total[t] / everything))
    for (d, f), v in incl.most_common():
        if d == t and v >= 0.01 * total[t]:
            print("FUNC %d %.1f %.1f %s" % (n, 100 * own[t, f] / total[t], 100 * v / total[t], f))
'
