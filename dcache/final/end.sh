#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# end.sh: what the boot after the end of a session starts, on a machine
# whose settings have END_POWEROFF_MIN (a rented one): the kexec back into
# Ubuntu's kernel then has systemd.run=.../end.sh (lib.sh back_to_ubuntu
# end), which systemd-run-generator turns into kernel-command-line.service
# as for boot.sh. It writes the boot to STATUS and leaves a timer of
# systemd behind (schedule_poweroff) that powers the machine off
# END_POWEROFF_MIN minutes later unless state/KEEP exists then, so that a
# laptop that is away doesn't cost idle hours. The logs stay on the disk.
# On a shared machine (SETUP_MODE shared) it first writes
# state/disk-after.txt: what is ours on the disk after the session, as
# setup.sh wrote disk-before.txt.
. /opt/dentry-bench/final/run/lib.sh
say "end boot: $(uname -r), boot id $(boot_id), up $(cut -d' ' -f1 /proc/uptime) s"
if [ "$SETUP_MODE" = shared ]; then
	T=/opt/dentry-bench
	{
		echo "# $(date -u +%FT%TZ) end.sh, after the session: what is ours on the disk"
		ls -la $T $T/kernels 2>&1
		du -sh $T/* 2> /dev/null
		for r in $(cat $T/kernels/*/release 2> /dev/null); do
			[ -d /lib/modules/$r ] && echo /lib/modules/$r
			[ -e /var/lib/initramfs-tools/$r ] && echo /var/lib/initramfs-tools/$r
			ls /boot/*$r* 2> /dev/null
		done
		df -h / | tail -n 1
	} > $S/disk-after.txt
	say "state/disk-after.txt: $(ls $T/kernels 2> /dev/null | wc -l) kernels in $T/kernels, $(for r in $(cat $T/kernels/*/release 2> /dev/null); do [ -d /lib/modules/$r ] && echo $r; done | wc -l) of their /lib/modules"
fi
schedule_poweroff
