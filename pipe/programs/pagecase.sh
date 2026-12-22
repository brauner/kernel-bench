#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# pagecase.sh PROGRAM ARGS...
#
# pages.sh as a case of a session: runs the program once under pages.bt and prints who
# allocated and freed the pages of the pipe as "ALSO NAME VALUE" lines, so that
# "pipe-bench also" has them per kernel. ROLE is what a task last did with a pipe:
# read, write or splice.
#   calls_ROLE_per_MiB
#   pages_ROLE_allocates_in_write_per_MiB, pages_ROLE_allocates_elsewhere_per_MiB
#   pages_ROLE_frees_in_write_per_MiB, pages_ROLE_frees_elsewhere_per_MiB
#   pages_of_FROM_freed_by_TO_per_MiB	allocated in a write() of a FROM task
#   pages_unused_per_MiB		freed in the write() that allocated them
#   pages_allocated_per_write, pages_unused_per_write	of the tasks that write
#   run_NAME				what the program said about the run with the probes
# "RESULT pages_per_MiB" is all pages that these tasks allocated. The run has probes,
# so it has no time.
here=$(cd "$(dirname "$0")" && pwd)
out=$("$here/pages.sh" "$@") || { echo "$out"; exit 1; }
printf '%s\n' "$out" | awk '
$1 != "PAGES" || $2 == "moved" {next}
$2 == "run" {printf "ALSO run_%s %s\n", $3, $4; next}
$2 == "calls" {printf "ALSO calls_%s_per_MiB %s\n", $3, $5; calls[$3] = $4; next}
$2 == "alloc" {printf "ALSO pages_%s_allocates_%s_per_MiB %s\n", $3, $4 == "write" ? "in_write" : "elsewhere", $6; all += $6; seen = 1; if ($3 == "write" && $4 == "write") aw = $5; next}
$2 == "free" {printf "ALSO pages_%s_frees_%s_per_MiB %s\n", $3, $4 == "write" ? "in_write" : "elsewhere", $6; next}
$2 == "came" {printf "ALSO pages_of_%s_freed_by_%s_per_MiB %s\n", $3, $4, $6; next}
$2 == "unused" {u += $5; un += $4; next}
END {
	if (!seen) {print "pagecase: no page allocated"; exit 1}
	printf "ALSO pages_unused_per_MiB %.3f\n", u
	if (calls["write"]) printf "ALSO pages_allocated_per_write %.4f\nALSO pages_unused_per_write %.4f\n", aw / calls["write"], un / calls["write"]
	printf "RESULT pages_per_MiB %.3f\n", all
}'
