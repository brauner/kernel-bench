#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# usecase.sh NAME SOURCES OPT
#
# Real programs with a pipe in them, run the way people run them: the use-cases
# U4, U6, U7 and U9. SOURCES is the directory
# that sources.sh made, OPT the one with the cat and sort that coreutils.sh
# built; wc and grep are the machine's. Everything is on a tmpfs. What is read through a filesystem is on an
# ext4 or an XFS on a loop device whose image is on that tmpfs, and is written
# after this script is bound to the CPUs of one L3 cache, like real.sh.
#
# The timed part runs in a cgroup of its own with the cpu and memory controllers
# on. So the pages of its pipes are charged to a cgroup, as in a login session
# or a container, and its CPU time is the cgroup's: of everything that the part
# started, with nothing attached to any task. One run warms up, then RUNS runs
# (3) are timed:
#   RESULT s_per_run VALUE		the median
#   ALSO cpu_s_per_run VALUE		user and system, the median
#   ALSO user_s_per_run VALUE
#   ALSO system_s_per_run VALUE
# The web server is asked by wrk for 10 s, once, after one second that isn't
# counted:
#   RESULT us_per_request VALUE		10 s over the requests that were answered
#   ALSO requests_per_s VALUE
#   ALSO MiB_per_s VALUE
#   ALSO server_cpu_us_per_request VALUE	of nginx' cgroup, without wrk
#
#   uc7-py-run		20 times subprocess.run(["cat", FILE], capture_output=True),
#			FILE has 100 MB
#   uc7-py-asyncio	the same with asyncio.create_subprocess_exec(), communicate()
#   uc7-go-output	the same with exec.Command("cat", FILE).Output()
#   uc7-py-small	5000 times subprocess.run(["git", "--version"], capture_output=True)
#   uc4-CAT-READER-FS-PIECE	CAT FILE | READER, 4 GiB of text on FS (ext4, xfs) that
#			was written PIECE (1m: large folios, 4k: single pages) at a
#			time. CAT: "cat" is GNU cat 9.12 of OPT, which makes its pipe
#			512 KiB and splices the file into it; "cat97" is GNU cat 9.7
#			of OPT, what Debian 13 has: read() and write() of 256 KiB
#			into a pipe that stays at 64 KiB; "syscat" is the machine's
#			own (on Ubuntu 26.04 the one of uutils: 1 MiB and splice).
#			READER: wc (wc -l, reads of 64 KiB), grep (grep -c
#			mutex_lock, 96 KiB), zstd (zstd -1 -T0 to /dev/null, 128 KiB)
#			or dd (dd bs=1M to /dev/null, as much as the pipe holds)
#   uc4-grep-sort-uniq	grep -h mutex_lock -r linux/ | sort | uniq -c | sort -rn | head
#   uc6-clone		git clone --no-local --bare linux-history.git
#   uc6-fetch		git fetch of the same through file://, into an empty repository
#   uc9-nginx-SIZE	nginx with sendfile on, wrk -t8 -c64 through loopback asks
#			for one file of SIZE (4k, 64k, 1m, 100m)
#   uc9-nginx-log-SIZE	the same with the access log on nginx' standard output,
#			which is a pipe that cat > /dev/null reads, as in a container
#   uc9-cat-socket	20 times cat of the 100 MB into a socket: Node's
#			child_process.execFileSync() gives its child a socket pair
#			and no pipe, and GNU cat splices the file into it through a
#			pipe that only cat itself touches
#   versions		which programs these are
#
# COUNT: a command that is put in front of the timed part, see slowpaths.sh. It
# runs once then, and not in the cgroup. UC_DIR: a directory on a tmpfs to use
# instead of mounting one at /tmp/pipe-bench-usecase.
NAME=$1 SOURCES=$2 OPT=$3
here=$(cd "$(dirname "$0")" && pwd)
D=${UC_DIR:-/tmp/pipe-bench-usecase}
L=$D/log
CG=/sys/fs/cgroup
PATH=$PATH:/usr/sbin:/sbin
fail() { echo "usecase: $*" >&2; exit 1; }

# --- the timed part -----------------------------------------------------------
if [ "$1" = --part ]; then
	B=$UC_BIN
	file=$D/file100m
	case $2 in
	uc7-py-run)
		python3 $here/captures.py run 20 100000000 $B/cat $file ;;
	uc7-py-asyncio)
		python3 $here/captures.py asyncio 20 100000000 $B/cat $file ;;
	uc7-go-output)
		$D/gocapture 20 100000000 $B/cat $file ;;
	uc9-cat-socket)
		node $here/capture.js 20 100000000 $B/cat $file ;;
	uc7-py-small)
		python3 $here/captures.py run 5000 0 git --version ;;
	uc4-cat-*|uc4-cat97-*|uc4-syscat-*)
		set -o pipefail
		IFS=- read -r _ cat what fs piece <<< "$2"
		case $cat in cat) cat=$B/cat ;; cat97) cat=$UC_CAT97 ;; *) cat=$(command -v cat) ;; esac
		case $what in
		wc)
			n=$($cat $D/$fs/text-$piece | wc -l) ;;
		grep)
			n=$($cat $D/$fs/text-$piece | grep -c mutex_lock) ;;
		zstd)
			$cat $D/$fs/text-$piece | zstd -q -1 -T0 -c > /dev/null; exit ;;
		dd)
			$cat $D/$fs/text-$piece | dd bs=1M of=/dev/null status=none; exit ;;
		esac
		[ "$n" = "$(cat $D/expect-$what)" ] || { echo "$n lines instead of $(cat $D/expect-$what)" >&2; exit 1; } ;;
	uc4-grep-sort-uniq)
		# head ends first and sort gets a SIGPIPE: that is how it is run.
		[ -n "$(grep -h mutex_lock -r $D/linux/ | $B/sort | uniq -c | $B/sort -rn | head)" ] ;;
	uc6-clone)
		git clone -q --no-local --bare $D/linux-history.git $D/out/clone.git ;;
	uc6-fetch)
		git init -q --bare -b main $D/out/fetch.git &&
		git -C $D/out/fetch.git -c protocol.file.allow=always fetch -q --no-tags file://$D/linux-history.git main ;;
	*)
		exit 2 ;;
	esac
	exit
fi

B=$OPT/coreutils-9.12/bin
[ -x $B/cat ] && [ -x $B/sort ] || fail "no coreutils 9.12 in $OPT, see coreutils.sh"
export UC_BIN=$B UC_CAT97=$OPT/coreutils-9.7/bin/cat LC_ALL=C
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'

if [ "$NAME" = versions ]; then
	for p in "$B/cat --version" "$UC_CAT97 --version" "cat --version" "wc --version" "dd --version" "grep --version" "zstd --version" "python3 --version" "git --version" "go version" "node --version" "nginx -v" "wrk --version"; do
		$p 2>&1 | head -n 1
	done | tr '\n' ';'
	echo
	exit
fi

# The third L3 cache of 16 CPUs or the fifth one of 8, not the one of CPU 0. Before
# anything is written: the files have to be in the memory of the node that reads them.
cpu=$(($(nproc --all) > 32 ? 32 : 0))
l3=$(cat /sys/devices/system/cpu/cpu$cpu/cache/index3/shared_cpu_list 2> /dev/null)
# The CPUs that this script may use at all: a server gets those that are left of them.
allowed=$(python3 -c "import os; print(','.join(map(str, sorted(os.sched_getaffinity(0)))))")
[ -z "$l3" ] || taskset -p -c $l3 $$ > /dev/null || fail "cannot run on CPUs $l3"

# --- cgroups ------------------------------------------------------------------
[ -e $CG/cgroup.controllers ] || { mkdir -p $CG && mount -t cgroup2 none $CG; } || fail "no cgroup v2"
cgroup() { # NAME: a cgroup of its own, empty, with the cpu and memory controllers
	local c=$CG/pipe-bench-$1
	grep -qw cpu $CG/cgroup.subtree_control && grep -qw memory $CG/cgroup.subtree_control ||
		echo "+cpu +memory" > $CG/cgroup.subtree_control || fail "cannot turn the cpu and memory controllers on"
	[ -d $c ] || mkdir $c || fail "cannot make $c"
	[ -e $c/cpu.stat ] && [ -e $c/memory.current ] || fail "$c has no cpu or memory controller"
	echo $c
}
cpu_of() { awk '$1 == "usage_usec" {a = $2} $1 == "user_usec" {u = $2} $1 == "system_usec" {s = $2} END {print a, u, s}' $1/cpu.stat; }
inside() { # CGROUP COMMAND...: run it in there
	( echo $BASHPID > $1/cgroup.procs && shift && exec "$@" )
}

# --- what it needs, once per boot ---------------------------------------------
mkdir -p $D || fail "no $D"
[ -n "$UC_DIR" ] || mountpoint -q $D || mount -t tmpfs -o size=56g tmpfs $D || fail "no tmpfs"
mkdir -p $D/out
filesystem() { # ext4|xfs: 9 GiB, for two files of 4 GiB
	mountpoint -q $D/$1 && return
	mkdir -p $D/$1 && truncate -s 9G $D/$1.img || return 1
	if [ $1 = ext4 ]; then mkfs.ext4 -q -F $D/$1.img; else mkfs.xfs -q -f $D/$1.img; fi && mount -o loop $D/$1.img $D/$1
}
need() {
	[ -e $D/$1.ok ] && return
	case $1 in
	file100m)
		python3 -c 'import random, sys; random.seed(1); sys.stdout.buffer.write(random.randbytes(100000000))' > $D/file100m ;;
	gocapture)
		GOCACHE=$D/gocache GO111MODULE=off go build -o $D/gocapture $here/capture.go ;;
	linux)
		tar --zstd -xf $SOURCES/linux.tar.zst -C $D ;;
	linux-history.git)
		cp -r $SOURCES/linux-history.git $D/ ;;
	expect)
		[ -s $SOURCES/text.4g ] && wc -l < $SOURCES/text.4g > $D/expect-wc && { grep -c mutex_lock $SOURCES/text.4g > $D/expect-grep; [ -s $D/expect-grep ]; } ;;
	text-*)	# text-FS-PIECE
		IFS=- read -r _ fs piece <<< "$1"
		filesystem $fs && dd if=$SOURCES/text.4g of=$D/$fs/text-$piece bs=${piece^^} status=none ;;
	www)
		filesystem ext4 && mkdir -p $D/ext4/www && python3 -c '
import random, sys
random.seed(2)
for name, size in (("4k", 4096), ("64k", 65536), ("1m", 1048576), ("100m", 104857600)):
    with open("%s/file-%s" % (sys.argv[1], name), "wb") as f:
        f.write(random.randbytes(size))' $D/ext4/www && chmod 755 $D $D/ext4 $D/ext4/www ;;
	esac > $L 2>&1 || fail "cannot make $1: $(tail -n 2 $L | tr '\n' ' ')"
	touch $D/$1.ok
}

# --- the web server -----------------------------------------------------------
if [ "${NAME#uc9-nginx-}" != "$NAME" ]; then
	command -v nginx > /dev/null && command -v wrk > /dev/null || fail "no nginx or no wrk"
	size=${NAME##*-}
	need www
	[ -s $D/ext4/www/file-$size ] || fail "no file of $size"
	log=off
	[ "${NAME#uc9-nginx-log-}" = "$NAME" ] || log=/dev/stdout
	mkdir -p $D/nginx
	# What Ubuntu's nginx.conf has that matters here: a worker per CPU, sendfile and tcp_nopush on.
	# The workers are www-data's as on Ubuntu, where there is such a user.
	user=
	id www-data > /dev/null 2>&1 && user="user www-data;"
	cat > $D/nginx/nginx.conf <<-EOF
	$user
	worker_processes auto;
	pid $D/nginx/nginx.pid;
	error_log $D/nginx/error.log;
	daemon off;
	events { worker_connections 768; }
	http {
		sendfile on;
		tcp_nopush on;
		access_log $log;
		client_body_temp_path $D/nginx/body;
		proxy_temp_path $D/nginx/proxy;
		fastcgi_temp_path $D/nginx/fastcgi;
		uwsgi_temp_path $D/nginx/uwsgi;
		scgi_temp_path $D/nginx/scgi;
		server { listen 127.0.0.1:8080; root $D/ext4/www; }
	}
	EOF
	server=$(cgroup uc-server) || exit 1
	rm -f $D/nginx/nginx.pid
	# wrk has the CPUs of this script's L3 cache, nginx all others.
	others=$(python3 -c "
import os, sys
mine = os.sched_getaffinity(0)
rest = sorted(set(map(int, sys.argv[1].split(','))) - mine) or sorted(mine)
print(','.join(map(str, rest)))" $allowed)
	if [ $log = off ]; then
		inside $server taskset -c $others nginx -p $D/nginx -e $D/nginx/error.log -c $D/nginx/nginx.conf > $L 2>&1 &
	else
		inside $server bash -c "taskset -c $others nginx -p $D/nginx -e $D/nginx/error.log -c $D/nginx/nginx.conf 2> $L | cat > /dev/null" &
	fi
	stop() { [ -s $D/nginx/nginx.pid ] && kill -QUIT $(cat $D/nginx/nginx.pid) 2> /dev/null; wait 2> /dev/null; }
	trap stop EXIT
	url=http://127.0.0.1:8080/file-$size
	for i in $(seq 100); do [ -s $D/nginx/nginx.pid ] && break; sleep 0.1; done
	wrk -t8 -c64 -d1s $url > /dev/null 2>&1 || fail "wrk: $(tail -n 2 $L $D/nginx/error.log 2> /dev/null | tr '\n' ' ')"
	read -r a0 _ _ <<< "$(cpu_of $server)"
	out=$(wrk -t8 -c64 -d10s $url 2>&1) || fail "wrk: $out"
	read -r a1 _ _ <<< "$(cpu_of $server)"
	echo "$out" | grep -q "Non-2xx" && fail "wrk got errors: $(echo "$out" | grep Non-2xx | tr -s ' ') $(tail -n 1 $D/nginx/error.log 2> /dev/null | cut -c1-200)"
	echo "$out" | awk -v cpu=$((a1 - a0)) '
	$1 == "Requests/sec:" {rps = $2}
	$1 == "Transfer/sec:" {v = $2 + 0; u = $2; sub(/^[0-9.]+/, "", u); mib = v * (u == "GB" ? 1024 : u == "MB" ? 1 : u == "KB" ? 1 / 1024 : 1 / 1048576)}
	$2 == "requests" && $3 == "in" {n = $1}
	END {
		if (!rps || !n) exit 1
		printf "RESULT us_per_request %.3f\n", 1e6 / rps
		printf "ALSO requests_per_s %.1f\nALSO MiB_per_s %.1f\nALSO server_cpu_us_per_request %.3f\n", rps, mib, cpu / n
	}' || fail "cannot read what wrk said: $(echo "$out" | tail -n 4 | tr '\n' ' ')"
	exit 0
fi

# --- everything else ----------------------------------------------------------
runs=${RUNS:-3} clean=:
case $NAME in
uc7-py-run|uc7-py-asyncio|uc9-cat-socket)
	need file100m ;;
uc7-go-output)
	need file100m; need gocapture ;;
uc7-py-small)
	;;
uc4-cat-*|uc4-cat97-*|uc4-syscat-*)
	[ "${NAME#uc4-cat97-}" = "$NAME" ] || [ -x $UC_CAT97 ] || fail "no GNU cat 9.7 in $OPT, see coreutils.sh"
	IFS=- read -r _ _ what fs piece <<< "$NAME"
	case $what-$fs-$piece in wc-*|grep-*|zstd-*|dd-*) ;; *) fail "no case $NAME" ;; esac
	case $fs-$piece in ext4-1m|ext4-4k|xfs-1m|xfs-4k) ;; *) fail "no case $NAME" ;; esac
	need expect; need text-$fs-$piece
	runs=${RUNS:-5} ;;
uc4-grep-sort-uniq)
	need linux
	runs=${RUNS:-5} ;;
uc6-clone|uc6-fetch)
	need linux-history.git
	clean="rm -rf $D/out/clone.git $D/out/fetch.git" ;;
*)
	fail "no case $NAME" ;;
esac

once() { # [COMMAND...] in front of it. bpftrace -c only starts ELF files.
	"$@" "/bin/bash $0 --part $NAME" > $L 2>&1 || fail "$NAME: $(tail -n 3 $L | tr '\n' ' ')"
}
if [ -n "$COUNT" ]; then
	once $COUNT
	$clean > /dev/null 2>&1
	exit 0
fi

part=$(cgroup uc-part) || exit 1
inside $part /bin/bash $0 --part $NAME > $L 2>&1 || fail "$NAME: $(tail -n 3 $L | tr '\n' ' ')"
$clean > /dev/null 2>&1
: > $D/runs.txt
for i in $(seq $runs); do
	read -r a0 u0 s0 <<< "$(cpu_of $part)"
	t0=$(date +%s.%N)
	inside $part /bin/bash $0 --part $NAME > $L 2>&1 || fail "$NAME: $(tail -n 3 $L | tr '\n' ' ')"
	t1=$(date +%s.%N)
	read -r a1 u1 s1 <<< "$(cpu_of $part)"
	$clean > /dev/null 2>&1
	echo "$t0 $t1 $((a1 - a0)) $((u1 - u0)) $((s1 - s0))" >> $D/runs.txt
done
awk '
function median(v, n,   i, j, t) {
	for (i = 2; i <= n; i++) for (j = i; j > 1 && v[j - 1] > v[j]; j--) { t = v[j]; v[j] = v[j - 1]; v[j - 1] = t }
	return (v[int((n + 1) / 2)] + v[int(n / 2) + 1]) / 2
}
{w[NR] = $2 - $1; c[NR] = $3 / 1e6; u[NR] = $4 / 1e6; s[NR] = $5 / 1e6}
END {
	if (!NR) exit 1
	printf "RESULT s_per_run %.4f\n", median(w, NR)
	printf "ALSO cpu_s_per_run %.4f\nALSO user_s_per_run %.4f\nALSO system_s_per_run %.4f\n", median(c, NR), median(u, NR), median(s, NR)
}' $D/runs.txt
