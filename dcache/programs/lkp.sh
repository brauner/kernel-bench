#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# lkp.sh OPT PROGRAM ARGS...
#
# One of the cases with which Intel's kernel test robot (intel/lkp-tests at 8977f6e0d)
# measures pipes and splice(), with the command line that it uses. lkp-tools.sh has built
# the programs into OPT/lkp. N is how many of them run, as in its jobs either a number or
# a percentage of all CPUs.
#
#   stress-ng TEST N SECONDS [OPTION...]
#       RESULT is the time per bogo operation, so the speed in the table is the change
#       that the robot reports as ops_per_sec. Its other numbers are ALSO lines.
#   hackbench process|threads N ITERATIONS
#       through pipes. The robot sends 30000 * CPUs / N messages per sender, so the work
#       per CPU is always the same. RESULT is the shortest run, like its throughput.
#   lmbench latency|bandwidth N [REPETITIONS]
#       PIPE of lmbench3, N in parallel. The robot leaves it at lmbench's 11 repetitions,
#       which take bw_pipe 18 minutes with the 153 copies of a machine with 768 CPUs.
#   lmbench stat|open N [REPETITIONS]
#       lat_syscall: stat() or open()+close() of one file, N in parallel on the same file
#   netperf N SECONDS
#       TCP_SENDFILE over the loopback device with 10K per sendfile(), all of them
#       together
#   will-it-scale TEST process|thread N SECONDS
#   unixbench pipe|context1|execl|spawn N ITERATIONS
#       10 seconds each, as its script Run does it. execl: a program that starts itself
#       again and again. spawn: fork() and wait().
#   perf-pipe process|threads LOOPS
#   perf-messaging process|thread GROUPS LOOPS RUNS
#       perf bench sched with pipes. perf is the one of the machine.
#
# Prints "RAN ..." with the version and the command line for the log.
OPT=$1 WHAT=$2
shift 2
B=$OPT/lkp/bin
export LC_ALL=C LD_LIBRARY_PATH=
CPUS=$(nproc)
fail() { echo "lkp: $*"; exit 1; }
[ -s $OPT/lkp/BUILD ] || fail "no programs in $OPT/lkp, see lkp-tools.sh"
# What a case that took too long has left behind.
pkill -KILL '^(stress-ng|hackbench|netperf|netserver|lat_pipe|bw_pipe|lat_syscall|pipe1_|context_switch|open[123]_|unlink[12]_|unixbench-|execl$)' && sleep 1
number() { case $1 in *%) n=$((CPUS * ${1%\%} / 100)); [ $n -gt 0 ] || n=1;; *) n=$1;; esac; echo $n; }
# They leave files in the current directory, the robot's is in memory too.
D=$(mktemp -d -p /dev/shm) || exit 1
trap 'cd /; [ -z "$undo" ] || eval "$undo"; rm -rf $D' EXIT
cd $D
ran() { echo "RAN $1: ${*:2}"; "${@:2}" > out 2>&1; rc=$?; [ $rc = 0 ] || fail "rc $rc: $(tail -n 3 out | tr '\n' ' ')"; }
commit() { awk -v n=$1 '$1 == n {print substr($3, 1, 12)}' $OPT/lkp/BUILD; }

case $WHAT in
stress-ng)
	t=$1 n=$(number $2) s=$3
	shift 3
	a=/proc/sys/kernel/sched_autogroup_enabled
	[ -w $a ] && { undo="echo $(cat $a) > $a"; echo 0 > $a; }
	ran "stress-ng $($B/stress-ng --version | awk '{print $3}'), $(commit stress-ng)" $B/stress-ng --timeout $s --times --verify --metrics --no-rand-seed "$@" --$t $n
	awk -v t=$t '$2 != "metrc:" || $4 != t {next}
		NF == 12 || NF == 10 {if ($9 > 0) print "RESULT ns_per_op " 1e9 / $9; next}
		/ per / {v = $5; $1 = $2 = $3 = $4 = $5 = ""; sub(/ *\(.*/, ""); sub(/^ */, ""); gsub(/[^A-Za-z0-9+]+/, "_"); print "ALSO " $0, v}' out
	;;
hackbench)
	n=$(number $2) l=$((30000 * CPUS / $(number $2))) tasks=$(($(number $2) * 40))
	ulimit -n $((tasks + 2048)) || fail "no $((tasks + 2048)) files"
	for x in kernel/pid_max kernel/threads-max vm/max_map_count; do
		want=$((tasks * 2)) f=/proc/sys/$x
		[ $x = vm/max_map_count ] && want=$((tasks * 100))
		[ $(cat $f) -ge $want ] || { undo="$undo; echo $(cat $f) > $f"; echo $want > $f; }
	done
	undo=${undo#; }
	for i in $(seq $3); do
		ran "$($B/hackbench --help 2>&1 | grep -m 1 -o 'V [0-9.]*')" $B/hackbench -g $n -f 20 --$1 --pipe -l $l -s 100
		grep '^Time:' out >> times
	done
	sort -g -k 2 times | awk 'NR == 1 {print "RESULT s_per_run", $2}'
	;;
lmbench)
	n=$(number $2) rep=${3:+-N $3}
	export ENOUGH=$($B/enough) TIMING_O=$($B/timing_o)
	export LOOP_O=$($B/loop_o)
	case $1 in
	latency) ran "$(commit lmbench)" $B/lat_pipe -P $n $rep; awk '/^Pipe latency:/ {print "RESULT ns_per_op", $3 * 1000}' out ;;
	bandwidth) ran "$(commit lmbench)" $B/bw_pipe -P $n $rep; awk '/^Pipe bandwidth:/ {print "RESULT us_per_MiB", 1048576 / $3}' out ;;
	stat|open) : > $D/file; ran "$(commit lmbench)" $B/lat_syscall -P $n $rep $1 $D/file
		awk '/^Simple (stat|open\/close):/ {print "RESULT ns_per_op", $(NF - 1) * 1000}' out ;;
	esac
	;;
netperf)
	n=$(number $1)
	$B/netserver -4 -D > server 2>&1 &
	undo="kill $!"
	sleep 1
	c="$B/netperf -4 -H 127.0.0.1 -t TCP_SENDFILE -c -C -l $2 -- -m 10K"
	echo "RAN $(commit netperf): $n times $c"
	p=
	for i in $(seq $n); do $c > out.$i 2>&1 & p="$p $!"; done
	wait $p
	# Socket sizes, the message size, the time and 10^6 bits per second.
	cat out.* | awk '/^ *[0-9]+ +[0-9]+ +[0-9]+ +[0-9.]+ +[0-9.]+/ {s += $5; n++} END {if (s) print "RESULT us_per_MiB", 8388608 / s; print "ALSO instances", n + 0}'
	[ "$(cat out.* | grep -c '^ *[0-9][0-9]* *[0-9][0-9]* *[0-9][0-9]* *[0-9.][0-9.]* *[0-9.]')" = $n ] || fail "not all of them: $(cat out.* | grep -v '^$' | grep -i "error\|fail\|refused\|sorry" | sort | uniq -c | head -n 2 | tr '\n' ' ')"
	;;
will-it-scale)
	n=$(number $3) k=processes
	[ $2 = thread ] && k=threads
	ulimit -n 65536
	export LD_LIBRARY_PATH=$OPT/lkp/lib
	ran "$(commit will-it-scale)" setarch linux64 -R $B/$1_$k -s $4 -t $n
	awk -F: '/^average:/ {print "RESULT ns_per_op " 1e9 / $2}' out
	;;
unixbench)
	n=$(number $2)
	export UB_BINDIR=$OPT/lkp/ub
	echo "RAN $(commit unixbench): $n times $B/unixbench-$1 10, $3 times"
	for i in $(seq $3); do
		p=
		for j in $(seq $n); do $B/unixbench-$1 10 > /dev/null 2> out.$i.$j & p="$p $!"; done
		wait $p
	done
	cat out.* | awk -F'|' -v n=$n -v i=$3 '$1 == "COUNT" {s += $2; c++} END {
		# context1: both tasks of a pair count the same switches.
		if (c == n * i) print "RESULT ns_per_op " 10 * i * 1e9 / s
		else if (c == 2 * n * i) print "RESULT ns_per_op " 20 * i * 1e9 / s
		else print "only " c + 0 " of them"}'
	;;
perf-pipe)
	ran "$(perf --version)" perf bench sched pipe -l $2 $([ $1 = threads ] && echo -T)
	awk '/usecs\/op/ {print "RESULT ns_per_op", $1 * 1000}' out
	;;
perf-messaging)
	# One run takes 5 to 30 ms on a big machine and perf prints whole milliseconds, so
	# the result is the mean of many runs.
	c="perf bench sched messaging --nr_loops $3 --group $2 --pipe $([ $1 = thread ] && echo --thread)"
	echo "RAN $(perf --version): $4 times $c"
	for i in $(seq $4); do
		$c > out 2>&1 || fail "rc $?: $(tail -n 3 out | tr '\n' ' ')"
		awk '/Total time:/ {print $3}' out >> times
	done
	[ "$(grep -c . times)" = $4 ] || fail "$(grep -c . times) of $4 runs have a time"
	awk '{s += $1; n++} END {printf "RESULT s_per_run %.6f\nALSO runs %d\n", s / n, n}' times
	;;
*)
	fail "what is $WHAT?" ;;
esac
