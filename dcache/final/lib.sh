# SPDX-License-Identifier: GPL-2.0
# lib.sh: what runner.sh and start.sh share, sourced as root on the machine.
#
# /opt/dentry-bench/final:
#   run/     the scripts, settings.sh, queue.txt, steps.txt, perfstat.txt,
#            images.txt, kernels.list, the session file and COMMIT (the
#            commit of the benchmark repository they come from)
#   bin/     the programs (programs/ of the repository, dcachecase built here)
#   logs/    one log per boot, TAG.log, last line DONE; trial-*.log
#   state/   STATUS: what happened, one line each, the time by the machine's clock
#            ENABLE: without it a boot does nothing
#            current: the queue entry whose kernel this boot should be
#              ("probe ubuntu" for the probe boot)
#            taken, done, failed: the tags that were started, done, failed
#            deadline: no boot starts after this time (seconds since 1970,
#              the machine's clock)
#            ubuntu-cmdline, default-unit, address, ubuntu-kernel: Ubuntu's
#              own command line, the unit it boots into (systemctl
#              get-default), its interface and address and its kernel's
#              release, all from a clean boot of Ubuntu's kernel (one
#              without systemd.run= and the rest on its command line); for
#              the test command lines and the way back
#            probe-cmdline, probe-kexec: the command line and the time of
#              the kexec of the last probe; probe-ok: what the probe boot
#              found, if it found everything ("TIME BOOTID SECONDS", SECONDS
#              from its kexec until the boot was done)
#            runner-boot: the boot id in which runner.sh ran last (it runs
#              once per boot)
#            kexec-from: the boot id from which the last kexec was asked for
#            STOP (made by hand or by the watchdog): the current boot ends,
#              then the session ends in Ubuntu's kernel
#            HOLD (by hand): the same, but the machine stays in the kernel
#              it runs
#            KEEP (by hand): with END_POWEROFF_MIN set, the machine doesn't
#              power off after the end of the session
# settings.sh (prepare.py, from the session and the host file) says what
# differs between machines: USER_NAME (who we log in as), UBUNTU (the
# release of the distribution's kernel, or "auto": the one that a clean
# boot runs, kept in state/ubuntu-kernel), CMDLINE_FILE (the machine's own
# command line without crashkernel=, the base of the test command lines),
# KEEP_TIMERS (timers that must stay active in every boot: a guard),
# STOP_UNITS (services stopped before the cases), GUARD_FILE (the time at
# which a guard powers the machine off; go refuses a session that would
# end too close to it), FETCH_MARGIN (seconds to keep free for the fetch
# before that) and END_POWEROFF_MIN (minutes after the end of a session
# after which the machine powers itself off, 0: never). Only where a host
# file sets them (the Graviton3, a machine that another project shares):
# STOP_FIRST (timers that runner.sh stops for the boot before anything else
# in a test boot, and checks: a timer that reboots a "-pb-" kernel after 15
# minutes), REQUIRE_FILES (files of the other project that must be there,
# else no session starts and a test boot ends the session) and SETUP_MODE
# ("shared": setup.sh installs and disables nothing; "own", the default: a
# machine of ours that starts empty). Only where a session file sets it:
# LSM_ABSENT (LSMs that must not be on in a test boot: the session with
# apparmor=0 on the command line; runner.sh writes the LSMs of each test
# boot to STATUS and ends the session if one of these is on).
F=/opt/dentry-bench/final
K=/opt/dentry-bench/kernels
R=$F/run
S=$F/state
L=$F/logs
. $R/settings.sh
USER_NAME=${USER_NAME:-bench}
CMDLINE_FILE=${CMDLINE_FILE:-/opt/dentry-bench/cmdline}
STOP_FIRST=${STOP_FIRST:-}
REQUIRE_FILES=${REQUIRE_FILES:-}
SETUP_MODE=${SETUP_MODE:-own}
LSM_ABSENT=${LSM_ABSENT:-}

say() { echo "$(date -u +%FT%TZ) $*" >> $S/STATUS; }

# clean_cmdline FILE: FILE has nothing of what a test command line adds.
clean_cmdline() { [ -s "$1" ] && ! grep -qE '(^| )systemd\.(run|wants|unit|run_success_action|run_failure_action)=' "$1"; }
# UBUNTU=auto: the kernel of a clean boot that isn't one of ours (no -pb-
# in its release), else the one that start.sh kept from such a boot.
if [ "$UBUNTU" = auto ]; then
	case $(uname -r) in
	*-pb-*) UBUNTU=$(cat $S/ubuntu-kernel 2> /dev/null) ;;
	*) clean_cmdline /proc/cmdline && UBUNTU=$(uname -r) || UBUNTU=$(cat $S/ubuntu-kernel 2> /dev/null) ;;
	esac
fi
# clean_boot: this is Ubuntu's kernel, booted with a clean command line.
clean_boot() { [ -n "$UBUNTU" ] && [ "$(uname -r)" = "$UBUNTU" ] && clean_cmdline /proc/cmdline; }
address() { ip -4 -o route get 192.0.2.1 2> /dev/null | sed -n 's/.* dev \([^ ]*\) .*src \([^ ]*\) .*/\1 \2/p'; }
boot_id() { cat /proc/sys/kernel/random/boot_id; }
# kexec_now: into the kernel that kexec -l loaded. state/kexec-from says
# from which boot, so that nothing started again in this boot while it goes
# down (ssh tries a broken connection again) takes it for anything else.
kexec_now() {
	boot_id > $S/kexec-from
	sync
	systemctl --no-block kexec
}

# The command line of a test kernel (and of the probe): the machine's own
# (as Metal.kexec() saved it on 2026-12-18, without crashkernel=), the host
# file's append, and runner.sh for this boot only. The boot stays the
# normal one: systemd.unit= starts the unit that Ubuntu boots into (PID 1
# ignores the default.target that systemd-run-generator redirects to
# kernel-command-line.target), and systemd.wants= makes
# systemd-debug-generator add kernel-command-line.service to it, which runs
# boot.sh once and nothing after it. DEFAULT_UNIT: the unit, else
# state/default-unit.
test_cmdline() {
	echo "$(cat $CMDLINE_FILE) $APPEND $(unit_args boot.sh)"
}
# unit_args SCRIPT: what makes a boot run run/SCRIPT once and stay the
# normal boot otherwise (see test_cmdline).
unit_args() {
	echo "systemd.unit=${DEFAULT_UNIT:-$(cat $S/default-unit)} systemd.wants=kernel-command-line.service systemd.run=$R/$1 systemd.run_success_action=none systemd.run_failure_action=none"
}
# schedule_poweroff: with END_POWEROFF_MIN, power off that many minutes
# from now in this boot, unless state/KEEP exists then.
schedule_poweroff() {
	[ "${END_POWEROFF_MIN:-0}" -gt 0 ] || return 0
	systemd-run --on-active=${END_POWEROFF_MIN}min --unit=dentry-final-end-$(date +%s) --description="dentry final session: power off after the end" \
		/bin/sh -c "[ -e $S/KEEP ] && { echo \"\$(date -u +%FT%TZ) state/KEEP: no power off\" >> $S/STATUS; exit 0; }; echo \"\$(date -u +%FT%TZ) power off, $END_POWEROFF_MIN minutes after the end\" >> $S/STATUS; sync; systemctl poweroff" > /dev/null 2>&1 \
		&& say "powers off at about $(( $(date +%s) + END_POWEROFF_MIN * 60 )) (in $END_POWEROFF_MIN minutes) unless state/KEEP exists then" \
		|| say "!! could not schedule the power off"
}

# stop_first TAG: stop the timers of STOP_FIRST for this boot only (never
# disable, mask or remove them), say so, and fail if one of them is still
# active.
stop_first() {
	local t st bad=0
	for t in $STOP_FIRST; do
		systemctl stop $t 2> /dev/null
		st=$(systemctl is-active $t 2> /dev/null)
		if [ "$st" = active ]; then
			say "$1: !! $t is still active after systemctl stop"
			bad=1
		else
			say "$1: stopped $t for this boot ($st; it stays $(systemctl is-enabled $t 2> /dev/null)), $(cut -d' ' -f1 /proc/uptime) s after the boot"
		fi
	done
	return $bad
}
# missing_files: the files of REQUIRE_FILES that aren't there.
missing_files() {
	local f
	for f in $REQUIRE_FILES; do
		[ -e "$f" ] || echo "$f"
	done
}

# alone: nobody but USER_NAME is logged in, and nobody works on a console.
# Prints who else is there.
alone() {
	local s bad= Name Class RemoteHost TTY IdleHint
	for s in $(loginctl list-sessions --no-legend 2> /dev/null | awk '{print $1}'); do
		Name= Class= RemoteHost= TTY= IdleHint=
		eval "$(loginctl show-session $s -p Name -p Class -p RemoteHost -p TTY -p IdleHint 2> /dev/null | sed 's/^\([A-Za-z]*\)=\(.*\)$/\1="\2"/')"
		[ "$Class" = user ] || continue
		[ -n "$Name" ] && [ "$Name" != "$USER_NAME" ] && bad="$bad session $s of $Name${RemoteHost:+ from $RemoteHost};"
		[ -z "$RemoteHost" ] && [ "$IdleHint" != yes ] && bad="$bad session $s of $Name on ${TTY:-?} active;"
	done
	[ -z "$bad" ] && return 0
	echo "$bad"
	return 1
}

# back_to_ubuntu [end]: kexec into Ubuntu's kernel with its own saved
# command line, unless this is a clean boot of it already. Also from a boot
# of Ubuntu's kernel with a test command line (the probe). "end": the end
# of a session; with END_POWEROFF_MIN that boot runs end.sh once, which
# powers it off later (schedule_poweroff).
back_to_ubuntu() {
	local c note
	if clean_boot; then
		say "runs Ubuntu's kernel with its own command line already"
		[ "$1" = end ] && schedule_poweroff
		return 0
	fi
	if ! clean_cmdline $S/ubuntu-cmdline || [ -z "$UBUNTU" ]; then
		say "!! state/ubuntu-cmdline or the release of Ubuntu's kernel is missing, or the command line is not clean: stays in $(uname -r)"
		[ "$1" = end ] && schedule_poweroff
		return 1
	fi
	c=$(cat $S/ubuntu-cmdline) note=
	if [ "$1" = end ] && [ "${END_POWEROFF_MIN:-0}" -gt 0 ]; then
		c="$c $(unit_args end.sh)"
		note=", and end.sh: power off $END_POWEROFF_MIN minutes after the boot unless state/KEEP"
	fi
	if kexec -u && kexec -l /boot/vmlinuz-$UBUNTU --initrd=/boot/initrd.img-$UBUNTU --command-line="$c"; then
		say "kexec into Ubuntu's $UBUNTU with its own command line$note"
		kexec_now
	else
		say "!! cannot load Ubuntu's $UBUNTU with kexec: stays in $(uname -r)"
		[ "$1" = end ] && schedule_poweroff
		return 1
	fi
}

# end_session REASON: no further test kernel. With HOLD the machine stays in
# the kernel it runs, else it goes back to Ubuntu's kernel.
end_session() {
	say "END: $1"
	rm -f $S/ENABLE $S/current
	if [ -e $S/HOLD ]; then
		say "HOLD: stays in $(uname -r)"
		schedule_poweroff
		return 0
	fi
	back_to_ubuntu end
}

# next_boot: the next entry of the queue, its kernel loaded and kexec'd into;
# or the end of the session.
next_boot() {
	local t n next tag name d fails=0
	while :; do
		[ -e $S/STOP ] && { end_session "STOP file"; return; }
		[ -e $S/HOLD ] && { end_session "HOLD file"; return; }
		[ $(date +%s) -lt $(cat $S/deadline) ] || { end_session "past the deadline ($(cat $S/deadline))"; return; }
		next=
		while read -r t n; do
			case $t in ''|\#*) continue ;; esac
			grep -qxF "$t" $S/taken 2> /dev/null && continue
			next="$t $n"
			break
		done < $R/queue.txt
		[ -n "$next" ] || { end_session "the queue is done"; return; }
		read -r tag name <<< "$next"
		echo "$tag" >> $S/taken
		d=$K/$name
		if [ -s $d/release ] && kexec -u && kexec -l $d/vmlinuz --initrd=$d/initrd.img --command-line="$(test_cmdline)"; then
			echo "$next" > $S/current
			say "$tag: kexec into $(cat $d/release)"
			kexec_now
			return
		fi
		say "$tag: cannot load $name with kexec, skipped"
		echo "$tag KEXECFAIL" >> $S/failed
		fails=$((fails + 1))
		[ $fails -lt 3 ] || { end_session "three kernels in a row could not be loaded"; return; }
	done
}
