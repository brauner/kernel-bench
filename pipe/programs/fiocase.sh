#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# fiocase.sh file tmpfs|ext4 read|write BS JOBS
# fiocase.sh net BS PAIRS
#
# One case with fio's splice engines. Prints "RESULT us_per_MiB VALUE": the
# time per MiB over all jobs together.
#   file  ioengine=splice on files of 64 MiB per job that are in the page cache.
#         A read is splice(file -> pipe) + vmsplice(pipe -> memory), a write is
#         vmsplice(memory -> pipe) + splice(pipe -> file). ext4 is on a loop
#         device whose image is on a tmpfs.
#   net   ioengine=netsplice over loopback TCP: PAIRS receivers (socket -> pipe)
#         and as many senders (memory -> pipe -> socket), per MiB received.
#         fio can't do 64 KiB or more here: a job splices a whole block into
#         its 64 KiB pipe before it empties it. A run that fails is run
#         again, 5 times at most.
# SECS seconds (default 1) after 0.3 s. Needs root for the mounts.
S=${SECS:-1}
D=/tmp/pipe-bench-fio
MS=$(awk -v s=$S 'BEGIN {printf "%d", s * 1000}')
J=/tmp/fiocase.$$.json
fail() { echo "fiocase: $*" >&2; exit 1; }
result() { # result read|write
	python3 -I - "$J" "$1" <<-'PY'
	import json, sys
	d = json.load(open(sys.argv[1]))
	bw = sum(j[sys.argv[2]]['bw_bytes'] for j in d['jobs'])
	if bw <= 0:
	    sys.exit('fiocase: no bandwidth')
	print('RESULT us_per_MiB %.4f' % (1e6 / (bw / 1048576)))
	PY
}
case $1 in
file)
	fs=$2 rw=$3 bs=$4 jobs=$5
	mkdir -p $D || fail "no $D"
	mountpoint -q $D || mount -t tmpfs -o size=4g tmpfs $D || fail "no tmpfs"
	mkdir -p $D/$fs
	if [ $fs = ext4 ] && ! mountpoint -q $D/ext4; then
		truncate -s 1536M $D/ext4.img && mkfs.ext4 -q -F $D/ext4.img && mount -o loop $D/ext4.img $D/ext4 || fail "no ext4"
	fi
	# On the CPUs of one L3 cache like real.sh, fio lays out the files before the jobs
	# start: they have to be in the memory of the node that the jobs run on.
	cpu=$(($(nproc --all) > 32 ? 32 : 0))
	l3=$(cat /sys/devices/system/cpu/cpu$cpu/cache/index3/shared_cpu_list 2> /dev/null)
	[ -z "$l3" ] || taskset -p -c $l3 $$ > /dev/null || fail "cannot run on CPUs $l3"
	fio --name=case --ioengine=splice --directory=$D/$fs --filename_format='f.$jobnum' --size=64m --rw=$rw --bs=$bs \
		--numjobs=$jobs --time_based --runtime=${MS}ms --ramp_time=300ms --group_reporting --fallocate=none \
		--invalidate=0 --output-format=json --output=$J > /dev/null 2> $J.err || fail "$(head -c 300 $J.err)"
	result $rw;;
net)
	bs=$2 pairs=$3
	port=$((20000 + ($$ % 20000)))
	cat > $J.job <<-JOB
	[global]
	ioengine=netsplice
	protocol=tcp
	port=$port
	time_based
	runtime=${MS}ms
	ramp_time=300ms
	group_reporting
	bs=$bs
	numjobs=$pairs
	size=8g
	[recv]
	listen
	rw=read
	[send]
	hostname=127.0.0.1
	startdelay=1
	rw=write
	JOB
	for try in 1 2 3 4 5; do
		rm -f $J
		(timeout -s KILL 20 fio --output-format=json --output=$J $J.job > /dev/null) 2> $J.err && break
		[ $try = 5 ] && fail "fio failed 5 times: $(tr '\n' ' ' < $J.err | head -c 300)"
		sed -i "s/^port=.*/port=$((20000 + RANDOM % 20000))/" $J.job
	done
	result read;;
*) exit 2;;
esac
rm -f $J $J.err $J.job
