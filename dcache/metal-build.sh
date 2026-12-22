#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# metal-build.sh NAME COMMIT TREE [PATCH]
#
# Build one kernel on a machine that pipe-bench reaches with ssh. Run it there,
# as root. It takes /opt/pipe-bench/mainline.tar.zst (git archive of mainline
# with the prefix linux/) and puts PATCH on top of it, the diff of a series
# against mainline. It stops if the result isn't TREE, so COMMIT is what was
# built.
#
# Build mainline first. Its config is the one of the running distribution
# kernel without the modules that aren't loaded (make localmodconfig, so a build
# takes minutes) and without debug info. Every other kernel gets the same config,
# only the local version differs, for /lib/modules. With MODULES=all mainline
# keeps all modules of the distribution's config (make olddefconfig).
#
# WORK=DIR: unpack and build there, e.g. in a RAM disk, and not in
# /opt/pipe-bench.
#
# TOP=DIR: everything is in DIR and not in /opt/pipe-bench: mainline.tar.zst,
# the config, the kernels and the logs. For a second set of kernels on a
# machine, with a mainline of its own. It is "remote" in the host file then.
#
# With DEBUG=1 the kernel also gets lockdep, KASAN and fault injection. That one
# is for the selftests, not for numbers. OPTIONS="-e PREEMPT" changes the config
# with scripts/config. Build all kernels of a session with the same OPTIONS, run
# refuses kernels with different configs.
#
# The kernel goes to /opt/pipe-bench/kernels/NAME: vmlinuz, initrd.img,
# System.map, config, release, commit. The boot loader isn't touched, the kernels
# are only started with kexec.
# Progress: /opt/pipe-bench/build-NAME.log, the last line is "BUILT NAME" or
# "FAILED ...".
[ $# -ge 3 ] || { echo "usage: metal-build.sh NAME COMMIT TREE [PATCH]" >&2; exit 1; }
NAME=$1 COMMIT=$2 TREE=$3 PATCH=$4
TOP=${TOP:-/opt/pipe-bench}
cd $TOP || exit 1
exec > build-$NAME.log 2>&1
fail() { echo "FAILED $*"; exit 1; }
N=$(nproc)
T0=$(date +%s)
w=${WORK:-$TOP}
s=$w/src-$NAME/linux
o=$w/out-$NAME
d=kernels/$NAME
rm -rf $w/src-$NAME $o
mkdir -p $w/src-$NAME $o $d
tar --zstd -xf mainline.tar.zst -C $w/src-$NAME || fail unpack
[ -z "$PATCH" ] || patch -s -p1 -d $s < $PATCH || fail patch
got=$(cd $s && git init -q . && git add -A -f . && git write-tree; rm -rf .git)
[ "$got" = "$TREE" ] || fail "the tree is $got, not $TREE"
if [ ! -e config.common ]; then
	[ -z "$PATCH" ] || fail "build mainline first"
	modprobe -a loop fuse tls ext4 || fail modprobe
	cp /boot/config-$(uname -r) $o/.config
	(cd $s && scripts/config --file $o/.config --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS "" \
		-d DEBUG_INFO_DWARF5 -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -d DEBUG_INFO_BTF -e DEBUG_INFO_NONE \
		-d MODULE_SIG -d LOCALVERSION_AUTO)
	lsmod > lsmod.txt
	if [ "$MODULES" = all ]; then
		make -C $s O=$o olddefconfig > $o.conf.log 2>&1 || fail olddefconfig
	else
		yes "" | make -C $s O=$o LSMOD=$TOP/lsmod.txt localmodconfig > $o.conf.log 2>&1 || fail localmodconfig
	fi
	cp $o/.config config.common
fi
cp config.common $o/.config
(cd $s && scripts/config --file $o/.config --set-str LOCALVERSION "-pb-$NAME")
debug="-e PROVE_LOCKING -e DEBUG_ATOMIC_SLEEP -e DEBUG_LIST -e KASAN -e KASAN_GENERIC -e KASAN_OUTLINE"
debug="$debug -e DEBUG_FS -e FAULT_INJECTION -e FAIL_PAGE_ALLOC -e FAULT_INJECTION_DEBUG_FS"
[ -z "$DEBUG" ] || (cd $s && scripts/config --file $o/.config $debug)
[ -z "$OPTIONS" ] || (cd $s && scripts/config --file $o/.config $OPTIONS)
make -C $s O=$o olddefconfig >> $o.conf.log 2>&1 || fail olddefconfig
[ -z "$DEBUG" ] || [ $(grep -c "^CONFIG_PROVE_LOCKING=y\|^CONFIG_KASAN_GENERIC=y\|^CONFIG_DEBUG_ATOMIC_SLEEP=y\|^CONFIG_FAIL_PAGE_ALLOC=y\|^CONFIG_FAULT_INJECTION_DEBUG_FS=y" $o/.config) = 5 ] || fail "a debug option is missing"
[ -n "$DEBUG$OPTIONS" ] || diff <(grep -v '^#\|LOCALVERSION' config.common) <(grep -v '^#\|LOCALVERSION' $o/.config) || fail "the config differs from mainline's"
# Not Image.gz: kexec -l wants it unpacked.
img=bzImage; [ $(uname -m) = aarch64 ] && img=Image
make -C $s O=$o -s -j$N $img modules > $o.build.log 2>&1 || { tail -n 20 $o.build.log; fail "$NAME does not build"; }
rel=$(make -C $s O=$o -s kernelrelease)
make -C $s O=$o -s INSTALL_MOD_STRIP=1 modules_install > $o.mod.log 2>&1 || fail modules_install
# The source is gone later, and bpftrace looks for headers behind this link.
rm -f /lib/modules/$rel/build /lib/modules/$rel/source
cp $o/arch/$(uname -m | sed 's/aarch64/arm64/; s/x86_64/x86/')/boot/$img $d/vmlinuz || fail image
cp $o/System.map $d/ && cp $o/.config $d/config && echo $rel > $d/release
if command -v dracut > /dev/null; then
	# Straight to where we want it, nothing in /boot changes.
	dracut --force --kver $rel --kernel-image $d/vmlinuz $d/initrd.img > $o.initrd.log 2>&1 || fail dracut
else
	# update-initramfs wants the config in /boot
	cp $o/.config /boot/config-$rel
	update-initramfs -c -k $rel > $o.initrd.log 2>&1 || fail initramfs
	mv /boot/initrd.img-$rel $d/initrd.img
	rm -f /boot/config-$rel
fi
echo $COMMIT > $d/commit
[ -z "$OPTIONS" ] || echo "config: $OPTIONS: $(diff <(sort config.common) <(sort $o/.config) | grep '^>' | grep -v LOCALVERSION | tr '\n' ' ' | cut -c1-600)"
echo "$NAME: $rel, $(stat -c %s $d/vmlinuz) bytes, initrd $(stat -c %s $d/initrd.img) bytes, $(($(date +%s) - T0)) s"
echo "BUILT $NAME"
