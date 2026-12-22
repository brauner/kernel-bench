#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# sleeps.sh RUNS NAME OPT
#
# How long do the two sides of a pipe sleep in read() and write()? A profile only has the
# cycles, not that. Runs the case NAME of real.sh, see there, RUNS times while perf records
# the scheduler's events and prints for each program, per MiB that went through the pipe
#   SLEEPS PROGRAM read|write US_PER_MIB SLEEPS ASLEEP TO_RUN
# US_PER_MIB is the time from its first to its last sleep in the pipe, so with this
# recording. ASLEEP is the time until somebody wakes it up, TO_RUN from then on until it
# runs. Needs root. By hand on a machine.
here=$(cd "$(dirname "$0")" && pwd)
if [ "$1" = _run ]; then
	f= w=
	for c in python3 feed cat; do
		f="$f${f:+ || }prev_comm == \"$c\" || next_comm == \"$c\"" w="$w${w:+ || }comm == \"$c\""
	done
	exec perf record -q -a -g -o $DATA -e sched:sched_switch --filter "$f" \
		-e sched:sched_waking --filter "$w" \
		bash -c "for i in \$(seq $RUNS); do $2 > /dev/null || exit 1; done"
fi
RUNS=$1 NAME=$2 OPT=$3
case $NAME in
python-*) MIB=95.367 ;;
*) MIB=512 ;;
esac
export RUNS DATA=$(mktemp)
trap 'rm -f $DATA $DATA.*' EXIT
COUNT="$here/sleeps.sh _run" "$here/real.sh" $NAME $OPT > $DATA.log 2>&1 || { echo "sleeps: $NAME failed: $(tail -n 3 $DATA.log | tr '\n' ' ')"; exit 1; }
echo "KERNEL $(uname -r)"
perf script -i $DATA -F comm,tid,time,event,trace,ip,sym 2> /dev/null | python3 -c '
import collections, re, sys
mib = float(sys.argv[1])
switch = (re.compile(r"prev_comm=(.*) prev_pid=(\d+) .*prev_state=(\S+) ==> next_comm=(.*) next_pid=(\d+)"),
          re.compile(r"(?:^|\s)(\S+):(\d+) \[\d+\] (\S+) ==> (\S+):(\d+) \["))
waking = (re.compile(r"comm=(.*) pid=(\d+) "), re.compile(r"(?:^|\s)(\S+):(\d+) \["))
def find(which, text):
    return next((m.groups() for m in (r.search(text) for r in which) if m), None)
off, woken, span = {}, {}, {}
s = collections.defaultdict(lambda: [0] * 3)
bad = 0
def event(t, head, stack):
    global bad
    if "sched_waking:" in head:
        g = find(waking, head.split("sched_waking:")[1])
        if not g:
            bad += 1
        elif g[1] in off:
            woken.setdefault(g[1], t)
        return
    g = find(switch, head.split("sched_switch:")[1])
    if not g:
        bad += 1
        return
    comm, prev, state, _, nxt = g
    side = "read" if "anon_pipe_read" in stack else "write" if "anon_pipe_write" in stack else None
    if side and state[0] in "SD":
        off[prev] = (t, comm, side)
        a = span.setdefault((prev, comm, side), [t, t])
        a[1] = t
    if nxt in off:
        t0, comm, side = off.pop(nxt)
        w = woken.pop(nxt, t)
        x = s[comm, side]
        x[0] += 1
        x[1] += w - t0
        x[2] += t - w
head, stack = None, []
for line in sys.stdin:
    if line[0] not in " \t\n" or head is None or re.match(r"\s*\S.*sched_(switch|waking):", line):
        if head:
            event(t, head, stack)
        m = re.search(r"\s(\d+\.\d+):\s", line)
        if not m:
            head = None
            continue
        t, head, stack = float(m[1]) * 1e6, line, []
    elif line.strip():
        stack.append(line.split(None, 1)[1].strip().split("+")[0])
if head:
    event(t, head, stack)
if bad or not s:
    sys.exit("sleeps: %d events not understood, %d kinds of sleeps" % (bad, len(s)))
for (comm, side), (n, asleep, torun) in sorted(s.items(), key=lambda x: x[0][1]):
    us = sum(b - a for (_, c, d), (a, b) in span.items() if (c, d) == (comm, side))
    print("SLEEPS %s %s %.1f %.2f %.1f %.1f" % (comm, side, us / mib, n / mib, asleep / mib, torun / mib))
' $(echo "$MIB * $RUNS" | bc)
