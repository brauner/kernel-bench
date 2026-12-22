#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# status.sh [LINES]: on EPYC 9754, where the final session is: the kernel that
# runs, the last LINES (default 12) lines of state/STATUS, the boots done,
# failed and left, the time left before the deadline, and the files that
# steer it. Reads only; runs without root.
F=/opt/dentry-bench/final
S=$F/state
echo "the machine's clock $(date -u +%FT%TZ), runs $(uname -r), up $(cut -d' ' -f1 /proc/uptime) s, boot id $(cat /proc/sys/kernel/random/boot_id)"
tail -n ${1:-12} $S/STATUS 2> /dev/null
q=$(grep -c . $F/run/queue.txt 2> /dev/null)
d=$(grep -c . $S/done 2> /dev/null); f=$(grep -c . $S/failed 2> /dev/null); t=$(grep -c . $S/taken 2> /dev/null)
echo "boots: ${d:-0} done, ${f:-0} failed, ${t:-0} started of ${q:-?}; current: $(cat $S/current 2> /dev/null || echo none)"
[ -s $S/deadline ] && echo "deadline: $(( ($(cat $S/deadline) - $(date +%s)) / 60 )) min from now"
[ -s $S/probe-ok ] && echo "probe-ok: $(cat $S/probe-ok)"
echo "files: $(cd $S 2> /dev/null && ls ENABLE STOP HOLD running 2> /dev/null | tr '\n' ' ')"
