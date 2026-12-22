#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# start.sh trial|check|probe|go|resume|back: on the machine, as root (sudo), once
# install.sh has put the files there. In the order of a session:
#   trial   the cases of one boot (bench.sh) once in the kernel that runs,
#           in the background, in a mount namespace of their own with a
#           tmpfs of their own on /tmp and /dev/shm, so that nothing else on
#           the machine sees their mounts: to see that every case gives a
#           value and how long a boot's cases take (go and resume set the
#           deadline from it). Its log logs/trial-RELEASE-HHMMSS.log is no
#           boot of the session. Only when nothing else runs on the machine.
#   check   checks everything the session needs and changes nothing
#   probe   from a clean boot of Ubuntu's kernel: kexec into Ubuntu's own
#           kernel and initrd with the test command line (lib.sh
#           test_cmdline). runner.sh in that boot writes to STATUS what it
#           found and state/probe-ok if all is right, and kexecs back into
#           Ubuntu with its own command line. If runner.sh doesn't start,
#           the machine is a normally booted Ubuntu all the same.
#   go      checks, then starts the session: ENABLE, the deadline, and the
#           kexec into the first kernel of the queue. From there on
#           runner.sh drives it. Only from a clean boot of Ubuntu's kernel
#           after a probe that went through (state/probe-ok, made with the
#           same command line, from another boot than this one) and with a
#           complete trial log.
#           "go fit": if the deadline would end the session too close to
#           a guard's power off (GUARD_FILE), the deadline is cut to fit
#           instead of refusing; the boots that don't fit are lost to all
#           kernels alike (they take turns in the queue)
#   resume  the same for a session that ended early: the tags in state/taken
#           are skipped (a boot lost to a panic stays in taken; to boot it
#           again, remove its line from state/taken by hand)
#   back    kexec into Ubuntu's kernel with its own command line now, from
#           any kernel; the session or probe that is on ends (not while a
#           runner is active: use STOP or HOLD for that)
# The deadline (go, resume): no boot starts later than N x B x MARGIN
# seconds from now, N the boots left in the queue, B the time of a boot:
# the cases of the newest complete trial (T1 - T0 of its log) + the probe's
# time from the kexec until the boot was done + 40 s (the 20 s wait and at
# least 10 s of settling of runner.sh, the kexec of the next kernel).
# Command lines: Ubuntu's own command line, the unit it boots into and its
# address are taken from a clean boot of Ubuntu's kernel (one without
# systemd.run=, systemd.wants=, systemd.unit= on its command line) and kept
# in state/; from any other boot the kept ones are used, never the running
# command line.
# A session that ended without its runner (a panic: the firmware boots
# Ubuntu, state/ENABLE and state/current are left) is noticed by probe, go
# and resume when they run in a clean boot of Ubuntu's kernel and no runner
# is active: they say so in STATUS, write "TAG LOST" to state/failed and
# remove ENABLE, current and running.
# Prints one line per check, "ok" or "NOT OK", and exits 1 if one is not.
. /opt/dentry-bench/final/run/lib.sh
mode=${1:-check}
[ $(id -u) = 0 ] || { echo "not root"; exit 1; }
mkdir -p $S $L
k=$(uname -r)
runner_active() { systemctl list-units --no-legend --plain --state=active,activating 'dentry-final-*' 2> /dev/null | grep -q .; }

# A kexec from this boot is on its way (this start.sh came from a broken
# ssh connection that was tried again while the machine goes down): nothing.
if [ "$(cat $S/kexec-from 2> /dev/null)" = "$(boot_id)" ] || [ "$(systemctl is-system-running 2> /dev/null)" = stopping ]; then
	echo "a kexec from this boot is on its way ($(systemctl is-system-running 2> /dev/null)): nothing done"
	exit 1
fi
case $mode in
trial)
	who=$(alone) || { echo "somebody else is here:$who; no trial"; exit 1; }
	t=trial-$k-$(date -u +%H%M%S)
	setsid nohup unshare -m --propagation private sh -c "mount -t tmpfs trial /tmp && mount -t tmpfs trial /dev/shm && QUIET=trial exec bash $R/bench.sh $t 1" > /dev/null 2>&1 < /dev/null &
	echo "trial: logs/$t.log, its last line is DONE when it is through; load now $(cut -d' ' -f1-3 /proc/loadavg)"
	exit 0 ;;
back)
	runner_active && { echo "a runner is active: make state/STOP or state/HOLD instead"; exit 1; }
	[ -e $S/ENABLE ] || [ -e $S/current ] && say "back: by hand from $k, ENABLE and current removed (current was: $(cat $S/current 2> /dev/null))"
	rm -f $S/ENABLE $S/current $S/running $S/HOLD
	back_to_ubuntu
	tail -n 1 $S/STATUS
	exit 0 ;;
check|probe|go|resume) ;;
*) echo "start.sh trial|check|probe|go|resume|back"; exit 1 ;;
esac

bad=0
ok() { echo "ok      $*"; }
no() { echo "NOT OK  $*"; bad=1; }
info() { echo "info    $*"; }
info "runs $k, the machine's clock $(date -u +%FT%TZ), boot id $(boot_id)"
info "its command line: $(cat /proc/cmdline)"
[ -n "$UBUNTU" ] || no "the release of Ubuntu's kernel is not known: a clean boot of it first (the session file says auto)"
[ -n "$UBUNTU" ] && [ -s /boot/vmlinuz-$UBUNTU ] && [ -s /boot/initrd.img-$UBUNTU ] && ok "Ubuntu's $UBUNTU in /boot" || no "no /boot/vmlinuz-$UBUNTU or initrd"
case $k in
*-pb-*) ;;
"$UBUNTU") ok "runs Ubuntu's kernel" ;;
*) no "runs $k: neither a test kernel nor Ubuntu's kernel ($UBUNTU)" ;;
esac

# Ubuntu's own command line, unit and address: from this boot if it is a
# clean one, else the kept ones.
if clean_boot; then
	UCMD=$(cat /proc/cmdline) DEFAULT_UNIT=$(systemctl get-default) ADDR=$(address)
	ok "a clean boot of Ubuntu's kernel: its command line, unit $DEFAULT_UNIT and address $ADDR are taken from it"
elif clean_cmdline $S/ubuntu-cmdline && [ -s $S/default-unit ] && [ -s $S/address ]; then
	UCMD=$(cat $S/ubuntu-cmdline) DEFAULT_UNIT=$(cat $S/default-unit) ADDR=$(cat $S/address)
	ok "not a clean boot of Ubuntu's kernel: the kept command line, unit $DEFAULT_UNIT and address $ADDR"
else
	no "not a clean boot of Ubuntu's kernel and nothing kept from one"
fi
export DEFAULT_UNIT
case $DEFAULT_UNIT in
''|kernel-command-line.target) no "the unit to boot into is '$DEFAULT_UNIT'" ;;
*) systemctl cat $DEFAULT_UNIT > /dev/null 2>&1 && ok "the unit to boot into, $DEFAULT_UNIT, exists" || no "no unit $DEFAULT_UNIT" ;;
esac
clean_cmdline $CMDLINE_FILE && ! grep -q 'crashkernel=' $CMDLINE_FILE && ok "$CMDLINE_FILE: $(cat $CMDLINE_FILE)" || no "$CMDLINE_FILE is missing, not clean or has crashkernel= (setup.sh makes it)"
for t in $KEEP_TIMERS; do
	[ "$(systemctl is-active $t)" = active ] && ok "$t is active (runner.sh keeps it)" || no "$t is not active"
done
if [ -n "$GUARD_FILE" ]; then
	if [ ! -s $GUARD_FILE ]; then
		no "no $GUARD_FILE"
	elif [ "$(cat $GUARD_FILE)" -gt $(date +%s) ] 2> /dev/null; then
		ok "the guard powers the machine off at $(cat $GUARD_FILE), $(( ($(cat $GUARD_FILE) - $(date +%s)) / 60 )) min from now ($GUARD_FILE)"
	else
		no "the guard's time $(cat $GUARD_FILE) ($GUARD_FILE) is not in the future"
	fi
fi
# The other project's files (the Graviton3): never removed, renamed or
# shadowed by us; without them a session doesn't start.
for f in $REQUIRE_FILES; do
	[ -e "$f" ] && ok "$f is there (the other project's; never touched)" || no "$f is missing: no session"
done
for t in $STOP_FIRST; do
	info "$t: $(systemctl is-active $t 2> /dev/null), $(systemctl is-enabled $t 2> /dev/null); runner.sh stops it for each test boot before anything else"
done
command -v kexec > /dev/null && ok "kexec $(kexec --version 2>&1 | head -n 1)" || no "no kexec"

# What the two generators make of the test command line, each directory
# (normal, early, late) on its own.
G=/usr/lib/systemd/system-generators
t=$(mktemp -d)
mkdir $t/normal $t/early $t/late
for g in systemd-run-generator systemd-debug-generator; do
	if [ -x $G/$g ]; then
		SYSTEMD_PROC_CMDLINE="$(test_cmdline)" $G/$g $t/normal $t/early $t/late 2> /dev/null || no "$g exits with $?"
	else
		no "no $G/$g"
	fi
done
u=$(ls $t/*/kernel-command-line.service 2> /dev/null | head -n 1)
if [ -n "$u" ] && grep -qx "ExecStart=$R/boot.sh" $u && [ -z "$(grep -E '^(Success|Failure)Action=' $u | grep -v '=none$')" ]; then
	ok "systemd-run-generator: ${u#$t/}, ExecStart=$R/boot.sh, no action after it"
else
	no "systemd-run-generator: $(cat $u 2> /dev/null | tr '\n' ' ')"
fi
w=$([ -n "$DEFAULT_UNIT" ] && ls -d $t/*/$DEFAULT_UNIT.wants/kernel-command-line.service 2> /dev/null | head -n 1)
[ -n "$w" ] && ok "systemd-debug-generator: ${w#$t/}" || no "no $DEFAULT_UNIT.wants/kernel-command-line.service: $(cd $t && find . -mindepth 2 | tr '\n' ' ')"
rm -rf $t

[ -x $R/boot.sh ] && [ -x $R/runner.sh ] && ok "run/ scripts" || no "run/boot.sh or run/runner.sh not executable"
[ -s $R/COMMIT ] && ok "from the benchmark repository at $(cat $R/COMMIT)" || no "no run/COMMIT"
if [ $mode != probe ]; then
	sums=
	for name in $(awk '{print $2}' $R/queue.txt | sort -u); do
		d=$K/$name
		want=$(awk -v n=$name '$1 == n {print $2, $3}' $R/kernels.list)
		if [ -s $d/vmlinuz ] && [ -s $d/initrd.img ] && [ -s $d/release ] && [ -s $d/System.map ] && [ -d /lib/modules/$(cat $d/release) ] \
		   && [ "$(cat $d/commit) $(cat $d/tree 2> /dev/null)" = "$want" ]; then
			sums="$sums $(grep -v '^#\|LOCALVERSION' $d/config | sha256sum | cut -c1-8)"
		else
			no "kernel $name: missing, or not built from $want"
		fi
	done
	n=$(echo $sums | tr ' ' '\n' | sort -u | grep -c .)
	c=$(grep -v '^#\|LOCALVERSION' /opt/dentry-bench/config.common | sha256sum | cut -c1-8)
	[ "$n" = 1 ] && [ "$(echo $sums | cut -d' ' -f1)" = "$c" ] && ok "$(echo $sums | wc -w) kernels, all with the config of config.common ($c)" || no "the kernels' configs: $sums (config.common $c)"
	[ -x $F/bin/dcachecase ] && [ -x $F/bin/lkp.sh ] && [ -x $F/bin/kbuildcase.sh ] && [ -x $F/bin/treecase.sh ] && ok "bin/" || no "bin/ is not complete"
	[ -s $OPT/lkp/BUILD ] && ok "$OPT/lkp" || no "no $OPT/lkp/BUILD"
	[ -r $SOURCES/linux.tar.zst ] && ok "$SOURCES/linux.tar.zst" || no "no $SOURCES/linux.tar.zst"
	p=$(ls /usr/lib/linux-tools/*/perf /usr/lib/linux-tools-*/perf 2> /dev/null | tail -n 1)
	[ -n "$p" ] || p=$(command -v perf)
	[ -n "$p" ] && ok "perf $p" || info "no perf: the perf stat runs of round $PERFSTAT_ROUND are left out"
fi
info "free: $(df -k / | awk 'NR == 2 {printf "%d GB", $4 / 1048576}') on /, $(awk '/^MemAvailable/ {printf "%d GB", $2 / 1048576}' /proc/meminfo) of memory; load $(cut -d' ' -f1-3 /proc/loadavg)"
who=$(alone) && ok "nobody else is logged in" || no "somebody else is here:$who"
runner_active && no "a runner is active"

# What a session or probe that ended without its runner left behind.
if [ -e $S/ENABLE ] || [ -e $S/current ] || [ -e $S/running ]; then
	if clean_boot && ! runner_active; then
		if [ $mode = check ]; then
			info "left over: $(cd $S && ls ENABLE current running 2> /dev/null | tr '\n' ' ')(current: $(cat $S/current 2> /dev/null)); probe, go and resume remove it"
		else
			lost=$(awk '{print $1}' $S/current 2> /dev/null)
			say "left over from a session or probe that ended without its runner: $(cd $S && ls ENABLE current running 2> /dev/null | tr '\n' ' ')${lost:+(boot $lost lost) }removed by start.sh $mode in a clean boot of Ubuntu, boot id $(boot_id)"
			[ -n "$lost" ] && [ "$lost" != probe ] && echo "$lost LOST" >> $S/failed
			rm -f $S/ENABLE $S/current $S/running
			ok "removed what an unplanned end left over (see STATUS)"
		fi
	else
		no "a session or probe is on (state/ENABLE, current or running) and this is not a clean boot of Ubuntu's kernel without a runner"
	fi
fi

# The probe, for go and resume.
if [ -s $S/probe-ok ]; then
	read -r pt pid ptook < $S/probe-ok
	if [ "$(cat $S/probe-cmdline 2> /dev/null)" = "$(test_cmdline)" ]; then
		info "probe: OK at $pt (the machine's clock, seconds), boot $pid, $ptook s from its kexec until the boot was done, with this command line"
		probed=1
	else
		info "probe: the last one was made with another command line"
	fi
else
	info "probe: none that went through"
fi

case $mode in
probe)
	clean_boot || no "a probe starts from a clean boot of Ubuntu's kernel" ;;
go|resume)
	clean_boot || no "$mode starts from a clean boot of Ubuntu's kernel ('start.sh back' gets there)"
	[ -n "$probed" ] || no "no probe that went through with this command line: start.sh probe first"
	[ -n "$probed" ] && [ "$pid" = "$(boot_id)" ] && no "this is the probe's boot: the way back has not happened"
	if [ $mode = go ]; then
		[ -s $S/taken ] && no "state/taken is not empty: resume, or clear state/"
	else
		[ -s $S/taken ] || no "nothing to resume"
	fi
	trial=
	for f in $(ls -t $L/trial-*.log 2> /dev/null); do
		[ "$(tail -n 1 $f)" = DONE ] && { trial=$f; break; }
	done
	if [ -n "$trial" ]; then
		cases=$(awk '$1 == "T0" {a = $2} $1 == "T1" {b = $2} END {if (a && b) printf "%d", b - a}' $trial)
		[ -n "$cases" ] && ok "trial $(basename $trial): the cases of a boot took $cases s" || no "$(basename $trial) has no T0/T1"
	else
		no "no complete trial log: start.sh trial first"
	fi ;;
esac
[ $bad = 0 ] || { echo "NOT STARTED"; exit 1; }
[ $mode = check ] && exit 0

if clean_boot; then
	echo "$UCMD" > $S/ubuntu-cmdline
	echo "$DEFAULT_UNIT" > $S/default-unit
	echo "$ADDR" > $S/address
	echo "$UBUNTU" > $S/ubuntu-kernel
fi
rm -f $S/STOP $S/HOLD $S/current $S/running

if [ $mode = probe ]; then
	rm -f $S/probe-ok
	test_cmdline > $S/probe-cmdline
	if kexec -u && kexec -l /boot/vmlinuz-$UBUNTU --initrd=/boot/initrd.img-$UBUNTU --command-line="$(cat $S/probe-cmdline)"; then
		echo "probe ubuntu" > $S/current
		touch $S/ENABLE
		date +%s > $S/probe-kexec
		say "probe: kexec into Ubuntu's own $UBUNTU with the test command line, from boot $(boot_id)"
		kexec_now
	else
		no "kexec -l of Ubuntu's kernel"
		exit 1
	fi
	tail -n 1 $S/STATUS
	exit 0
fi

left=0
while read -r tg n; do
	[ -n "$tg" ] || continue
	grep -qxF "$tg" $S/taken 2> /dev/null || left=$((left + 1))
done < $R/queue.txt
per=$((cases + ptook + 40))
dl=$(awk -v n=$left -v b=$per -v m=$MARGIN -v t=$(date +%s) 'BEGIN {printf "%d\n", t + n * b * m}')
# A guard that powers the machine off: the last boot may start at the
# deadline and takes a boot's time, then the logs have to be fetched.
cut=
if [ -n "$GUARD_FILE" ]; then
	g=$(cat $GUARD_FILE)
	if [ $((dl + per + FETCH_MARGIN)) -gt $g ]; then
		# "go fit" / "resume fit": the deadline as late as the guard allows;
		# no boot starts after it, and as the kernels take turns in the
		# queue, the boots that don't fit are lost to all kernels alike.
		if [ "$2" = fit ] && [ $((g - per - FETCH_MARGIN)) -gt $(date +%s) ]; then
			dl=$((g - per - FETCH_MARGIN))
			cut=" (cut to fit the guard: about $(awk -v s=$((dl - $(date +%s))) -v b=$per -v m=$MARGIN 'BEGIN {printf "%d", s / b}') boots of $left at $per s each, $(awk -v s=$((dl - $(date +%s))) -v b=$per -v m=$MARGIN 'BEGIN {printf "%d", s / (b * m)}') with the margin)"
			echo "ok      the deadline is cut to fit the guard: $dl + a boot $per s + $FETCH_MARGIN s = $g$cut"
		else
			echo "NOT OK  the session would end too late: deadline $dl + a boot $per s + $FETCH_MARGIN s to fetch = $((dl + per + FETCH_MARGIN)), after the guard's $g ($GUARD_FILE); \"$mode fit\" runs what fits"
			echo "NOT STARTED"
			exit 1
		fi
	else
		echo "ok      the session ends before the guard: $((dl + per + FETCH_MARGIN)) < $g, $(( (g - dl - per - FETCH_MARGIN) / 60 )) min to spare"
	fi
fi
echo $dl > $S/deadline
touch $S/ENABLE
say "session $SESSION, $mode from $k, benchmark repository $(cat $R/COMMIT), $left of $(grep -c . $R/queue.txt) boots left; deadline: $left boots x ($cases s of cases in the trial + $ptook s from the probe's kexec until its boot was done + 40 s) x $MARGIN = $(( $(cat $S/deadline) - $(date +%s) )) s from now, no new boot after $(cat $S/deadline)$cut"
next_boot
tail -n 2 $S/STATUS
