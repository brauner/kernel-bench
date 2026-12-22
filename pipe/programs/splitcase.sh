#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# splitcase.sh PROGRAM ARGS...
#
# Runs a program of pipe-bench once under writesplit.bt and prints, per MiB that was
# written to a pipe, how long the write() calls took and how that splits around the
# first time a call has the pipe locked, as "ALSO NAME VALUE" lines for "pipe-bench also":
#   write_calls_per_MiB
#   write_us_before_lock_per_MiB	preparing without the lock, and waiting for it
#   write_us_after_lock_per_MiB		the copy with the pipe locked and what follows,
#					sleeping for space included
#   run_NAME				what the program said about the run with the probes
# "RESULT us_in_write_per_MiB" is both together. Of real.sh only the part that is timed
# counts. Needs root and bpftrace. Three probes per write() and none on the reader: next
# to a reader with many small reads that is little, and the run_ lines against the
# timed row of the same boot say how little.
here=$(cd "$(dirname "$0")" && pwd)
mountpoint -q /sys/kernel/tracing || mount -t tracefs none /sys/kernel/tracing || exit 1
out=$(mktemp) err=$(mktemp)
trap 'rm -f $out $err' EXIT
count="bpftrace -f json -o $out $here/writesplit.bt -c"
if [ "$1" = workload.sh ] || [ "$1" = real.sh ]; then
	REPORT=1 COUNT=$count "$here/$1" "${@:2}" > $err 2>&1
else
	$count "$here/$*" > $err 2>&1
fi
rc=$?
[ $rc = 0 ] || { echo "splitcase: rc $rc: $(tail -n 3 $err $out | tr '\n' '|')"; exit 1; }
awk '$1 == "RESULT" || $1 == "ALSO" {print "ALSO run_" $2, $3}' $err
python3 - $out <<'END'
import json, sys
m = {}
for line in open(sys.argv[1]):
    try:
        d = json.loads(line)
    except ValueError:
        continue
    if d.get('type') == 'map':
        m.update(d['data'])
def n(name):
    v = m.get(name, 0)
    return v if isinstance(v, (int, float)) else sum(v.values())
mib = n('@bytes') / 1048576
if not mib or not n('@calls'):
    sys.exit('splitcase: no write() to a pipe was seen')
print('ALSO write_calls_per_MiB %.3f' % (n('@calls') / mib))
print('ALSO write_us_before_lock_per_MiB %.3f' % (n('@before') / 1000 / mib))
print('ALSO write_us_after_lock_per_MiB %.3f' % (n('@after') / 1000 / mib))
print('RESULT us_in_write_per_MiB %.3f' % (n('@total') / 1000 / mib))
END
