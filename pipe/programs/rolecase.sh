#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# rolecase.sh PROGRAM ARGS...
#
# byrole.sh as a case of a session: the cycles per MiB of the readers, the writers and the
# splicers of a pipe as "ALSO NAME VALUE" lines, so that "pipe-bench also" has them per
# kernel:
#   ROLE:total, ROLE:tasks
#   ROLE:FUNCTION		with its callees, for the functions in WANT and for every
#				one with 2% of the role's cycles or more
#   ROLE:FUNCTION.self		without them, for those in WANT
#   ROLE:OUTER>FUNCTION		FUNCTION with its callees where it runs inside of OUTER
#   run_NAME			what the program said about the run that was sampled,
#				e.g. run_us_per_MiB, run_written_percent, run_writers_on_cpu
# "RESULT cycles_per_MiB" is all of them together. The run is sampled, so its time isn't
# the timed row's: perf slows it down and can change who gets how much through, in a guest
# by a lot. The run_ lines say how far it is from the timed row of the same boot.
# cpu_clock_not_cycles 1: the machine has no cycle counter, the numbers are ns of CPU time.
here=$(cd "$(dirname "$0")" && pwd)
out=$("$here/byrole.sh" "$@") || { echo "$out"; exit 1; }
printf '%s\n' "$out" | awk '
BEGIN {
	n = split("native_queued_spin_lock_slowpath _raw_spin_lock _raw_spin_lock_irqsave mutex_spin_on_owner osq_lock __mutex_lock.constprop.0 mutex_lock mutex_unlock " \
		  "__pv_queued_spin_lock_slowpath __pv_queued_spin_unlock_slowpath __raw_callee_save___pv_queued_spin_unlock kvm_wait kvm_kick_cpu pv_native_safe_halt " \
		  "_copy_to_iter copy_page_to_iter _copy_from_iter copy_page_from_iter copy_folio_from_iter_atomic try_to_wake_up __wake_up_sync_key schedule " \
		  "alloc_pages_noprof alloc_pages_mpol __alloc_frozen_pages_noprof get_page_from_freelist __folio_put free_unref_page __free_frozen_pages " \
		  "anon_pipe_read anon_pipe_write anon_pipe_prefill_and_lock anon_pipe_write_locked anon_pipe_write_unlocked anon_pipe_read_unlocked pipe_copy_claimed " \
		  "do_splice splice_file_to_pipe filemap_splice_read anon_pipe_buf_release generic_pipe_buf_release x2apic_send_IPI asm_exc_page_fault", w, " ")
	for (i = 1; i <= n; i++) want[w[i]] = 1
}
$1 == "EVENT" && $2 != "cycles" {print "ALSO cpu_clock_not_cycles 1"}
$1 == "RUN" {printf "ALSO run_%s %s\n", $2, $3}
$1 == "ROLE" {printf "ALSO %s:total %s\nALSO %s:tasks %s\n", $2, $4, $2, $3; total[$2] = $4; all += $4}
$1 == "RFUNC" && $5 !~ /^\[/ {
	if (($5 in want) || $4 >= 0.02 * total[$2]) printf "ALSO %s:%s %s\n", $2, $5, $4
	if ($5 in want) printf "ALSO %s:%s.self %s\n", $2, $5, $3
}
$1 == "UNDER" {printf "ALSO %s:%s>%s %s\n", $2, $3, $4, $5}
END {
	if (!all) {print "rolecase: no cycles"; exit 1}
	printf "RESULT cycles_per_MiB %.0f\n", all
}'
