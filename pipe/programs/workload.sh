#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# workload.sh NAME SOURCES
#
# Programs that everybody runs and that use pipes, on a tmpfs. SOURCES is the
# directory that sources.sh made: linux.tar.zst, the source of a kernel, and
# linux-history.git, a repository with its last commits. Prints "RESULT
# s_per_run VALUE", the seconds of one run: the median of RUNS runs (3, of the
# kernel build 1) after one that warms up and isn't timed.
#
#   kernel-build     make -j with all CPUs, defconfig, vmlinux. gcc runs with
#                    -pipe, the compiler writes to the assembler through a pipe,
#                    and make passes its job tokens through one
#   tar-zstd-tar     tar -c linux | zstd | tar --zstd -x
#   git-log-cat      git log -p | cat
#   git-archive-tar  git archive HEAD | tar -x
#   find-sort-uniq   find | sort | uniq -c, the names of all files, 20 times
#
# COUNT: a command that is put in front of the timed part, see slowpaths.sh. It
# runs once then.
NAME=$1 SOURCES=$2
D=/tmp/pipe-bench-workload
L=$D/log
fail() { echo "workload: $*" >&2; exit 1; }

# --- the timed part -----------------------------------------------------------
if [ "$1" = --part ]; then
	set -o pipefail
	case $2 in
	kernel-build)
		make -s -C $D/linux O=$D/build -j$(nproc) vmlinux ;;
	tar-zstd-tar)
		tar -c -C $D linux | zstd -q | tar --zstd -x -C $D/out ;;
	git-log-cat)
		# The oldest commits have no parents here: not all files as their diff.
		git -C $D/linux-history.git -c log.showRoot=false log -p | cat > /dev/null ;;
	git-archive-tar)
		git -C $D/linux-history.git archive HEAD | tar -x -C $D/out ;;
	find-sort-uniq)
		for i in $(seq 20); do
			find $D/linux -type f -printf '%f\n' | sort | uniq -c > /dev/null || exit 1
		done ;;
	*)
		exit 2 ;;
	esac
	exit
fi

# --- what it needs, once per boot ---------------------------------------------
mkdir -p $D && mountpoint -q $D || mount -t tmpfs -o size=40g tmpfs $D || fail "no tmpfs"
need() {
	[ -e $D/$1 ] && return
	case $1 in
	linux)
		tar --zstd -xf $SOURCES/linux.tar.zst -C $D ;;
	linux-history.git)
		cp -r $SOURCES/linux-history.git $D/ ;;
	build)
		make -s -C $D/linux O=$D/build defconfig ;;
	esac > $L 2>&1 || fail "cannot make $1: $(tail -n 2 $L | tr '\n' ' ')"
}
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
runs=${RUNS:-3} clean=:
case $NAME in
kernel-build)
	need linux; need build
	runs=${RUNS:-1} clean="make -s -C $D/linux O=$D/build clean" ;;
tar-zstd-tar)
	need linux
	clean="rm -rf $D/out" ;;
git-log-cat)
	need linux-history.git ;;
git-archive-tar)
	need linux-history.git
	clean="rm -rf $D/out" ;;
find-sort-uniq)
	need linux ;;
*)
	fail "no workload $NAME" ;;
esac

once() { # [COMMAND...] in front of it. bpftrace -c only starts ELF files.
	mkdir -p $D/out
	"$@" "/bin/bash $0 --part $NAME" > $L 2>&1 || fail "$NAME: $(tail -n 3 $L | tr '\n' ' ')"
}

if [ -n "$COUNT" ]; then
	once $COUNT
	$clean > /dev/null 2>&1
	exit 0
fi

# The compiler and everything else gets into the page cache.
if [ $NAME = kernel-build ]; then
	make -s -C $D/linux O=$D/build -j$(nproc) kernel/ lib/ > $L 2>&1 || fail "$(tail -n 3 $L | tr '\n' ' ')"
else
	once bash -c
fi
$clean > /dev/null 2>&1
for i in $(seq $runs); do
	t0=$(date +%s.%N)
	once bash -c
	t1=$(date +%s.%N)
	$clean > /dev/null 2>&1
	awk -v a=$t0 -v b=$t1 'BEGIN {printf "%.3f\n", b - a}'
done | sort -n | awk '{v[NR] = $1} END {if (!NR) exit 1; printf "RESULT s_per_run %.3f\n", (v[int((NR + 1) / 2)] + v[int(NR / 2) + 1]) / 2}'
