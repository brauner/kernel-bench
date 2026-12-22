#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# kbuildcase.sh TARBALL [JOBS]
#
# A real user of the jobserver: build a kernel (defconfig, vmlinux) from
# TARBALL on a tmpfs with make -jJOBS (default: the number of CPUs, "2x": twice
# that, "half": half of it). make and its sub-makes hand the job tokens around through a pipe. Prints "RESULT
# s_per_run VALUE", the seconds that make took, after one build that warms the
# page cache and isn't timed. Needs about 4 GB of memory for the tree.
T=$1 J=${2:-$(nproc)}
[ "$J" = 2x ] && J=$((2 * $(nproc)))
[ "$J" = half ] && J=$(($(nproc) / 2))
D=/tmp/pipe-bench-kbuild
fail() { echo "kbuildcase: $*" >&2; exit 1; }
mkdir -p $D && mountpoint -q $D || mount -t tmpfs -o size=12g tmpfs $D || fail "no tmpfs"
if [ ! -d $D/linux ]; then
	tar --zstd -xf $T -C $D || fail "cannot unpack $T"
	make -s -C $D/linux defconfig > $D/log 2>&1 || fail "defconfig: $(tail -n 2 $D/log)"
	make -s -C $D/linux -j$J vmlinux > $D/log 2>&1 || fail "$(tail -n 3 $D/log | tr '\n' ' ')"
	make -s -C $D/linux clean > /dev/null 2>&1
fi
t0=$(date +%s.%N)
make -s -C $D/linux -j$J vmlinux > $D/log 2>&1 || fail "$(tail -n 3 $D/log | tr '\n' ' ')"
t1=$(date +%s.%N)
make -s -C $D/linux clean > /dev/null 2>&1
awk -v a=$t0 -v b=$t1 'BEGIN {printf "RESULT s_per_run %.3f\n", b - a}'
