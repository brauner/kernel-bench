#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# real.sh NAME OPT
#
# One program that people use, with a pipe. OPT is the directory with the cat and
# sort that coreutils.sh built, so that every machine runs the same ones. Python
# is the one of the machine. What goes through the pipe comes from memory and the
# files are in the page cache: on a tmpfs, or on an ext4 on a loop device whose
# image is on that tmpfs. The programs run on the CPUs of one L3 cache, where the
# scheduler wants to have them, and the files are written from there. See feed.c
# for what is timed.
#
#   sort-100m          LC_ALL=C sort > /dev/null, 100 MB of lines, 64 KiB writes
#   sort-100m-4k       the same from 4 KiB writes
#   sort-1g            the same with 1 GB, 64 KiB writes
#   python-read-SIZE   Python: os.read(0, SIZE) until the end, SIZE 4k, 64k or 1m
#   python-run         Python: subprocess.run(capture_output=True), 100 MB
#   cat-file-pipe-FS   cat FILE | a reader, 512 MiB, FS ext4 or tmpfs
#   cat-pipe-file-FS   a writer | cat > FILE2
#   cat-file-file-FS   cat FILE > FILE2
#   cat-file-null-FS   cat FILE FILE ... > /dev/null, 16 times the same one
#   versions           which programs these are
#
# COUNT: a command that is put in front of one run, see slowpaths.sh.
# PIECE: the size of the writes that make FILE, default 1 MiB. With 4096 its pages in
# the page cache are single ones and not large folios.
NAME=$1 OPT=$2
here=$(cd "$(dirname "$0")" && pwd)
D=/tmp/pipe-bench-real
B=$OPT/coreutils-9.12/bin
FILE=$((512 << 20))
fail() { echo "real: $*" >&2; exit 1; }
[ -x $B/cat ] && [ -x $B/sort ] || fail "no coreutils 9.12 in $OPT, see coreutils.sh"
PATH=$PATH:/usr/sbin:/sbin
export LC_ALL=C TMPDIR=$D

if [ "$NAME" = versions ]; then
	echo "$($B/cat --version | head -n 1) ($(cat $OPT/coreutils-9.12/BUILD)), $(python3 --version)"
	exit
fi

# The third L3 cache of 16 CPUs or the fifth one of 8, not the one of CPU 0. Before
# anything is written: the files have to be in the memory of the node that reads them.
cpu=$(($(nproc --all) > 32 ? 32 : 0))
l3=$(cat /sys/devices/system/cpu/cpu$cpu/cache/index3/shared_cpu_list 2> /dev/null)
[ -z "$l3" ] || taskset -p -c $l3 $$ > /dev/null || fail "cannot run on CPUs $l3"

mkdir -p $D && mountpoint -q $D || mount -t tmpfs -o size=12g tmpfs $D || fail "no tmpfs"
case $NAME in
*-ext4)
	dir=$D/ext4
	if ! mountpoint -q $dir; then
		mkdir -p $dir && truncate -s 4G $D/ext4.img && mkfs.ext4 -q -F $D/ext4.img && mount -o loop $D/ext4.img $dir || fail "no ext4"
	fi ;;
*)
	dir=$D ;;
esac
file=$dir/file
[ ${PIECE:-1048576} = 1048576 ] || file=$dir/file-$PIECE
case $NAME in
cat-file-*)
	[ -s $file ] || $here/feed write $FILE ${PIECE:-1048576} > $file || fail "no $file" ;;
esac

case $NAME in
sort-100m)
	export UNIT=s; set -- lines 100000000 65536 $B/sort ;;
sort-100m-4k)
	export UNIT=s; set -- lines 100000000 4096 $B/sort ;;
sort-1g)
	export UNIT=s WARM=0 RUNS=1; set -- lines 1000000000 65536 $B/sort ;;
python-read-4k)
	set -- bytes 1000000000 65536 python3 $here/readloop.py 4096 ;;
python-read-64k)
	set -- bytes 2000000000 65536 python3 $here/readloop.py 65536 ;;
python-read-1m)
	set -- bytes 2000000000 65536 python3 $here/readloop.py 1048576 ;;
python-run)
	set -- "" ;;
cat-file-pipe-*)
	set -- drain $FILE $B/cat $file ;;
cat-pipe-file-*)
	export OUT=$dir/out; set -- bytes $FILE 65536 $B/cat ;;
cat-file-file-*)
	export OUT=$dir/out; set -- run $FILE $B/cat $file ;;
cat-file-null-*)
	f=$file; set -- run $((16 * FILE)) $B/cat $f $f $f $f $f $f $f $f $f $f $f $f $f $f $f $f ;;
*)
	fail "no case $NAME" ;;
esac
if [ $NAME = python-run ]; then
	set -- python3 $here/capture.py 100000000 $here/feed write 100000000 65536
else
	set -- $here/feed "$@"
fi
if [ -n "$COUNT" ]; then
	export ONCE=1
	$COUNT "$*"
else
	exec "$@"
fi
