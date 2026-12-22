#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# bench.sh TAG ROUND: the cases of one boot of the final EPYC 9754 session, as
# root in the booted kernel, after runner.sh has stopped the timers and the
# machine is quiet (QUIET in the environment says how quiet). The cases,
# their runs and their order are run/steps.txt (prepare.py makes it from the
# session file): "ID RUNS WHERE TIMEOUT COMMAND...". COMMAND is a program of
# bin/ with its arguments, as cases.toml has it; it prints "RESULT unit
# value". WHERE: "tmp" runs in /tmp as it is, "fresh-tmp" on a tmpfs mounted
# over /tmp for the run, "fresh-shm" on a tmpfs mounted over /dev/shm for
# the run. Every run is in a session of its own and is killed with its whole
# process group after TIMEOUT seconds (Ubuntu 26.04's timeout doesn't kill
# the group). Nothing else runs while a case runs: no perf, no polling.
#
# The log, logs/TAG.log, has
#   the boot: BEGIN, T0 (seconds since 1970), BOOTID, KSYM _text=, KPHYS,
#            CMDLINE, UPTIME, QUIET, TMP
#   per run: CASE ID K UNIT VALUE (K counts the runs of a case in this boot)
#            or CASEFAIL ID K WHAT; RUN ID K where=W wall=S busy_pm=B
#            sessions=BEFORE/AFTER rc=RC (busy_pm: how busy all CPUs were
#            during the run, per mille; sessions: logins before and after);
#            RAN and ALSO lines of the program, with the id
#   in the boots of round PERFSTAT_ROUND, after everything timed: PERFSTAT
#            ID UNIT VALUE EVENT=COUNT... of one more run of the cases of
#            perfstat.txt under perf stat -a (counted from 0.6 s after the
#            start), untimed
#   DMESG lines: what the kernel said about bugs, warnings, hung tasks
#   KSYM and KPHYS again, T1, END, and DONE as the last line.
F=${F:-/opt/dentry-bench/final}
. $F/run/settings.sh
B=$F/bin
tag=$1 round=$2
mkdir -p $F/logs
exec >> $F/logs/$tag.log 2>&1
export SECS LC_ALL=C
cpu() { awk '$1 == "cpu" {print $2 + $3 + $4 + $7 + $8 + $9, $5 + $6}' /proc/stat; }
nsess() { loginctl list-sessions --no-legend 2> /dev/null | grep -c .; }
fresh() { mount -t tmpfs -o mode=1777,nosuid,nodev dentry-final $1 || { echo "MOUNTFAIL $1"; return 1; }; }
unfresh() { cd /; umount $1 2> /dev/null || { sleep 2; umount $1 2> /dev/null; } || umount -l $1; }
# limited SECONDS OUT CMD...: CMD in a session of its own, its output to
# OUT; after SECONDS its whole process group is killed. Its exit status, 137
# when it was killed.
limited() {
	local t=$1 out=$2 p s which rc
	shift 2
	setsid "$@" > $out 2>&1 < /dev/null &
	p=$!
	sleep $t &
	s=$!
	wait -n -p which $p $s
	rc=$?
	if [ "$which" = "$s" ]; then
		kill -KILL -- -$p 2> /dev/null
		wait $p 2> /dev/null
		rc=137
	else
		kill $s 2> /dev/null
		wait $s 2> /dev/null
	fi
	# What the case left behind in its group.
	kill -KILL -- -$p 2> /dev/null
	return $rc
}
# where W: go there (a fresh mount if W says so; nothing is mounted if that
# fails); back W: and back again
where() {
	case $1 in
	fresh-tmp) fresh /tmp || return 1 ;;
	fresh-shm) fresh /dev/shm || return 1 ;;
	esac
	cd /tmp
}
back() {
	cd /
	case $1 in
	fresh-tmp) unfresh /tmp ;;
	fresh-shm) unfresh /dev/shm ;;
	esac
}
declare -A K
echo "BEGIN $(date -u +%FT%TZ) $tag round $round $(uname -r)"
echo "T0 $(date +%s)"
echo "BOOTID $(cat /proc/sys/kernel/random/boot_id)"
echo "KSYM _text=$(awk '$3 == "_text" {print $1; exit}' /proc/kallsyms)"
echo "KPHYS $(awk '/Kernel code/ {print $1; exit}' /proc/iomem)"
echo "CMDLINE $(cat /proc/cmdline)"
echo "UPTIME $(cut -d' ' -f1 /proc/uptime)"
echo "QUIET ${QUIET:-?}"
echo "TMP $(stat -f -c %T /tmp) $(findmnt -n -o SOURCE,OPTIONS /tmp)"
echo "GUEST cpus $(nproc) memory $(awk '/^MemTotal/ {printf "%d", $2 / 1048576}' /proc/meminfo) GB"
echo "IDLE driver $(cat /sys/devices/system/cpu/cpuidle/current_driver 2> /dev/null || echo none) governor $(cat /sys/devices/system/cpu/cpuidle/current_governor 2> /dev/null || echo none)"
out=$F/logs/.$tag.out
while read -r id runs w t cmd; do
	[ -n "$id" ] || continue
	for i in $(seq $runs); do
		n=$(( ${K[$id]:-0} + 1 ))
		K[$id]=$n
		if ! where $w; then
			echo "CASEFAIL $id $n no $w"
			cd /
			continue
		fi
		s0=$(nsess); a=$(cpu); t0=$(date +%s.%N)
		limited $t $out $B/$cmd
		rc=$?
		t1=$(date +%s.%N); b=$(cpu); s1=$(nsess)
		back $w
		v=$(awk '$1 == "RESULT" && !n++ {print $2, $3}' $out)
		awk -v id="$id" '$1 == "ALSO" {print "ALSO", id, $2, $3} $1 == "RAN" {$1 = "RAN " id; print}' $out | sort -u
		if [ -n "$v" ]; then
			echo "CASE $id $n $v"
		else
			echo "CASEFAIL $id $n $([ $rc = 137 ] && echo "killed after $t s: ")$(grep -v '^RAN ' $out | tr '\n' '|' | cut -c1-300)"
		fi
		echo "RUN $id $n where=$w wall=$(awk -v a=$t0 -v b=$t1 'BEGIN {printf "%.2f", b - a}') busy_pm=$(echo $a $b | awk '{d = $3 - $1 + $4 - $2; if (d > 0) printf "%.1f", 1000 * ($3 - $1) / d; else printf "0"}') sessions=$s0/$s1 rc=$rc"
	done
done < $F/run/steps.txt
# Ubuntu's linux-tools-VERSION had perf, linux-perf has it in /usr/bin.
PERF=$(ls /usr/lib/linux-tools/*/perf /usr/lib/linux-tools-*/perf 2> /dev/null | tail -n 1)
[ -n "$PERF" ] || PERF=$(command -v perf)
if [ "$round" = "$PERFSTAT_ROUND" ]; then
	[ -n "$PERF" ] || echo "PERFSTAT none: no perf"
	while [ -n "$PERF" ] && read -r id w t cmd; do
		[ -n "$id" ] || continue
		where $w || { cd /; continue; }
		limited $((3 * t)) $out $PERF stat -a -D 600 -x, -o $F/logs/.$tag.ps -e duration_time,instructions:k,cycles:k,context-switches,cpu-migrations -- $B/$cmd
		back $w
		v=$(awk '$1 == "RESULT" && !n++ {print $2, $3}' $out)
		echo "PERFSTAT $id ${v:-FAIL -} $(awk -F, '$1 ~ /^[0-9.]+$/ && $3 != "" {printf "%s=%s ", $3, $1}' $F/logs/.$tag.ps)"
	done < $F/run/perfstat.txt
fi
rm -f $out $F/logs/.$tag.ps
dmesg | grep -a -E 'BUG:|WARNING:|KASAN|lockdep|INFO: task .* blocked|hung_task|Call [Tt]race|refcount_t|still in use|Busy inodes|Oops|soft lockup|rcu_.*stall' | head -n 40 | sed 's/^/DMESG /'
echo "KSYM _text=$(awk '$3 == "_text" {print $1; exit}' /proc/kallsyms)"
echo "KPHYS $(awk '/Kernel code/ {print $1; exit}' /proc/iomem)"
echo "T1 $(date +%s)"
echo "END $(date -u +%FT%TZ) UPTIME $(cut -d' ' -f1 /proc/uptime)"
echo DONE
