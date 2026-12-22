#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# setup.sh: on the machine, as root, once, in a clean boot of the
# distribution's kernel: after seed.sh has put mainline.tar.zst,
# sources/linux.tar.zst, lkp-tar/ and inputs.sha256 into /opt/dentry-bench
# and install.sh the session's files into /opt/dentry-bench/final.
# SETUP_MODE (settings.sh) says what kind of machine it is:
#   own     ours, it starts empty (the Xeon 6975P-C): all of 1 to 6
#   shared  another project's, which we use for a while (the Graviton3): it
#           installs, disables and holds nothing (1 only checks that the
#           programs are there, 2 is left out: runner.sh stops apt in every
#           test boot), keeps the robot's programs and config.common that
#           are there (4, 6), and writes state/disk-before.txt: what is ours
#           on the disk before the session (end.sh writes disk-after.txt)
# In this order:
#   1. packages: what metal-build.sh, kbuildcase.sh, treecase.sh and the
#      session need (gcc make flex bison bc libelf-dev libssl-dev patch zstd
#      git kexec-tools linux-perf), kexec-tools without its hook into
#      reboots (debconf kexec-tools/load_kexec false: a reboot stays a
#      reboot); final/build/packages-before.txt, packages-after.txt and
#      packages-added.txt say what changed
#   2. no upgrade while the session runs: apt's timers and
#      unattended-upgrades stopped and disabled (a new kernel would be what
#      the boot loader starts after a panic), refreshes of snaps held for
#      two days
#   3. /opt/dentry-bench/cmdline: this boot's command line without
#      crashkernel=, the base of the test command lines (as Metal.kexec()
#      made it on the other machines); a command line with preempt= stops
#      here, because it would override the preemption model of the kernels
#   4. the inputs: their checksums against inputs.sha256 (the files and the
#      tars inside them); the robot's programs built into
#      /opt/dentry-bench/opt with lkp-tools.sh build, as on EPYC 9754 and the
#      Graviton3 (it downloads four packages of the distribution and only
#      unpacks them), and the ones of the session checked
#   5. bin/dcachecase, if install.sh couldn't build it (no gcc then)
#   6. mkconfig.sh: config.common, lsmod.txt, config.distribution
# Log: final/build/setup.txt, the last line ALLDONE or FAILED ...
T=/opt/dentry-bench
B=$T/final/build
exec > $B/setup.txt 2>&1
. $T/final/run/settings.sh
SETUP_MODE=${SETUP_MODE:-own}
fail() { echo "FAILED $*"; exit 1; }
say() { echo "$(date -u +%FT%TZ) $*"; }
say "setup.sh on $(uname -r), boot $(cat /proc/sys/kernel/random/boot_id)"
[ $(id -u) = 0 ] || fail "not root"
case $(uname -r) in *-pb-*) fail "this is a test kernel" ;; esac
grep -qE '(^| )systemd\.(run|wants|unit)=' /proc/cmdline && fail "not a clean boot: $(cat /proc/cmdline)"

say "SETUP_MODE $SETUP_MODE"
if [ "$SETUP_MODE" = shared ]; then
	mkdir -p $T/final/state
	{
		echo "# $(date -u +%FT%TZ) setup.sh, before the session: what is ours on the disk"
		ls -la $T $T/kernels 2>&1
		du -sh $T/* 2> /dev/null
		for r in $(cat $T/kernels/*/release 2> /dev/null); do
			[ -d /lib/modules/$r ] && echo /lib/modules/$r
			[ -e /var/lib/initramfs-tools/$r ] && echo /var/lib/initramfs-tools/$r
			ls /boot/*$r* 2> /dev/null
		done
		df -h / | tail -n 1
	} > $T/final/state/disk-before.txt
	say "state/disk-before.txt: $(ls $T/kernels 2> /dev/null | wc -l) kernels in $T/kernels, $(for r in $(cat $T/kernels/*/release 2> /dev/null); do [ -d /lib/modules/$r ] && echo $r; done | wc -l) of their /lib/modules"
fi

# 1. packages
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
[ -e $B/packages-before.txt ] || dpkg-query -W -f '${Package}:${Architecture} ${Version}\n' | sort > $B/packages-before.txt
P="gcc make flex bison bc libelf-dev libssl-dev patch zstd git kexec-tools linux-perf"
if [ "$SETUP_MODE" = shared ]; then
	miss=
	for p in $P; do
		dpkg-query -W -f '${Status}\n' $p 2> /dev/null | grep -q 'install ok installed' || miss="$miss $p"
	done
	[ -z "$miss" ] || fail "not installed:$miss (a shared machine: nothing is installed here)"
	say "all of $P are installed"
else
	echo 'kexec-tools kexec-tools/load_kexec boolean false' | debconf-set-selections
	say "apt-get install $P"
	apt-get -q update > $B/apt.log 2>&1 || { tail -n 5 $B/apt.log; fail "apt-get update"; }
	apt-get -q install -y --no-install-recommends --no-remove $P >> $B/apt.log 2>&1 || { tail -n 5 $B/apt.log; fail "apt-get install"; }
fi
dpkg-query -W -f '${Package}:${Architecture} ${Version}\n' | sort > $B/packages-after.txt
comm -13 <(cut -d' ' -f1 $B/packages-before.txt | sort) <(cut -d' ' -f1 $B/packages-after.txt | sort) > $B/packages-added.txt
say "added $(wc -l < $B/packages-added.txt) packages; $(gcc --version | head -n 1); $(kexec --version 2>&1 | head -n 1); perf $(command -v perf)"
# Older kexec-tools load a kernel in every reboot (kexec-load.service, with
# LOAD_KEXEC=true); Ubuntu 26.04's have no such unit and no LOAD_KEXEC.
if grep -qs '^LOAD_KEXEC=false' /etc/default/kexec; then
	say "kexec-tools: LOAD_KEXEC=false"
elif ! systemctl list-unit-files kexec-load.service kexec.service 2> /dev/null | grep -q '^kexec'; then
	say "kexec-tools: no unit that loads a kernel in a reboot"
else
	say "!! kexec-tools may load a kernel in a reboot: $(grep -s LOAD_KEXEC /etc/default/kexec)"
fi

# 2. no upgrades
if [ "$SETUP_MODE" = shared ]; then
	say "apt's timers left as they are ($(systemctl is-enabled apt-daily.timer apt-daily-upgrade.timer 2>&1 | tr '\n' ' ')): runner.sh stops them in every test boot"
else
	systemctl disable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service 2>&1 | sed 's/^/systemctl: /'
	command -v snap > /dev/null && { snap refresh --hold=48h 2>&1 | sed 's/^/snap: /'; }
	say "apt's timers: $(systemctl is-enabled apt-daily.timer apt-daily-upgrade.timer 2>&1 | tr '\n' ' ')"
fi

# 3. the base of the test command lines
grep -q 'preempt=' /proc/cmdline && fail "the command line has $(grep -o 'preempt=[^ ]*' /proc/cmdline)"
tr -s ' ' < /proc/cmdline | sed 's/ crashkernel=[^ ]*//g' > $T/cmdline.new
if [ -s $T/cmdline ] && ! cmp -s $T/cmdline $T/cmdline.new; then
	mv $T/cmdline $T/cmdline.before-$(date -u +%F)
	say "the cmdline that was there is now cmdline.before-$(date -u +%F): $(cat $T/cmdline.before-$(date -u +%F))"
fi
mv $T/cmdline.new $T/cmdline
say "cmdline: $(cat $T/cmdline)"

# 4. the inputs
[ -s $T/inputs.sha256 ] || fail "no inputs.sha256 (seed.sh)"
while read -r sum what; do
	case $what in
	*'|tar') f=${what%|tar}; got=$(zstd -dc $T/$f | sha256sum | cut -d' ' -f1) ;;
	# The tar inside is what counts; seed.sh keeps an archive that was there
	# with the same tar and another compression.
	*.tar.zst) grep -qxF "${what}|tar" <(awk '{print $2}' $T/inputs.sha256) && { say "(the compressed $what: its tar is checked)"; continue; }
		f=$what; got=$(sha256sum < $T/$f | cut -d' ' -f1) ;;
	*) f=$what; got=$(sha256sum < $T/$f | cut -d' ' -f1) ;;
	esac
	[ "$got" = "$sum" ] && say "ok $what" || fail "$what: $got, not $sum"
done < $T/inputs.sha256
mkdir -p $T/opt
bash $B/lkp-tools.sh build $T/lkp-tar $T/opt > $B/lkp-tools.txt 2>&1 || { tail -n 5 $B/lkp-tools.txt; fail "lkp-tools.sh build"; }
say "the robot's programs: $(grep -c . $T/opt/lkp/BUILD) lines of BUILD, $(tail -n 1 $T/opt/lkp/BUILD)"
for b in stress-ng lat_syscall unlink1_processes open1_processes unixbench-spawn; do
	[ -x $T/opt/lkp/bin/$b ] || fail "no $b"
	LD_LIBRARY_PATH=$T/opt/lkp/lib ldd $T/opt/lkp/bin/$b | grep -q 'not found' && fail "$b misses a library"
done
cp $T/opt/lkp/BUILD $B/lkp-BUILD.txt
chown -R $(stat -c %U $T/final) $T/opt $T/sources 2> /dev/null

# 5. dcachecase
[ -x $T/final/bin/dcachecase ] || gcc -O2 -Wall -pthread -o $T/final/bin/dcachecase $T/final/bin/dcachecase.c || fail "dcachecase"

# 6. config.common: made here on a machine of our own; on a shared one the
# one that is there (the config of all dentry kernels of that machine).
if [ "$SETUP_MODE" = shared ] && [ -s $T/config.common ]; then
	say "config.common kept: $(md5sum < $T/config.common | cut -c1-8)"
else
	bash $B/mkconfig.sh
	tail -n 1 $B/mkconfig.txt | grep -qx DONE || fail "mkconfig.sh: $(tail -n 1 $B/mkconfig.txt)"
	say "config.common $(md5sum < $T/config.common | cut -c1-8), $(grep -c . $T/lsmod.txt) lines of lsmod"
fi
for c in PREEMPT_NONE PREEMPT_VOLUNTARY PREEMPT PREEMPT_LAZY PREEMPT_DYNAMIC PREEMPT_RCU HZ NO_HZ_FULL NR_CPUS KEXEC DEBUG_INFO_NONE; do
	say "config.common: CONFIG_$c $(sed -n "s/^CONFIG_$c=//p" $T/config.common | grep . || echo off)"
done
grep -q '^CONFIG_PREEMPT_LAZY=y' $T/config.common && grep -q '^CONFIG_KEXEC=y' $T/config.common || fail "config.common without PREEMPT_LAZY=y or KEXEC=y"
echo ALLDONE
