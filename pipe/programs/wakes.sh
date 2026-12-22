#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# wakes.sh PROGRAM ARGS...
#
# Runs a program of pipe-bench once under wakes.bt and prints how often the tasks
# that share a pipe slept and woke each other up, on which CPU the woken one ran and
# how long that took. Of workload.sh and real.sh only the part that is timed counts.
# Needs root and bpftrace. By hand on a machine. A task is what it last did with a
# pipe: read, write or splice.
#   WAKE calls TASK N PER_MIB
#   WAKE sleeps TASK N PER_MIB
#   WAKE WAKER WOKEN same|other N PER_MIB MEAN_NS
#   WAKE run NAME VALUE		what the program said about this run, its "RESULT" and
#				"ALSO" lines: a run under probes isn't the timed one
here=$(cd "$(dirname "$0")" && pwd)
mountpoint -q /sys/kernel/tracing || mount -t tracefs none /sys/kernel/tracing || exit 1
out=$(mktemp) err=$(mktemp) bt=$(mktemp)
trap 'rm -f $out $err $bt' EXIT
export BPFTRACE_MAX_MAP_KEYS=100000
# The compiler may have given it another name, and split off a cold part.
f=$(awk '$3 ~ /^finish_task_switch(\.[a-z0-9.]+)?$/ && $3 !~ /cold/ {print $3; exit}' /proc/kallsyms)
sed "s/kprobe:FINISH_TASK_SWITCH/kprobe:\"$f\"/" $here/wakes.bt > $bt
count="bpftrace -f json -o $out $bt -c"
if [ "$1" = workload.sh ] || [ "$1" = real.sh ]; then
	REPORT=1 COUNT=$count "$here/$1" "${@:2}" > $err 2>&1
else
	$count "$here/$*" > $err 2>&1
fi
rc=$?
[ $rc = 0 ] || { echo "wakes.sh: rc $rc: $(tail -n 3 $err $out | tr '\n' '|')"; exit 1; }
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
print('WAKE moved %.0f MiB' % mib)
for what in ('calls', 'sleeps'):
    for task, n in sorted(m.get('@' + what, {}).items()):
        print('WAKE %s %s %d %.2f' % (what, task, n, n / mib))
for key, n in sorted(m.get('@wakes', {}).items()):
    waker, woken, where = key.split(',')
    print('WAKE %s %s %s %d %.2f %.0f' % (waker, woken, where, n, n / mib, m['@late'][key] / n))
END
awk '$1 == "RESULT" || $1 == "ALSO" {print "WAKE run", $2, $3}' $err
