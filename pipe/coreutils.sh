#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# coreutils.sh TARBALL DIR
#
# Builds cat and sort of coreutils 9.12 into DIR/coreutils-9.12, for the cases of
# group:real. DIR is "opt" in the host file. TARBALL is
# https://ftp.gnu.org/gnu/coreutils/coreutils-9.12.tar.xz, or coreutils-9.7.tar.xz
# from there, nothing else is accepted. Of 9.7 only cat is kept, in
# DIR/coreutils-9.7: it is what Debian 13 has, the last cat that copies a file
# into its pipe with read() and write() of 256 KiB. Since 9.8 cat makes the pipe
# bigger and splices. For the text pipelines of usecase.sh.
set -e
TARBALL=$(realpath "$1") DIR=$2
[ -n "$DIR" ] || { sed -n '3,12s/^# *//p' "$0"; exit 1; }
case $(basename "$TARBALL") in
coreutils-9.12.tar.xz) V=9.12 SUM=a480198559733e9b3da999e90543ac6f888a2caa544d8d664c5a1f17e528e210 ;;
coreutils-9.7.tar.xz) V=9.7 SUM=e8bb26ad0293f9b5a1fc43fb42ba970e312c66ce92c1b0b16713d7500db251bf ;;
*) echo "not coreutils-9.12.tar.xz or coreutils-9.7.tar.xz: $TARBALL"; exit 1 ;;
esac
echo "$SUM  $TARBALL" | sha256sum -c --quiet
mkdir -p "$DIR"
DIR=$(realpath "$DIR")/coreutils-$V
[ ! -x "$DIR/bin/$([ $V = 9.12 ] && echo sort || echo cat)" ] || { echo "$DIR is there already"; exit 0; }
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
tar -xJf "$TARBALL" -C "$W"
cd "$W/coreutils-$V"
# The same on every machine, whatever libraries it has.
export FORCE_UNSAFE_CONFIGURE=1 CFLAGS=-O2
./configure -q --prefix="$DIR" --disable-nls --disable-acl --disable-xattr --disable-libcap --without-selinux --without-openssl --without-libgmp > "$W/log" 2>&1 || { tail "$W/log"; exit 1; }
# All of it: a make of only these two breaks the library that they are linked to.
make -s -j"$(nproc)" > "$W/log" 2>&1 || { tail "$W/log"; exit 1; }
mkdir -p "$DIR/bin"
cp src/cat "$DIR/bin/"
echo "built with $(gcc --version | head -n 1), $(ldd --version | head -n 1)" > "$DIR/BUILD"
[ $V != 9.12 ] || cp src/sort "$DIR/bin/"
"$DIR/bin/cat" --version | head -n 1
