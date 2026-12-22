#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# pages.sh PROGRAM ARGS...
#
# Runs a program of pipe-bench once under pages.bt and prints who allocated the pages
# that went through the pipe and who freed them. Needs root and bpftrace, x86-64. By
# hand on a machine. A task is what it last did with a pipe: read, write or splice.
# WHERE: "write" inside of a write() to a pipe, "other" elsewhere.
#   PAGES moved MIB
#   PAGES calls TASK N PER_MIB
#   PAGES alloc TASK WHERE N PER_MIB
#   PAGES free TASK WHERE N PER_MIB
#   PAGES unused TASK N PER_MIB		freed in the write() that allocated them
#   PAGES came FROM TO N PER_MIB	allocated by FROM in a write(), freed by TO
#   PAGES run NAME VALUE		what the program said about this run, its "RESULT"
#				and "ALSO" lines: a run under probes isn't the timed one
here=$(cd "$(dirname "$0")" && pwd)
mountpoint -q /sys/kernel/tracing || mount -t tracefs none /sys/kernel/tracing || exit 1
out=$(mktemp) err=$(mktemp)
trap 'rm -f $out $err' EXIT
export BPFTRACE_MAX_MAP_KEYS=1000000
count="bpftrace -f json -o $out $here/pages.bt -c"
if [ "$1" = workload.sh ] || [ "$1" = real.sh ]; then
	REPORT=1 COUNT=$count "$here/$1" "${@:2}" > $err 2>&1
else
	$count "$here/$*" > $err 2>&1
fi
rc=$?
[ $rc = 0 ] || { echo "pages.sh: rc $rc: $(tail -n 3 $err $out | tr '\n' '|')"; exit 1; }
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
b = m.get('@bytes', 0)
mib = (b if isinstance(b, (int, float)) else sum(b.values())) / 1048576 or float('nan')
print('PAGES moved %.0f MiB' % mib)
for task, n in sorted(m.get('@calls', {}).items()):
    print('PAGES calls %s %d %.3f' % (task, n, n / mib))
for what in ('alloc', 'free', 'came'):
    for key, n in sorted(m.get('@' + what, {}).items()):
        print('PAGES %s %s %d %.3f' % (what, key.replace(',', ' '), n, n / mib))
for task, n in sorted(m.get('@unused', {}).items()):
    print('PAGES unused %s %d %.3f' % (task, n, n / mib))
END
awk '$1 == "RESULT" || $1 == "ALSO" {print "PAGES run", $2, $3}' $err
