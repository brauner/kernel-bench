#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# mkconfig.sh: config.common for a machine that has none yet (the Xeon
# 6975P-C; EPYC 9754's is from 2026-12-18), as root, before build.sh.
# It is the config of the distribution's kernel that runs
# (/boot/config-RELEASE), made the way metal-build.sh makes it for mainline:
# without debug info, module signatures and trusted keys, cut down to the
# modules that are loaded (make localmodconfig, with loop, fuse, tls and
# ext4 loaded first). Then the preemption model is CONFIG_PREEMPT_LAZY=y, as
# in every EPYC 9754 kernel, and make olddefconfig of mainline (mainline.tar.zst)
# settles the rest, so that metal-build.sh takes it as it is.
# It checks what the machine needs to boot, to be reached and to run the
# session (PREEMPT_LAZY, KEXEC for the kexec from one test kernel into the
# next, NVMe for the disk, ENA for the network, ext4, tmpfs, perf events,
# no debug info) and prints the preemption model, HZ and the command line's
# preempt= of the distribution against config.common.
# CONFIG_OPTIONS of settings.sh (the host file's config_options, NAME=y,
# NAME=n, NAME=m or NAME=VALUE each) are set after the preemption model and
# checked after olddefconfig: on the Graviton4, HZ=1000 and no
# PREEMPT_DYNAMIC, as Ubuntu's -aws config gave the Xeon.
# Writes /opt/dentry-bench/config.common, lsmod.txt and config.distribution
# (the distribution's config as it was). Log: final/build/mkconfig.txt,
# the last line DONE or FAILED ...
T=/opt/dentry-bench
W=/tmp/dentry-final-config
exec > $T/final/build/mkconfig.txt 2>&1
[ ! -e $T/final/run/settings.sh ] || . $T/final/run/settings.sh
fail() { echo "FAILED $*"; exit 1; }
echo "$(date -u +%FT%TZ) mkconfig.sh on $(uname -r)"
[ ! -e $T/config.common ] || fail "config.common is there already"
k=$(uname -r)
case $k in *-pb-*) fail "this is a test kernel, not the distribution's" ;; esac
[ -s /boot/config-$k ] || fail "no /boot/config-$k"
[ -s $T/mainline.tar.zst ] || fail "no mainline.tar.zst (seed.sh)"
rm -rf $W
mkdir -p $W/out
tar --zstd -xf $T/mainline.tar.zst -C $W || fail unpack
s=$W/linux o=$W/out
cp /boot/config-$k $T/config.distribution
cp /boot/config-$k $o/.config
(cd $s && scripts/config --file $o/.config --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS "" \
	-d DEBUG_INFO_DWARF5 -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -d DEBUG_INFO_BTF -e DEBUG_INFO_NONE \
	-d MODULE_SIG -d LOCALVERSION_AUTO)
modprobe -a loop fuse tls ext4 || fail modprobe
lsmod > $T/lsmod.txt
yes "" | make -C $s O=$o LSMOD=$T/lsmod.txt localmodconfig > $W/conf.log 2>&1 || { tail -n 20 $W/conf.log; fail localmodconfig; }
(cd $s && scripts/config --file $o/.config -d PREEMPT_NONE -d PREEMPT_VOLUNTARY -d PREEMPT -d PREEMPT_RT -e PREEMPT_LAZY)
for kv in $CONFIG_OPTIONS; do
	n=${kv%%=*} v=${kv#*=}
	case $v in
	y) a="-e $n" ;;
	n) a="-d $n" ;;
	m) a="-m $n" ;;
	*) a="--set-val $n $v" ;;
	esac
	echo "config_options: $kv"
	(cd $s && scripts/config --file $o/.config $a)
done
make -C $s O=$o olddefconfig >> $W/conf.log 2>&1 || { tail -n 20 $W/conf.log; fail olddefconfig; }
bad=
need() {	# need OPTION VALUES: CONFIG_OPTION is one of VALUES (a regex)
	local v=$(sed -n "s/^CONFIG_$1=//p" $o/.config)
	if echo "$v" | grep -qxE "$2"; then echo "ok      CONFIG_$1=$v"; else echo "NOT OK  CONFIG_$1=${v:-off}, wanted $2"; bad=1; fi
}
need PREEMPT_LAZY y
need KEXEC y
need BLK_DEV_NVME 'y|m'
need ENA_ETHERNET 'y|m'
need EXT4_FS 'y|m'
need TMPFS y
need PERF_EVENTS y
need DEBUG_INFO_NONE y
for kv in $CONFIG_OPTIONS; do
	n=${kv%%=*} v=${kv#*=}
	if [ "$v" = n ]; then
		grep -q "^CONFIG_$n=" $o/.config && { echo "NOT OK  CONFIG_$n is set, wanted off"; bad=1; } || echo "ok      CONFIG_$n off"
	else
		need $n "$v"
	fi
done
for m in nvme ena; do
	grep -q "^$m " $T/lsmod.txt && echo "ok      $m is loaded, so localmodconfig keeps it" || echo "info    $m is not a loaded module (built in, or not this machine's)"
done
for c in PREEMPT_NONE PREEMPT_VOLUNTARY PREEMPT PREEMPT_LAZY PREEMPT_DYNAMIC PREEMPT_RCU HZ NO_HZ_FULL NR_CPUS; do
	echo "info    CONFIG_$c: the distribution's $(sed -n "s/^CONFIG_$c=//p" $T/config.distribution | grep . || echo off), config.common $(sed -n "s/^CONFIG_$c=//p" $o/.config | grep . || echo off)"
done
echo "info    the command line's preempt=: $(grep -o 'preempt=[^ ]*' /proc/cmdline || echo none)"
echo "info    $(grep -c '=m$' $o/.config) modules, $(grep -c '=y$' $o/.config) options built in"
[ -z "$bad" ] || fail "config.common would lack what the machine needs"
cp $o/.config $T/config.common
rm -rf $W
echo "$(date -u +%FT%TZ) config.common $(md5sum < $T/config.common | cut -c1-8)"
echo DONE
