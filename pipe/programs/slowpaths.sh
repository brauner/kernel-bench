#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# slowpaths.sh PROGRAM ARGS...
#
# Runs a program of pipe-bench and counts with slowpaths.bt what the calls that
# use a pipe do about memory that isn't there. Everything that uses a pipe in
# the whole guest counts. Of workload.sh and real.sh only the part that is timed
# is counted, not what they prepare. Needs root and bpftrace. Prints one line of JSON per map
# of slowpaths.bt:
#   SLOW {"@calls": {"read": 123, ...}}
here=$(cd "$(dirname "$0")" && pwd)
# The probes of the fallbacks don't exist on mainline. If some of them do, all
# of them have to: one that the compiler inlined would silently count nothing. It may
# have made a copy of one for what its callers have in common, NAME.constprop.N, and
# left nothing else. The arguments are the same then.
missing= series= names=
for f in anon_pipe_read_unlocked anon_pipe_write_unlocked vmsplice_get_pages; do
	s=$(awk -v f=$f '$3 == f {print f; exit}' /proc/kallsyms)
	[ -n "$s" ] || s=$(awk -v f=$f 'index($3, f ".constprop.") == 1 && $3 !~ /\.cold$/ {print $3}' /proc/kallsyms)
	if [ $(echo "$s" | wc -w) = 1 ]; then series=1; else missing="$missing $f"; fi
	names="$names; s/^kprobe:$f\$/kprobe:\"$s\"/"
done
[ -z "$series" ] || [ -z "$missing" ] || { echo "slowpaths.sh: not a function of its own:$missing"; exit 1; }
vmsplice=$(awk '$3 ~ /^__(x64|arm64)_sys_vmsplice$/ {print $3; exit}' /proc/kallsyms)
for f in anon_pipe_read anon_pipe_write do_splice do_tee fixup_exception alloc_pages_noprof "${vmsplice:-vmsplice}"; do
	grep -q " $f\$" /proc/kallsyms || { echo "slowpaths.sh: no function $f"; exit 1; }
done
mountpoint -q /sys/kernel/tracing || mount -t tracefs none /sys/kernel/tracing || exit 1
out=$(mktemp) err=$(mktemp) bt=$(mktemp)
trap 'rm -f $out $err $bt' EXIT
sed "s/SYS_vmsplice/$vmsplice/$names$([ -n "$series" ] || echo '; /^\/\* SERIES/,$d')" $here/slowpaths.bt > $bt
export BPFTRACE_MAX_MAP_KEYS=100000
# bpftrace needs a file descriptor per CPU for each kind of page fault.
ulimit -n $(ulimit -H -n) || exit 1
# Ends when the program does, with the maps in $out.
count="bpftrace -f json -o $out $bt -c"
if [ "$1" = workload.sh ] || [ "$1" = real.sh ]; then
	COUNT=$count "$here/$1" "${@:2}" > $err 2>&1
else
	$count "$here/$*" > $err 2>&1
fi
rc=$?
# It counts page faults of any kind, so there is always something. A program
# that doesn't use a pipe has no calls.
[ $rc = 0 ] && grep -q '"@allfaults"' $out || { echo "slowpaths.sh: no counts, rc $rc: $(tail -n 3 $err $out | tr '\n' '|')"; exit 1; }
sed -n 's/^{"type": "map", "data": \(.*\)}$/SLOW \1/p' $out
grep -i 'lost\|map full\|map is full' $err $out | head -n 3 | sed 's/^/slowpaths.sh: /'
exit 0
