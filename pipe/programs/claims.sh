#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# claims.sh PROGRAM ARGS...
#
# How often do readers sleep because another one has claimed the tail of the pipe,
# and how often does an unlock have to wake up someone, e.g. the one that the tail is
# handed off to? Runs a program that prints us_per_MiB once without probes and once
# with two of them, on a kernel of the series. By hand, as root. Prints
#   CLAIMS US_PER_MIB pipe_claim_sleep PER_MIB __pipe_unlock_wake PER_MIB
here=$(cd "$(dirname "$0")" && pwd)
export SECS=${SECS:-1} WARMUP=0.3
out=$(mktemp)
trap 'rm -f $out' EXIT
sym() { awk -v f=$1 '$3 == f || index($3, f ".") == 1 && $3 !~ /cold/ {print $3; exit}' /proc/kallsyms; }
plain=$("$here/$1" "${@:2}" | awk '$1 == "RESULT" {print $3}')
sleeps=$(sym pipe_claim_sleep) wakes=$(sym __pipe_unlock_wake)
[ -n "$sleeps" ] && [ -n "$wakes" ] || { echo "CLAIMS $plain, not a kernel of the series or the functions are inlined: '$sleeps' '$wakes'"; exit; }
bpftrace -f json -e "kprobe:\"$sleeps\" { @s = count(); } kprobe:\"$wakes\" { @w = count(); }" -c "$here/$*" > $out 2>&1
python3 - $out "$plain" $(echo "$SECS + $WARMUP" | bc) <<'END'
import json, sys
c, us = {}, None
for line in open(sys.argv[1]):
    if line.startswith('RESULT'):
        us = float(line.split()[2])
    try:
        d = json.loads(line)
    except ValueError:
        continue
    if not isinstance(d, dict):
        continue
    if d.get('type') == 'map':
        c.update(d['data'])
    elif 'RESULT' in str(d.get('data', '')):
        us = float(str(d['data']).split('RESULT')[1].split()[1])
if not us:
    sys.exit('claims.sh: no result: ' + open(sys.argv[1]).read()[-300:])
mib = float(sys.argv[3]) * 1e6 / us
print('CLAIMS %s pipe_claim_sleep %.2f __pipe_unlock_wake %.2f (with the probes %.1f us per MiB)' % (sys.argv[2], c.get('@s', 0) / mib, c.get('@w', 0) / mib, us))
END
