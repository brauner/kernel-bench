#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# lkp-tools.sh fetch DIR
# lkp-tools.sh build DIR OPT
#
# The programs with which Intel's kernel test robot measures pipes and splice(), for the
# cases of group:lkp and group:lkp2, see programs/lkp.sh. The robot (intel/lkp-tests at
# 8977f6e0d) always builds the newest ones. Here are the commits that were the newest on
# 2026-12-17, with what the robot changes in them.
#
# "fetch" gets the sources from GitHub to DIR, it needs autoconf and automake. "build" builds them into OPT/lkp, OPT is
# "opt" in the host file. It's done once, every machine gets the same programs. It
# downloads three packages of the distribution and only unpacks them: rt-tests for
# hackbench, libhwloc-dev for will-it-scale and libtirpc-dev for the headers of lmbench.
# Nothing is installed.
set -e
TOOLS="stress-ng ColinIanKing/stress-ng 3cfa5475e40e592da8daa817a728d08afe1ad7a5
netperf HewlettPackard/netperf afc51ff9764741da4ed6702651fba9d9c23f8557
lmbench intel/lmbench 106eafd753226d10bfe5b542392bce44c06f3adb
will-it-scale antonblanchard/will-it-scale 75f66e45697e6f5f49c33dd950c4e6b289198f8f
unixbench kdlucas/byte-unixbench 357c27188a54d3963bc4372dc7bf5c545e89e0fd"
usage() { sed -n '3,4s/^# *//p' "$0"; exit 1; }
[ -n "$2" ] || usage
mkdir -p "$2"
DIR=$(realpath "$2")
case $1 in
fetch)
	echo "$TOOLS" | while read -r name repo commit; do
		[ ! -s $DIR/$name-$commit.tar ] || continue
		t=$(mktemp -d)
		git -C $t init -q
		git -C $t fetch -q --depth 1 https://github.com/$repo.git $commit
		[ "$(git -C $t rev-parse FETCH_HEAD)" = $commit ]
		mkdir $t/x
		git -C $t archive --prefix=$name/ FETCH_HEAD | tar -x -C $t/x
		# Its configure is made here, the machines don't have autoconf.
		[ $name != netperf ] || (cd $t/x/netperf && sed -i 's/--add-missing/--add-missing --copy/' autogen.sh && ./autogen.sh && rm -r autom4te.cache) > $t/log 2>&1 || { tail $t/log; exit 1; }
		tar -c -C $t/x -f $DIR/$name-$commit.tar.new $name
		mv $DIR/$name-$commit.tar.new $DIR/$name-$commit.tar
		rm -rf $t
		echo "$name $commit"
	done
	exit ;;
build)
	[ -n "$3" ] || usage ;;
*)
	usage ;;
esac

mkdir -p "$3"
O=$(realpath "$3")/lkp
[ ! -s $O/BUILD ] || { echo "$O is there already"; cat $O/BUILD; exit 0; }
W=$(mktemp -d -p ${TMPDIR:-/tmp})
trap 'rm -rf $W' EXIT
rm -rf $O; mkdir -p $O/bin $O/lib
export LC_ALL=C
step() { local name=$1; shift; "$@" > $W/$name.log 2>&1 || { tail -n 20 $W/$name.log; echo "lkp-tools: $name failed"; exit 1; }; }
cd $W
echo "$TOOLS" > tools
while read -r name repo commit; do tar -x -m -f $DIR/$name-$commit.tar; done < tools

(cd $W && apt-get download rt-tests libhwloc-dev libhwloc15 libtirpc-dev) > $W/debs.log 2>&1 || { tail -n 5 $W/debs.log; exit 1; }
for d in *.deb; do dpkg-deb -x $d debs; done
cp debs/usr/bin/hackbench $O/bin/
inc=$W/debs/usr/include

step stress-ng make -C stress-ng -j"$(nproc)"
cp stress-ng/stress-ng $O/bin/

# The robot: sendfile_tcp_stream() doesn't assign len, which it then reports as an error.
sed -i 's/(netperf_sendfile/(len = netperf_sendfile/g' netperf/src/nettest_bsd.c
# Not the robot: netperf ends with "Please alter MAXCPUS in netlib.h and recompile" on a
# machine with more than 512 CPUs. It only sizes the arrays for the CPU utilization.
sed -i 's/^\(#define[ \t]*MAXCPUS[ \t]*\)512\>/\14096/' netperf/src/netlib.h
grep -q '^#define[ \t]*MAXCPUS[ \t]*4096' netperf/src/netlib.h || { echo "lkp-tools: MAXCPUS of netperf is not where it was"; exit 1; }
step configure sh -c "cd netperf && CFLAGS='-O2 -std=gnu89 -fcommon' ./configure --enable-demo --enable-unixdomain --enable-burst"
# All files are as old as each other here, so don't let it make configure again.
step netperf make -C netperf -j"$(nproc)" ACLOCAL=: AUTOMAKE=: AUTOCONF=: AUTOHEADER=:
cp netperf/src/netperf netperf/src/netserver $O/bin/

# With the options that its scripts/build finds out for Linux. Only what PIPE runs.
# lat_syscall isn't in the robot's pipe jobs: its stat and open/close are for the cases of
# the dentry reference count, group:dcache-lm.
for p in lat_pipe bw_pipe enough timing_o loop_o lat_syscall; do
	step lmbench-$p sh -c "cd lmbench/src && gcc -O -std=gnu89 -w -I$inc/tirpc -DRUSAGE -DHAVE_uint=1 -DHAVE_int64_t=1 -DHAVE_socklen_t=1 -DHAVE_DRAND48=1 -DHAVE_SCHED_SETAFFINITY=1 -o $O/bin/$p $p.c lib_timing.c lib_mem.c lib_stats.c lib_debug.c getopt.c lib_sched.c -lm"
done

so=$(find $W/debs -name 'libhwloc.so.15' | head -n 1)
cp -L $so $O/lib/
# open* and unlink* are the robot's will-it-scale jobs about names, group:dcache-wis.
for p in pipe1 context_switch1 open1 open2 open3 unlink1 unlink2; do
	step will-it-scale-$p sh -c "cd will-it-scale && gcc -Wall -O2 -g -I$inc -I$inc/$(gcc -print-multiarch) -c -o tests/$p.o tests/$p.c &&
		gcc -Wall -O2 -g -I$inc -I$inc/$(gcc -print-multiarch) main.c tests/$p.o $so -o $O/bin/${p}_processes &&
		gcc -DTHREADS -Wall -O2 -g -I$inc -I$inc/$(gcc -print-multiarch) main.c tests/$p.o -pthread $so -o $O/bin/${p}_threads"
done

# The robot: without -march=native.
sed -i '/^ *#/! s/-m\(arch\|tune\|cpu\)=native//g' unixbench/UnixBench/Makefile
! grep -v '^ *#' unixbench/UnixBench/Makefile | grep '=native' || { echo "lkp-tools: unixbench is still built for this CPU"; exit 1; }
step unixbench make -C unixbench/UnixBench pgms/pipe pgms/context1 pgms/execl pgms/spawn
cp unixbench/UnixBench/pgms/pipe $O/bin/unixbench-pipe
cp unixbench/UnixBench/pgms/context1 $O/bin/unixbench-context1
cp unixbench/UnixBench/pgms/spawn $O/bin/unixbench-spawn
# execl starts itself again as $UB_BINDIR/execl, so it needs that name somewhere.
mkdir -p $O/ub
cp unixbench/UnixBench/pgms/execl $O/ub/execl
cp unixbench/UnixBench/pgms/execl $O/bin/unixbench-execl

# What they need beside the C library, for machines that don't have it.
for b in $O/bin/*; do LD_LIBRARY_PATH=$O/lib ldd $b | awk '$3 ~ /^\// {print $3}'; done | sort -u | grep -v '/lib\(c\|m\|pthread\|rt\|dl\|resolv\)\.so' | while read -r l; do [ -e $O/lib/$(basename $l) ] || cp -L $l $O/lib/; done
{
	while read -r name repo commit; do echo "$name $repo $commit"; done < tools
	for d in *.deb; do dpkg-deb -W $d; done | tr '\t' ' '
	echo "netperf with MAXCPUS 4096 instead of 512"
	echo "built with $(gcc --version | head -n 1), $(ldd --version | head -n 1)"
} > $O/BUILD.new
mv $O/BUILD.new $O/BUILD
cat $O/BUILD
ls -la $O/bin $O/lib
