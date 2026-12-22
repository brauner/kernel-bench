#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# runner.sh: one boot of a final session, as root, started by
# boot.sh in a unit of its own (systemd-run). The boot is the machine's
# normal one (lib.sh test_cmdline); this is the only thing added to it. The
# session drives itself from the first boot to the last: nothing here waits
# for the laptop. lib.sh says what is where.
#
# The kernel that runs has to be the one state/current names (by its
# release; Ubuntu's for the probe), else the kexec went wrong and the
# session ends. In a test boot (not the probe) the timers of STOP_FIRST are
# stopped for the boot right away (else the session ends), and the files of
# REQUIRE_FILES must be there (else the session ends). Then: wait until
# systemd says the boot is done (running or
# degraded, 3 minutes at most, else STATUS says which jobs it still waits
# for and it goes on), and check the address against the one Ubuntu had
# (STATUS says if it differs; it goes on).
# The probe ("probe ubuntu", start.sh probe): STATUS gets what the boot
# looks like (the unit it booted into, kernel-command-line.service, ssh),
# state/probe-ok if all of it is right, and the machine goes back to
# Ubuntu's kernel with its own command line.
# A boot of the session: 20 s more, then stop every timer but those of
# KEEP_TIMERS (which must be active, else the session ends) and apt's
# services and those of STOP_UNITS (as the harness does), wait until the machine is below 5 per mille busy
# over 10 s (30 tries; if it never is the boot runs anyway and its log says
# NOTQUIET), wait until nobody else is logged in (60 minutes at most, else
# HOLD: the session ends and the machine stays as it is), then bench.sh TAG
# ROUND. A watchdog ends the session if the cases aren't done after
# BOOT_LIMIT seconds: it asks the kernel for the blocked tasks (sysrq w),
# keeps the kernel log, makes STOP and goes back to Ubuntu's kernel. A log
# without DONE also ends the session. Then the next entry of the queue
# (lib.sh next_boot), or the end of the session in Ubuntu's kernel.
# After an unplanned reboot through the firmware (a panic) the machine comes
# up in Ubuntu's kernel from the boot loader, whose command line has none of
# systemd.run=, systemd.wants=, systemd.unit=: nothing of this runs again by
# itself.
. /opt/dentry-bench/final/run/lib.sh
k=$(uname -r)
# Once per boot: kernel-command-line.service is a oneshot that would run
# again if something started it again (default.target of a test boot is
# the generator's kernel-command-line.target, which requires it).
if [ "$(cat $S/runner-boot 2> /dev/null)" = "$(boot_id)" ]; then
	say "runner.sh started a second time in boot $(boot_id): nothing done"
	exit 0
fi
boot_id > $S/runner-boot
say "boot: $k, boot id $(boot_id), up $(cut -d' ' -f1 /proc/uptime) s"
[ -e $S/ENABLE ] || { say "no ENABLE: nothing to do, stays in $k"; exit 0; }
[ -s $S/current ] || { end_session "a boot without a current entry"; exit 0; }
read -r tag name < $S/current
if [ "$tag" = probe ]; then
	rel=$UBUNTU
else
	rel=$(cat $K/$name/release 2> /dev/null)
fi
if [ "$k" != "$rel" ]; then
	say "$tag: !! FAILED BOOT: runs $k, not ${rel:-?} ($name)"
	echo "$tag FAILEDBOOT $k" >> $S/failed
	end_session "the kexec into $name did not give $name"
	exit 0
fi
# Before anything that waits: the timers of STOP_FIRST (on the Graviton3 one
# that reboots a "-pb-" kernel 15 minutes after its boot), and the files of
# the other project that must be there.
if [ "$tag" != probe ]; then
	if ! stop_first $tag; then
		echo "$tag NOSTOP" >> $S/failed
		touch $S/STOP
		end_session "a timer of STOP_FIRST could not be stopped"
		exit 0
	fi
	m=$(missing_files)
	if [ -n "$m" ]; then
		# HOLD: no boot into the distribution's kernel, whose boot would run
		# what these files keep from running.
		say "$tag: !! missing: $(echo $m): the session ends, the machine stays in $k"
		echo "$tag MISSING" >> $S/failed
		touch $S/HOLD
		end_session "files of REQUIRE_FILES are missing"
		exit 0
	fi
	if [ -n "$LSM_ABSENT" ]; then
		l=$(cat /sys/kernel/security/lsm 2> /dev/null)
		say "$tag: LSMs $l; apparmor enabled: $(cat /sys/module/apparmor/parameters/enabled 2> /dev/null || echo -)"
		for x in $LSM_ABSENT; do
			case ",$l," in
			*",$x,"*)
				say "$tag: !! $x is on: the session ends"
				echo "$tag LSMON" >> $S/failed
				touch $S/STOP
				end_session "$x is on, LSM_ABSENT says it must not be"
				exit 0 ;;
			esac
		done
	fi
fi
for i in $(seq 36); do
	st=$(systemctl is-system-running 2> /dev/null)
	case $st in running|degraded) break ;; esac
	sleep 5
done
done_at=$(date +%s)
case $st in
running|degraded) say "$tag: the boot is $st after $(cut -d' ' -f1 /proc/uptime) s" ;;
*) say "$tag: the boot is still $st after $(cut -d' ' -f1 /proc/uptime) s, goes on; jobs: $(systemctl list-jobs --no-legend 2> /dev/null | awk '{print $2}' | head -n 6 | tr '\n' ' ')" ;;
esac
addr=$(address)
if [ "$addr" = "$(cat $S/address 2> /dev/null)" ]; then
	say "$tag: address $addr, as before"
else
	say "$tag: !! address ${addr:-none}, not $(cat $S/address 2> /dev/null) as Ubuntu had it; goes on"
fi

if [ "$tag" = probe ]; then
	norm() { tr -s ' \n' '  ' | sed 's/^ //; s/ $//'; }
	u=$(cat $S/default-unit)
	ip=${addr##* }
	banner=$(timeout 5 bash -c "exec 3<> /dev/tcp/$ip/22 && head -c 40 <&3" 2> /dev/null | head -n 1 | tr -d '\r')
	took=$(( done_at - $(cat $S/probe-kexec) ))
	say "probe: $k with $(cat /proc/cmdline)"
	say "probe: the boot is $st, $u is $(systemctl is-active $u), kernel-command-line.service ended with $(systemctl show -p Result --value kernel-command-line.service) (it started this), default.target of this boot $(systemctl get-default), ssh.socket $(systemctl is-active ssh.socket) ssh.service $(systemctl is-active ssh.service), on $ip:22 ${banner:-no banner}; $took s from the kexec until the boot was done"
	if { [ "$st" = running ] || [ "$st" = degraded ]; } && [ "$(systemctl is-active $u)" = active ] && [ "$addr" = "$(cat $S/address)" ] \
	   && [ "${banner#SSH-}" != "$banner" ] && [ "$(norm < /proc/cmdline)" = "$(norm < $S/probe-cmdline)" ]; then
		echo "$(date +%s) $(boot_id) $took" > $S/probe-ok
		say "probe: OK, back to Ubuntu's own command line"
	else
		say "probe: !! NOT OK (see the line above), back to Ubuntu's own command line"
	fi
	# Not end_session: the session comes after the probe, so no power off
	# after this way back.
	say "END: the probe is done"
	rm -f $S/ENABLE $S/current
	back_to_ubuntu
	exit 0
fi

round=${tag#r}; round=${round%%-*}
sleep 20
systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service $STOP_UNITS 2> /dev/null
# Every timer but those of KEEP_TIMERS (a guard that ends a rented machine).
printf '%s\n' $KEEP_TIMERS > $S/.keep-timers
systemctl list-units --type=timer --all --no-legend --plain | awk '{print $1}' | grep -vxF -f $S/.keep-timers | xargs -r systemctl stop
for t in $KEEP_TIMERS; do
	[ "$(systemctl is-active $t)" = active ] && continue
	say "$tag: !! $t is not active: the session ends"
	echo "$tag NOGUARD" >> $S/failed
	touch $S/STOP
	end_session "$t is not active"
	exit 0
done
p() { awk '$1 == "cpu" {print $2 + $3 + $4 + $7 + $8 + $9, $5 + $6}' /proc/stat; }
busy=x
for try in $(seq 30); do
	a=$(p); sleep 10; b=$(p)
	busy=$(echo $a $b | awk '{printf "%.1f", 1000 * ($3 - $1) / ($3 - $1 + $4 - $2)}')
	awk -v b=$busy 'BEGIN {exit !(b < 5)}' && break
done
quiet="$busy per mille busy after $try tries of 10 s"
awk -v b=$busy 'BEGIN {exit !(b < 5)}' || quiet="NOTQUIET $quiet"
say "$tag: $quiet"
for i in $(seq 60); do
	who=$(alone) && break
	[ $i = 1 ] && say "$tag: somebody else is here, waiting:$who"
	sleep 60
done
if [ -n "$who" ]; then
	say "$tag: !! NOTALONE after 60 minutes:$who"
	echo "$tag NOTALONE" >> $S/failed
	touch $S/HOLD
	end_session "somebody else is logged in"
	exit 0
fi
touch $S/running
(
	sleep $BOOT_LIMIT
	[ -e $S/running ] || exit 0
	say "$tag: !! HUNG: the cases are not done after $BOOT_LIMIT s; blocked tasks into logs/$tag.hung.txt"
	echo w > /proc/sysrq-trigger
	sleep 5
	dmesg > $L/$tag.hung.txt 2>&1
	ps -eo pid,stat,wchan:32,etime,cmd >> $L/$tag.hung.txt 2>&1
	echo "$tag HUNG" >> $S/failed
	rm -f $S/running
	touch $S/STOP
	end_session "a boot hung"
) &
wd=$!
say "$tag: cases start"
QUIET="$quiet" bash $R/bench.sh $tag $round
rm -f $S/running
kill $wd 2> /dev/null
if [ "$(tail -n 1 $L/$tag.log 2> /dev/null)" = DONE ]; then
	echo "$tag" >> $S/done
	say "$tag: done, $(grep -c '^CASE ' $L/$tag.log) values, $(grep -c '^CASEFAIL ' $L/$tag.log) runs without one, $(grep -c '^DMESG ' $L/$tag.log) kernel messages"
	[ "$(grep -c '^DMESG ' $L/$tag.log)" = 0 ] || say "$tag: !! the kernel said something, see DMESG in logs/$tag.log"
	rm -f $S/current
	next_boot
else
	say "$tag: !! the log has no DONE"
	echo "$tag NODONE" >> $S/failed
	end_session "a boot did not get to its end"
fi
