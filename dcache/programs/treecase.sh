#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# treecase.sh TARBALL WHAT [N]
#
# A kernel source tree on a tmpfs and what people do with one: about 95000
# files in 6000 directories, so every case is mostly names. TARBALL is
# linux.tar.zst of "sources". Prints "RESULT s_per_run VALUE".
#
#   untar     unpack the tree: a create of every name
#   rm        rm -rf of a tree that was just unpacked: an unlink of every name
#   du N      N times "du -s" of the one tree at the same time: a stat() of
#             every name, and with N > 1 everybody takes the same dentries
#   open N    N times at the same time: the first byte of every file, so an
#             open() and a close() of every file
#
# N is a number or a percentage of the CPUs, 1 if it is left out. The tree
# that du and open use is unpacked once per boot and isn't timed, each of
# them goes over it once before the time starts.
T=$1 WHAT=$2 N=${3:-1}
D=/tmp/dentry-bench-tree
CPUS=$(nproc)
fail() { echo "treecase: $*" >&2; exit 1; }
case $N in *%) N=$((CPUS * ${N%\%} / 100)); [ $N -gt 0 ] || N=1;; esac
mkdir -p $D && mountpoint -q $D || mount -t tmpfs -o size=8g,nr_inodes=1m tmpfs $D || fail "no tmpfs"
[ -s $D/linux.tar ] || { zstd -q -d -f $T -o $D/linux.tar.new && mv $D/linux.tar.new $D/linux.tar; } || fail "cannot unpack $T"
tree() { [ -d $D/tree/linux ] || { mkdir -p $D/tree && tar -xf $D/linux.tar -C $D/tree; } || fail "cannot unpack the tree"; }
# TIMES passes of one worker
one() {
	local i
	for i in $(seq $2); do
		case $1 in
		du) du -s $D/tree > /dev/null || exit 1 ;;
		open) find $D/tree -type f -print0 | xargs -0 head -q -c 1 > /dev/null || exit 1 ;;
		esac
	done
}
timed() { awk -v a=$1 -v b=$2 -v n=${3:-1} 'BEGIN {printf "RESULT s_per_run %.4f\n", (b - a) / n}'; }
case $WHAT in
untar)
	rm -rf $D/u && mkdir $D/u || fail mkdir
	t0=$(date +%s.%N)
	tar -xf $D/linux.tar -C $D/u || fail tar
	t1=$(date +%s.%N)
	rm -rf $D/u
	timed $t0 $t1 ;;
rm)
	rm -rf $D/r && mkdir $D/r && tar -xf $D/linux.tar -C $D/r || fail tar
	t0=$(date +%s.%N)
	rm -rf $D/r || fail rm
	t1=$(date +%s.%N)
	timed $t0 $t1 ;;
du|open)
	tree
	passes=10; [ $WHAT = open ] && passes=3
	one $WHAT 1
	p=
	t0=$(date +%s.%N)
	for i in $(seq $N); do one $WHAT $passes & p="$p $!"; done
	for i in $p; do wait $i || fail "a $WHAT failed"; done
	t1=$(date +%s.%N)
	timed $t0 $t1 $passes
	echo "ALSO tasks $N" ;;
*)
	fail "what is $WHAT?" ;;
esac
