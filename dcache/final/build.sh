#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# build.sh: on EPYC 9754, as root: the images of kernels.list (next to this
# file, in /opt/dentry-bench/final/build, with patches/ and the repository's
# metal-build.sh; install.sh puts them there) into /opt/dentry-bench/kernels/
# NAME, with metal-build.sh, TOP=/opt/dentry-bench (its mainline.tar.zst and
# config.common, the config of all dentry kernels since 2026-12-18) and the
# machine's gcc. One chain per kernel (the first letters of NAME after "f":
# ml, dt, tp) at the same time, each chain one image after the other,
# unpacked and built in /tmp/dentry-final-build, the build trees removed
# after each image. metal-build.sh checks that the patched source is the tree
# of kernels.list; the tree goes to kernels/NAME/tree. An image that is
# there with the same tree is not built again; a directory of that name
# with anything else stops the build, nothing is overwritten.
# Progress: build/build.txt; per image /opt/dentry-bench/build-NAME.log,
# whose last line is "BUILT NAME".
H=/opt/dentry-bench/final/build
T=/opt/dentry-bench
W=/tmp/dentry-final-build
exec >> $H/build.txt 2>&1
echo "$(date -u +%FT%TZ) build.sh: $(gcc --version | head -n 1), config.common $(md5sum < $T/config.common | cut -c1-8), $(df -k / | awk 'NR == 2 {printf "%d GB", $4 / 1048576}') free on /"
avail=$(df -k / | awk 'NR == 2 {printf "%d", $4 / 1048576}')
[ "$avail" -ge 15 ] || { echo "only ${avail} GB free on /: not built"; echo ALLDONE; exit 1; }
while read -r name desc tree; do
	[ -n "$name" ] || continue
	d=$T/kernels/$name
	[ -e $d ] || continue
	if [ "$(cat $d/tree 2> /dev/null)" != "$tree" ] || ! grep -q "^BUILT $name$" $T/build-$name.log 2> /dev/null; then
		echo "$name: $d exists and is not this image: nothing is built"
		echo ALLDONE
		exit 1
	fi
done < $H/kernels.list
mkdir -p $W
one() {
	local name=$1 desc=$2 tree=$3 p
	if [ -s $T/kernels/$name/tree ]; then
		echo "$(date -u +%FT%TZ) $name: there already"
		return
	fi
	p=$H/patches/$name.patch
	[ -e $p ] || p=
	echo "$(date -u +%FT%TZ) $name: building $desc"
	TOP=$T WORK=$W bash $H/metal-build.sh $name $desc $tree $p
	rm -rf $W/src-$name $W/out-$name $W/out-$name.*
	if grep -q "^BUILT $name$" $T/build-$name.log; then
		echo $tree > $T/kernels/$name/tree
		echo "$(date -u +%FT%TZ) $name: $(tail -n 2 $T/build-$name.log | head -n 1)"
	else
		echo "$(date -u +%FT%TZ) $name: !! $(tail -n 1 $T/build-$name.log)"
	fi
}
for fam in ml dt tp; do
	(
		grep "^f$fam" $H/kernels.list | while read -r name desc tree; do
			one $name $desc $tree < /dev/null
		done
	) &
done
wait
rmdir $W 2> /dev/null
n=0
while read -r name desc tree; do
	[ "$(cat $T/kernels/$name/tree 2> /dev/null)" = "$tree" ] && n=$((n + 1))
done < $H/kernels.list
echo "$(date -u +%FT%TZ) $n of $(grep -c . $H/kernels.list) images are there"
echo ALLDONE
