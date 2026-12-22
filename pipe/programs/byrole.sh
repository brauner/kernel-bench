#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# byrole.sh PROGRAM ARGS...
#
# Where does each side of a pipe spend its cycles? Runs a program of pipe-bench once
# under perf record with call chains and sorts its tasks by what they do with the pipe:
# a task is a reader, a writer or a splicer by the system call that most of its samples
# are in. Prints, in cycles per MiB that went through the pipe,
#   ROLE NAME TASKS CYCLES			all cycles of these tasks, in the kernel and outside
#   RFUNC NAME SELF WITH_CALLEES FUNCTION	a function of them. One that is called by
#						itself or by another one of the same name counts once.
#   UNDER NAME OUTER FUNCTION CYCLES		FUNCTION with its callees where it runs inside
#						of OUTER, for what a writer does with the pipe
#						locked and without
# Of real.sh only the part that is timed counts, NAME and OPT as there. Other programs
# say "RESULT us_per_MiB": the MiB are what moves at that speed in the time that was
# recorded, without the first half second. If the machine has no cycle counter (some
# guests) the samples come from the CPU clock and the numbers are ns of CPU time; the
# first line says which: EVENT cycles|cpu-clock. Needs root. By hand on a machine.
#   RUN NAME VALUE				what the program said about this run, its
#						"RESULT" and "ALSO" lines: a run under perf
#						isn't the timed one, in a guest least of all
here=$(cd "$(dirname "$0")" && pwd)
if [ "$1" = _run ]; then
	exec perf record -q -F 15000 -g -e $EVENT -o $DATA bash -c "$2"
fi
export DATA=$(mktemp) EVENT=cycles
out=$(mktemp)
trap 'rm -f $DATA $out' EXIT
perf stat -e cycles true > /dev/null 2>&1 && ! perf stat -e cycles true 2>&1 | grep -q "not supported\|not counted" || EVENT=cpu-clock
if [ "$1" = real.sh ]; then
	case $2 in
	python-read-4k) mib=953.674 ;;
	python-read-64k|python-read-1m) mib=1907.349 ;;
	python-*) mib=95.367 ;;
	*) mib=512 ;;
	esac
	REPORT=1 COUNT="$here/byrole.sh _run" "$here/real.sh" "${@:2}" > $out 2>&1 || { echo "byrole: $(tail -n 2 $out | tr '\n' ' ')"; exit 1; }
else
	# Three seconds whatever the session says: more samples.
	SECS=3 perf record -q -D 500 -F 15000 -g -e $EVENT -o $DATA "$here/$1" "${@:2}" > $out 2>&1 || { echo "byrole: $(tail -n 2 $out | tr '\n' ' ')"; exit 1; }
	mib=$(awk '$1 == "RESULT" && $2 == "us_per_MiB" {print "at " $3; exit}' $out)
	[ -n "$mib" ] || { echo "byrole: $1 says no us_per_MiB: $(tail -n 2 $out | tr '\n' ' ')"; exit 1; }
fi
echo "EVENT $EVENT"
awk '$1 == "RESULT" || $1 == "ALSO" {print "RUN", $2, $3}' $out
perf script -i $DATA -F tid,time,period,ip,sym 2> /dev/null | python3 -c '
import collections, sys
mib = sys.argv[1:]
READ = {"__x64_sys_read", "ksys_read", "__x64_sys_readv", "anon_pipe_read", "pipe_read"}
WRITE = {"__x64_sys_write", "ksys_write", "__x64_sys_writev", "anon_pipe_write", "pipe_write"}
SPLICE = {"__x64_sys_splice", "do_splice", "__x64_sys_vmsplice", "__x64_sys_sendfile64", "__x64_sys_tee"}
OUTER = ("anon_pipe_prefill_and_lock", "anon_pipe_write_locked", "anon_pipe_write_unlocked", "anon_pipe_read_unlocked", "pipe_copy_claimed", "anon_pipe_write", "anon_pipe_read")
INNER = ("alloc_pages_noprof", "__alloc_pages_noprof", "alloc_pages_mpol", "copy_page_from_iter", "_copy_from_iter", "copy_page_to_iter", "_copy_to_iter", "native_queued_spin_lock_slowpath", "__pv_queued_spin_lock_slowpath", "__free_pages", "free_unref_page", "__folio_put", "try_to_wake_up")
samples, t0, t1 = [], None, None
tid, period, stack, when = None, 0, [], 0.0
def done():
    if tid is not None:
        samples.append((tid, period, stack))
for line in sys.stdin:
    if not line.strip():
        done(); tid, stack = None, []
    elif line[0] not in " \t" or tid is None:
        done()
        t = line.split()
        tid, when, period, stack = t[0], float(t[1].rstrip(":")), int(t[2].rstrip(":")), []
        t0 = when if t0 is None else min(t0, when)
        t1 = when if t1 is None else max(t1, when)
    else:
        t = line.split(None, 1)
        stack.append(t[1].strip().split("+")[0].replace(" ", "_") if len(t) > 1 else "?")
done()
if not samples:
    sys.exit("byrole: no samples")
if mib[0] == "at":
    mib = (t1 - t0) * 1e6 / float(mib[1])
else:
    mib = float(mib[0])
votes = collections.defaultdict(collections.Counter)
for tid, period, stack in samples:
    s = set(stack)
    votes[tid]["reader" if s & READ else "writer" if s & WRITE else "splicer" if s & SPLICE else "other"] += period
def role(tid):
    v = votes[tid]
    best = max(("reader", "writer", "splicer"), key=lambda r: v[r])
    return best if v[best] else "other"
total, own, incl, under, tasks = collections.Counter(), collections.Counter(), collections.Counter(), collections.Counter(), collections.defaultdict(set)
for tid, period, stack in samples:
    r = role(tid)
    tasks[r].add(tid)
    total[r] += period
    if stack:
        own[r, stack[0]] += period
    for f in set(stack):
        incl[r, f] += period
    for f in INNER:
        if f in stack:
            # The innermost of the outer functions that this one runs in: the stack starts at the leaf.
            i = stack.index(f)
            o = next((x for x in stack[i:] if x in OUTER), None)
            if o:
                under[r, o, f] += period
print("MIB %.1f" % mib)
for r, n in total.most_common():
    print("ROLE %s %d %.0f" % (r, len(tasks[r]), n / mib))
    for (d, f), v in incl.most_common():
        if d == r and v / mib >= 300:
            print("RFUNC %s %.0f %.0f %s" % (r, own[r, f] / mib, v / mib, f))
for (r, o, f), v in sorted(under.items()):
    if v / mib >= 100:
        print("UNDER %s %s %s %.0f" % (r, o, f, v / mib))
' $mib
