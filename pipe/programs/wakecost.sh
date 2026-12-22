#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# wakecost.sh OUT RUNS NAME OPT
#
# What does it cost the reader to wake up the writer? Runs the case NAME of real.sh,
# see there, and leaves what comes out in the directory OUT, for wakecost.py:
#   time-NAME-N.gz     the function graph tracer on try_to_wake_up(): how long every
#                      call took, RUNS times. And on kill_fasync(), which every read()
#                      calls after its wakeups and which only looks at a pointer
#                      here: the time it seems to take is what the tracer adds. Those
#                      right after a wakeup don't count: the wakeup comes after a
#                      copy, when the tracer's data isn't in the cache that close.
#   events-NAME-N.gz   which tasks were woken, whether that sent an interrupt to
#                      another CPU, whether that CPU was idle and when the task ran,
#                      3 times. On its own: the events take time as well.
#   plain-NAME         the time of the case without a tracer, 3 times
# Needs root. By hand on a machine. It ends if an event was lost.
T=/sys/kernel/tracing
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "wakecost: $*" >&2; exit 1; }

if [ "$1" = _run ]; then
	# real.sh has set up the case and $2 is the program to trace, with all that it
	# starts.
	echo > $T/trace
	echo 1 > $T/tracing_on
	(echo $BASHPID > $T/$PIDS && exec $2) > /dev/null
	rc=$?
	echo 0 > $T/tracing_on
	[ $rc = 0 ] || fail "$2: rc $rc"
	lost=$(cat $T/per_cpu/cpu*/stats | awk '/overrun:|dropped events:/ {n += $NF} END {print n + 0}')
	[ $lost = 0 ] || fail "$lost events were lost"
	cat $T/trace | gzip > $TO
	exit
fi

OUT=$1 RUNS=$2 NAME=$3 OPT=$4
[ $# = 4 ] || fail "wakecost.sh OUT RUNS NAME OPT"
mountpoint -q $T || mount -t tracefs none $T || fail "no tracefs"
mkdir -p $OUT || exit 1

reset() {
	echo 0 > $T/tracing_on
	echo nop > $T/current_tracer
	echo > $T/set_event
	echo > $T/set_event_pid
	echo > $T/set_ftrace_pid
	echo > $T/set_ftrace_filter
	echo > $T/trace
}
trap 'reset; echo 1 > $T/tracing_on' EXIT

graph() {	# FUNCTION...
	reset
	for f; do
		grep -qx "$f" $T/available_filter_functions || fail "cannot trace $f"
		echo "$f" >> $T/set_ftrace_filter
	done
	echo 1 > $T/options/function-fork
	echo function_graph > $T/current_tracer || fail "no function graph tracer"
	for o in proc cpu duration tail; do echo 1 > $T/options/funcgraph-$o; done
	for o in irqs overhead abstime; do echo 0 > $T/options/funcgraph-$o; done
	export PIDS=set_ftrace_pid
}

events() {
	reset
	echo 1 > $T/options/event-fork
	printf '%s\n' sched:sched_waking sched:sched_switch sched:sched_wake_idle_without_ipi ipi:ipi_send_cpu > $T/set_event || fail "no events"
	export PIDS=set_event_pid
}

uname -r > $OUT/kernel
reset
# Enough for one run even if all of it happens on one CPU.
echo 4096 > $T/buffer_size_kb
export TO
for i in 1 2 3; do "$here/real.sh" $NAME $OPT; done > $OUT/plain-$NAME || fail "$NAME"
grep -q "^RESULT" $OUT/plain-$NAME || fail "$NAME: $(cat $OUT/plain-$NAME)"
export COUNT="$here/wakecost.sh _run"
graph try_to_wake_up kill_fasync
for i in $(seq $RUNS); do
	TO=$OUT/time-$NAME-$i.gz "$here/real.sh" $NAME $OPT || exit 1
done
events
for i in 1 2 3; do
	TO=$OUT/events-$NAME-$i.gz "$here/real.sh" $NAME $OPT || exit 1
done
echo "wakecost: $NAME with $(uname -r) is done"
