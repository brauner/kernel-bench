#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# bytask.sh RUNS NAME OPT
#
# Where does each side of a pipe spend its time? Runs the case NAME of real.sh, see
# there, RUNS times under perf record with call chains and prints for the tasks of
# each program
#   TASK PROGRAM CYCLES_PER_MIB
#   FUNC PROGRAM SELF WITH_CALLEES NAME
# in cycles per MiB that went through the pipe. A function that is called by itself
# or by another one of the same name counts once. Needs root. By hand on a machine.
here=$(cd "$(dirname "$0")" && pwd)
if [ "$1" = _run ]; then
	exec perf record -q -F 15000 -g -e cycles -o $DATA bash -c "for i in \$(seq $RUNS); do $2 > /dev/null || exit 1; done"
fi
RUNS=$1 NAME=$2 OPT=$3
case $NAME in
python-*) MIB=95.367 ;;
*) MIB=512 ;;
esac
export RUNS DATA=$(mktemp)
trap 'rm -f $DATA' EXIT
COUNT="$here/bytask.sh _run" "$here/real.sh" $NAME $OPT || { echo "bytask: $NAME failed"; exit 1; }
echo "KERNEL $(uname -r)"
perf script -i $DATA -F comm,period,ip,sym 2> /dev/null | python3 -c '
import collections, sys
mib = float(sys.argv[1])
total, own, incl = collections.Counter(), collections.Counter(), collections.Counter()
comm, period, stack = None, 0, []
def done():
    if comm is None:
        return
    total[comm] += period
    if stack:
        own[comm, stack[0]] += period
    for f in set(stack):
        incl[comm, f] += period
for line in sys.stdin:
    if not line.strip():
        done()
        comm, stack = None, []
    elif line[0] not in " \t" or comm is None:
        done()
        t = line.split()
        comm, period, stack = " ".join(t[:-1]), int(t[-1].rstrip(":")), []
    else:
        t = line.split(None, 1)
        stack.append(t[1].strip().split("+")[0].replace(" ", "_") if len(t) > 1 else "?")
done()
for c, n in total.most_common(4):
    print("TASK %s %.0f" % (c, n / mib))
    for (d, f), v in incl.most_common():
        if d == c and v / mib >= 200:
            print("FUNC %s %.0f %.0f %s" % (c, own[c, f] / mib, v / mib, f))
' $(echo "$MIB * $RUNS" | bc)
