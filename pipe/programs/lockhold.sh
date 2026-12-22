#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# lockhold.sh max|avg PROGRAM ARGS...
#
# How long a pipe stays locked while a program of pipe-bench runs: the longest
# and the average time of all acquisitions of pipe->mutex or pipe->lock, from
# /proc/lock_stat. Needs root and a kernel with CONFIG_LOCK_STAT, whose own cost
# is in there as well. An interrupt while the pipe is locked counts. Prints
#   RESULT ns_held VALUE
#   HOLDS acquisitions N avg A max B	(ns)
what=$1
shift
[ -w /proc/lock_stat ] || { echo "lockhold.sh: no CONFIG_LOCK_STAT"; exit 1; }
echo 1 > /proc/sys/kernel/lock_stat
echo 0 > /proc/lock_stat
"$(dirname "$0")/$1" "${@:2}" > /dev/null || exit 1
# After "name:": con-bounces contentions waittime-min -max -total -avg
# acq-bounces acquisitions holdtime-min -max -total -avg, times in us.
awk -v what="$what" '/&pipe->(mutex|lock)[^:]*:/ {
	sub(/.*&pipe->(mutex|lock)[^:]*:/, "")
	if ($10 > max) max = $10
	n += $8
	total += $11
}
END {
	if (!n) exit 1
	printf "RESULT ns_held %.0f\n", 1000 * (what == "max" ? max : total / n)
	printf "HOLDS acquisitions %d avg %.0f max %.0f\n", n, 1000 * total / n, 1000 * max
}' /proc/lock_stat
