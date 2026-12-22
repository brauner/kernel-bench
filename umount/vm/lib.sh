# shellcheck shell=sh
# umount-bench: guest-side library, sourced by /init (busybox ash).
#
# Every knob comes from the kernel command line: the kernel hands unknown
# key=value parameters to init as environment variables, so
# "bench_suite=throughput bench_tag=base bench_workers=1,8" is all the host
# has to append.  Lists are comma separated.  The records the suites print
# are documented in docs/records.md.

T=/sys/kernel/tracing
NCPU=1
TAG=?

list() { echo "$1" | tr ',' ' '; }

bench_boot() {
	export PATH=/bin:/usr/bin
	mount -t proc proc /proc
	mount -t sysfs sysfs /sys
	mount -t devtmpfs dev /dev
	mount -t tmpfs -o size="${bench_tmpsize:-8g}" tmpfs /tmp
	mkdir -p $T /sys/kernel/debug
	mount -t tracefs tracefs $T 2>/dev/null
	mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null
	echo 100000000 > /proc/sys/fs/mount-max
	TAG=${bench_tag:-$(uname -r)}
	export TAG BENCH_TAG="$TAG"
	NCPU=$(grep -c ^processor /proc/cpuinfo)
	# perf, when mkinitrd.py packed the host's binary with its libraries
	[ -x /usr/bin/perf ] && export LD_LIBRARY_PATH=/lib:/lib64:/usr/lib HOME=/tmp
	echo "===== BENCH START suite=${bench_suite:-?} k=$TAG kernel=$(uname -r) cpus=$NCPU"
}

bench_end() {
	echo "===== BENCH END suite=${bench_suite:-?} k=$TAG"
	sync
	sleep 2	# let the serial console drain before the machine goes away
	poweroff -f
}

# the trees the throughput modes clone and the directories every mode needs
setup_trees() {
	mkdir -p /nsb /ds/flat /ds/chain /ds/one /mu /lt /new /src /sb /pr /stage /mnt
	# 16 children in the init namespace: what a namespace copy has to copy
	mount -t tmpfs t /nsb
	i=0; while [ $i -lt 16 ]; do mkdir /nsb/c$i; mount -t tmpfs t /nsb/c$i; i=$((i+1)); done
	mount -t tmpfs t /ds/flat
	i=0; while [ $i -lt 16 ]; do mkdir /ds/flat/c$i; mount -t tmpfs t /ds/flat/c$i; i=$((i+1)); done
	mount -t tmpfs t /ds/chain
	d=/ds/chain; i=0; while [ $i -lt 16 ]; do mkdir $d/c; mount -t tmpfs t $d/c; d=$d/c; i=$((i+1)); done
	mount -t tmpfs t /ds/one
	echo "mounts in the init namespace: $(wc -l < /proc/self/mounts)"
}

# MEM k= tag= memfree_kb= slab_kb= percpu_kb= mnt_cache=
mem() {
	echo "MEM k=$TAG tag=$1 $(awk '/^MemFree:/ {a=$2} /^Slab:/ {b=$2} /^Percpu:/ {c=$2} END {printf "memfree_kb=%s slab_kb=%s percpu_kb=%s", a, b, c}' /proc/meminfo) mnt_cache=$(awk '$1 == "mnt_cache" {print $2}' /proc/slabinfo)"
}

# The functions the profiler watches: the teardown path of mainline and the
# names the vacant-mount series adds.  Names a kernel does not have are skipped.
FN_DEFAULT="umount_tree namespace_unlock propagate_umount dissolve_on_fput
mntput_no_expire_slowpath mntput_final_locked
mntput_unmounted cleanup_mnt mnt_get_count vacate_mount
vacant_mount_released vacant_mount_put free_vacant_mount
synchronize_rcu_expedited copy_tree clone_mnt shrink_dentry_list"

prof_on() {
	[ -f $T/function_profile_enabled ] || { echo "no function profiler (CONFIG_FUNCTION_PROFILER)"; return 1; }
	echo 0 > $T/function_profile_enabled
	echo > $T/set_ftrace_filter
	for f in $(list "${bench_fn:-$FN_DEFAULT}"); do echo "$f" >> $T/set_ftrace_filter 2>/dev/null; done
	echo 1 > $T/function_profile_enabled
}

# FPROF k= tag= fn= hits= us=   (one line per function that was hit, summed over the cpus)
prof_off() {
	[ -f $T/function_profile_enabled ] || return 1
	echo 0 > $T/function_profile_enabled
	cat $T/trace_stat/function* | awk -v k="$TAG" -v tag="$1" '
		$1 ~ /^[a-zA-Z_]/ && $2 ~ /^[0-9]+$/ { h[$1] += $2; t[$1] += $3 }
		END { for (f in h) if (h[f]) printf "FPROF k=%s tag=%s fn=%s hits=%d us=%.1f\n", k, tag, f, h[f], t[f] }' | sort
}

# --- suites ---------------------------------------------------------------

# tdbench: bench_modes bench_workers bench_reps bench_secs bench_prof (1: a
# profiled single-worker run per mode, reported as TDP + FPROF lines)
suite_throughput() {
	setup_trees
	modes=$(list "${bench_modes:-nsdeath,nsuserns,dissolveflat,dissolvechain,dissolveone,dissolveheld,dissolvechainheld,mountumount,lazytree,detachlocked}")
	workers=$(list "${bench_workers:-1,8}")
	reps=${bench_reps:-3}
	secs=${bench_secs:-2}
	for m in $modes; do
		for w in $workers; do
			r=0; while [ $r -lt "$reps" ]; do tdbench -k "$TAG" -m "$m" -w "$w" -d "$secs"; r=$((r+1)); done
		done
	done
	[ "${bench_prof:-1}" = 1 ] || return 0
	for m in $modes; do
		prof_on || return 0
		tdbench -k "$TAG" -m "$m" -w "${bench_profworkers:-1}" -d "$secs" | sed 's/^TD /TDP /'
		prof_off "$m"
	done
}

# scalebench at growing N: bench_n (bind/nsdeath/held), bench_sbn (sbmount),
# bench_detachn, bench_propns (MxK list), bench_overlap (iterations), bench_prof
# (0/1: function profiler around detach, propns and overlap; adds a few percent)
suite_scale() {
	setup_trees
	prof=${bench_prof:-0}
	mem start
	for n in $(list "${bench_n:-1000,10000,100000,1000000}"); do
		scalebench -k "$TAG" bind "$n"
		scalebench -k "$TAG" nsdeath "$n"
		scalebench -k "$TAG" held "$n"
	done
	mem after-trees
	for n in $(list "${bench_sbn:-1000,10000,100000}"); do scalebench -k "$TAG" sbmount "$n"; done
	for n in $(list "${bench_detachn:-1000,10000,100000}"); do
		[ "$prof" = 1 ] && prof_on
		scalebench -k "$TAG" detach "$n"
		[ "$prof" = 1 ] && prof_off "detach-$n"
	done
	for mk in $(list "${bench_propns:-100x16,1000x16,100x1000,1000x128}"); do
		[ "$prof" = 1 ] && prof_on
		scalebench -k "$TAG" propns "${mk%x*}" "${mk#*x}"
		[ "$prof" = 1 ] && prof_off "propns-$mk"
	done
	for i in $(list "${bench_overlap:-10,14,17,19}"); do
		[ "$prof" = 1 ] && prof_on
		unshare -m scalebench -k "$TAG" overlap "$i"
		[ "$prof" = 1 ] && prof_off "overlap-$i"
	done
	mem end
}

# repeated propagated umounts for medians: bench_propns bench_reps
suite_propns() {
	setup_trees
	r=0
	while [ $r -lt "${bench_reps:-7}" ]; do
		for mk in $(list "${bench_propns:-1000x128,100x1000}"); do
			scalebench -k "$TAG" propns "${mk%x*}" "${mk#*x}"
		done
		r=$((r+1))
	done
}

# the held tree at N with the function profiler: bench_n bench_reps (unprofiled reps first)
suite_heldprof() {
	setup_trees
	for n in $(list "${bench_n:-1000000}"); do
		r=0; while [ $r -lt "${bench_reps:-2}" ]; do scalebench -k "$TAG" held "$n"; r=$((r+1)); done
		prof_on || return 0
		scalebench -k "$TAG" held "$n"
		prof_off "held-$n"
	done
}

# The callchains of a perf.data folded by perf script (any perf version):
# "COUNT leaf;caller;...;root" per distinct chain of the samples of one comm.
# perf script prints a header line per sample (the comm), then one indented
# line per frame (address and symbol), then an empty line.  --no-inline keeps
# perf from running addr2line on the binaries, which some builds cannot.
perf_fold() {
	perf script -i "$1" --no-inline -F comm,ip,sym 2>/dev/null | awk -v want="${2:-tdbench}" '
		function flush() { if (chain != "" && comm == want) n[chain]++; chain = "" }
		/^[[:space:]]+[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]+ / {
			f = $2; sub(/\+0x[0-9a-f]+$/, "", f)
			chain = (chain == "" ? f : chain ";" f); next
		}
		{ flush(); comm = $1 }
		END { flush(); for (c in n) printf "%d %s\n", n[c], c }' | sort -rn
}

# the folded chains ending in $2 (the callers of a lock slow path), as percent of all folded samples
perf_callers() {
	local top=${3:-20}
	awk -v s="$2" '
		{ total += $1; if ($2 == s || index($2, s ";") == 1) c[NR] = $0 }
		END { for (i in c) { split(c[i], a, " "); printf "%6.2f%% %s\n", 100 * a[1] / total, substr(c[i], length(a[1]) + 2, 300) } }' "$1" | sort -rn | head -n "$top"
}

# perf record around tdbench: bench_modes bench_workers bench_secs bench_freq
# bench_syms (lock slow paths whose callers are listed); needs mkinitrd.py --perf
suite_perf() {
	command -v perf >/dev/null || { echo "no perf in the initramfs (mkinitrd.py --perf)"; return 1; }
	setup_trees
	echo 0 > /proc/sys/kernel/kptr_restrict
	echo -1 > /proc/sys/kernel/perf_event_paranoid
	perf version
	for m in $(list "${bench_modes:-dissolveheld,dissolvechain}"); do
		for w in $(list "${bench_workers:-8}"); do
			echo "===== PERF k=$TAG m=$m w=$w"
			perf record -q -a -g -F "${bench_freq:-2000}" -o /tmp/perf.data -- tdbench -k "$TAG" -m "$m" -w "$w" -d "${bench_secs:-3}" 2>/tmp/perf.err
			grep -v '^$' /tmp/perf.err | head -3
			echo "----- samples by comm"
			perf report -i /tmp/perf.data --stdio --no-children --sort comm -g none 2>/dev/null | grep -E '^#.*(Event count|Samples)|^\s+[0-9]' | head -8
			echo "----- tdbench, flat (no children), symbols above ${bench_pct:-0.7}%"
			perf report -i /tmp/perf.data --stdio --no-children --comms tdbench --sort sym -g none --percent-limit "${bench_pct:-0.7}" 2>/dev/null | grep -E '^\s+[0-9]' | head -60
			perf_fold /tmp/perf.data > /tmp/perf.folded
			for s in $(list "${bench_syms:-queued_spin_lock_slowpath,native_queued_spin_lock_slowpath,osq_lock,rwsem_spin_on_owner}"); do
				grep -q " $s[;]*" /tmp/perf.folded || continue
				echo "----- callers of $s (folded, percent of the tdbench samples)"
				perf_callers /tmp/perf.folded "$s" "${bench_top:-20}"
			done
			rm -f /tmp/perf.data /tmp/perf.folded
		done
	done
}

# the kernel selftests packed into /t (mkinitrd.py --selftests): TAP results only
suite_selftests() {
	for t in /t/*; do
		[ -x "$t" ] || continue
		echo "=== BEGIN $(basename "$t")"
		"$t" 2>&1 | grep -E '^(ok|not ok|# Totals|# SKIP)|_test\.c:'
		echo "=== END $(basename "$t")"
	done
	echo "--- loop devices left configured: $(ls /sys/block/loop*/loop/backing_file 2>/dev/null | wc -l)"
	mem selftests
}

# pinbench: bench_n (clone), bench_freshn and bench_kids (fresh)
suite_pin() {
	setup_trees
	pinbench -k "$TAG" clone "${bench_n:-10000}"
	pinbench -k "$TAG" fresh "${bench_freshn:-2000}" "${bench_kids:-16}"
}


# fanotify mount notifications (FAN_REPORT_MNT, FAN_MARK_MNTNS): notifybench
# with bench_groups groups watching the namespace, bench_n flat binds (one
# event per mount(2), then one detach of the tree), bench_propk self-bind
# rounds (2^(k-1) attaches in one hold), bench_reps.  bench_prof (default 1)
# runs the propagation cycle under the function profiler with 0 and 1 groups,
# bench_perf (default 1; needs mkinitrd.py --perf) perf records
# bench_perfreps repeated cycles.  Records: NOTIFY (REC lines of notifybench
# with k= mode= groups= in front), NOTIFYP for the profiled run.
FN_NOTIFY="namespace_unlock umount_tree notify_mnt_list mnt_notify fsnotify_mnt
fsnotify send_to_group fsnotify_iter_select_report_types fsnotify_iter_next
fsnotify_next_mark fanotify_handle_event fanotify_group_event_mask
fanotify_alloc_event fsnotify_insert_event fanotify_merge fanotify_should_merge
fanotify_insert_event kmem_cache_alloc_noprof __srcu_read_lock __srcu_read_unlock
__wake_up kill_fasync fanotify_read get_one_event copy_event_to_user
fsnotify_destroy_event fanotify_free_event kmem_cache_free put_pid _copy_to_user
__memcg_slab_post_alloc_hook __memcg_slab_free_hook obj_cgroup_charge
obj_cgroup_uncharge refill_obj_stock consume_obj_stock"

suite_notify() {
	n=${bench_n:-10000}
	k=${bench_propk:-14}
	# the hot path: every cpu stats its own file on one shared mount
	for t in $(list "${bench_hot:-$NCPU}"); do
		notifybench -H "$t" -S "${bench_hotsecs:-3}" | sed "s/^REC /NOTIFY k=$TAG mode=hot groups=0 /"
	done
	for g in $(list "${bench_groups:-0,1,4}"); do
		r=0; while [ $r -lt "${bench_reps:-3}" ]; do
			notifybench -n "$n" -g "$g" | sed "s/^REC /NOTIFY k=$TAG mode=flat groups=$g /"
			notifybench -p -n "$k" -g "$g" | sed "s/^REC /NOTIFY k=$TAG mode=prop groups=$g /"
			r=$((r+1))
		done
	done
	# a consumer blocked in epoll_wait() while the events are generated
	notifybench -n "$n" -g 1 -w | sed "s/^REC /NOTIFY k=$TAG mode=flat-live groups=1 /"
	notifybench -p -n "$k" -g 1 -w | sed "s/^REC /NOTIFY k=$TAG mode=prop-live groups=1 /"
	if [ "${bench_prof:-1}" = 1 ]; then
		bench_fn="${bench_fn:-$FN_NOTIFY}"
		for g in 0 1; do
			prof_on || break
			notifybench -p -n "$k" -g $g | sed "s/^REC /NOTIFYP k=$TAG mode=prop groups=$g /"
			prof_off "notify-prop-g$g"
		done
	fi
	[ "${bench_perf:-1}" = 1 ] || return 0
	command -v perf >/dev/null || { echo "no perf in the initramfs (mkinitrd.py --perf)"; return 0; }
	echo 0 > /proc/sys/kernel/kptr_restrict
	echo -1 > /proc/sys/kernel/perf_event_paranoid
	for g in 0 1; do
		echo "===== PERF k=$TAG notify prop k=$k groups=$g reps=${bench_perfreps:-50}"
		perf record -q -g -F "${bench_freq:-20000}" -o /tmp/perf.data -- notifybench -p -n "$k" -g $g -r "${bench_perfreps:-50}" > /dev/null 2>/tmp/perf.err
		grep -v '^$' /tmp/perf.err | head -3
		echo "----- notifybench, flat (no children), symbols above ${bench_pct:-0.5}%"
		perf report -i /tmp/perf.data --stdio --no-children --comms notifybench --sort sym -g none --percent-limit "${bench_pct:-0.5}" 2>/dev/null | grep -E '^\s+[0-9]' | head -80
		perf_fold /tmp/perf.data notifybench > /tmp/perf.folded
		for s in $(list "${bench_syms:-fsnotify_mnt,fanotify_merge,fsnotify_insert_event,kmem_cache_alloc_noprof,__wake_up,_raw_spin_lock}"); do
			grep -q " $s[;]*" /tmp/perf.folded || continue
			echo "----- callers of $s (folded, percent of the notifybench samples)"
			perf_callers /tmp/perf.folded "$s" "${bench_top:-12}"
		done
		rm -f /tmp/perf.data /tmp/perf.folded
	done
}

# a shell on the console (run-vm.sh -I keeps stdin attached)
suite_shell() {
	setup_trees
	echo "umount-bench shell: tdbench, scalebench, pinbench are on the PATH; 'poweroff -f' ends the VM"
	setsid sh -c 'exec sh </dev/console >/dev/console 2>&1'
}
