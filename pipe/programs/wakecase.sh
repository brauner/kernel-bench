#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# wakecase.sh PROGRAM ARGS...
#
# wakes.sh as a case of a session: runs the program once under wakes.bt and prints who
# woke whom as "ALSO NAME VALUE" lines, so that "pipe-bench also" has them per kernel:
#   calls_ROLE_per_MiB, sleeps_ROLE_per_MiB
#   WAKER_wakes_WOKEN_per_MiB		all of them
#   WAKER_wakes_WOKEN_other_cpu_per_MiB	those after which the woken task ran on another
#					CPU than the waker's
#   WAKER_wakes_WOKEN_ns_until_it_runs	the mean
# ROLE is what a task last did with a pipe: read, write or splice. "RESULT
# sleeps_per_MiB" is all sleeps together. The run has probes, so it has no time.
here=$(cd "$(dirname "$0")" && pwd)
out=$("$here/wakes.sh" "$@") || { echo "$out"; exit 1; }
printf '%s\n' "$out" | awk '
$1 != "WAKE" || $2 == "moved" {next}
$2 == "run" {printf "ALSO run_%s %s\n", $3, $4; next}
$2 == "calls" || $2 == "sleeps" {
	printf "ALSO %s_%s_per_MiB %s\n", $2, $3, $5
	if ($2 == "sleeps") {s += $5; seen = 1}
	next
}
{k = $2 "_wakes_" $3; n[k] += $5; per[k] += $6; late[k] += $5 * $7; if ($4 == "other") other[k] += $6}
END {
	for (k in n) {
		printf "ALSO %s_per_MiB %.3f\nALSO %s_other_cpu_per_MiB %.3f\nALSO %s_ns_until_it_runs %.0f\n", k, per[k], k, other[k], k, late[k] / n[k]
	}
	if (!seen) {print "wakecase: no sleeps counted"; exit 1}
	printf "RESULT sleeps_per_MiB %.3f\n", s
}'
