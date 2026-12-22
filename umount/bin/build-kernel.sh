#!/bin/bash
# Build a kernel for the suites: x86_64_defconfig plus a configuration
# fragment, from a git ref checked out in a worktree of its own so that the
# source tree the user works in is never touched.  Optionally builds the
# mount_cycle selftests of that tree statically for the selftests suite.
set -u
. "$(dirname "$0")/common.sh"
export LC_ALL=C	# the kernel's perl scripts warn about locales they do not need

usage() {
	cat <<USAGE
usage: build-kernel.sh -s SRC -o OUTDIR [-r REF] [-w DIR] [-c perf|debug|FILE]... [-j JOBS] [-C CPUS] [-t] [-T DIR]
  -s  kernel git tree            -r  ref to build (default: SRC as it is, no worktree)
  -o  build directory (make O=); with -r the sources are checked out in OUTDIR/src
  -w  check the ref out in DIR instead (a worktree shared by several build directories)
  -c  config fragment(s) on top of x86_64_defconfig: perf (default), debug, or a file
  -j  make jobs (default: nproc)  -C  cpus for the build (taskset list) at nice 19
  -t  also build the selftests in -T DIR (default tools/testing/selftests/filesystems/mount_cycle)
      statically into OUTDIR/selftests, for mkinitrd.py --selftests
prints: KERNEL image=... release=... selftests=...
USAGE
	exit "${1:-2}"
}

src=; ref=; out=; wt=; frags=(); jobs=$(nproc); cpus=; tests=; testdir=tools/testing/selftests/filesystems/mount_cycle
while getopts "s:r:o:w:c:j:C:tT:h" opt; do
	case $opt in
	s) src=$OPTARG ;;
	r) ref=$OPTARG ;;
	o) out=$OPTARG ;;
	w) wt=$OPTARG ;;
	c) frags+=("$OPTARG") ;;
	j) jobs=$OPTARG ;;
	C) cpus=$OPTARG ;;
	t) tests=1 ;;
	T) testdir=$OPTARG ;;
	h) usage 0 ;;
	*) usage ;;
	esac
done
[ -n "$src" ] && [ -n "$out" ] || usage
[ ${#frags[@]} -gt 0 ] || frags=(perf)
mkdir -p "$out" || die "cannot create $out"
out=$(realpath "$out")

tree=$(realpath "$src")
if [ -n "$ref" ]; then
	tree=${wt:-$out/src}
	if [ -d "$tree/.git" ] || [ -f "$tree/.git" ]; then
		git -C "$tree" checkout -q --detach "$ref" || die "checkout of $ref failed"
	else
		git -C "$src" worktree add -q --detach "$tree" "$ref" || die "worktree for $ref failed"
	fi
	tree=$(realpath "$tree")
fi
sha=$(git -C "$tree" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)

run() { if [ -n "$cpus" ]; then nice -n 19 taskset -c "$cpus" "$@"; else nice -n 19 "$@"; fi; }
mk() { run make -C "$tree" O="$out" -s "$@" < /dev/null; }

mk x86_64_defconfig || die "defconfig failed"
files=()
for f in "${frags[@]}"; do
	case $f in
	perf|debug) files+=("$BENCH_ROOT/configs/$f.fragment") ;;
	*) [ -f "$f" ] || die "no fragment $f"; files+=("$(realpath "$f")") ;;
	esac
done
KCONFIG_CONFIG="$out/.config" run "$tree/scripts/kconfig/merge_config.sh" -m -O "$out" "$out/.config" "${files[@]}" > /dev/null || die "merge_config failed"
mk olddefconfig || die "olddefconfig failed"
for f in "${files[@]}"; do
	while read -r line; do
		case $line in CONFIG_*=*) grep -qxF "$line" "$out/.config" || echo "warning: $line did not take" ;; esac
	done < "$f"
done
t0=$(date +%s)
mk -j"$jobs" bzImage || die "build failed"
release=$(mk kernelrelease)
echo "built $release ($sha) in $(( $(date +%s) - t0 ))s"

selftests=
if [ -n "$tests" ]; then
	if [ -d "$tree/$testdir" ]; then
		mk headers_install > /dev/null || die "headers_install failed"
		mkdir -p "$out/selftests"
		for c in "$tree/$testdir"/*_test.c; do
			[ -f "$c" ] || continue
			name=$(basename "$c" .c)
			gcc -static -O2 -g -Wall -isystem "$out/usr/include" -I "$tree/$testdir" -I "$tree/tools/testing/selftests" -I "$tree/tools/include" -o "$out/selftests/$name" "$c" || echo "warning: $name did not build"
		done
		selftests=$out/selftests
	else
		echo "warning: $testdir not in this tree, no selftests"
	fi
fi
echo "KERNEL image=$out/arch/x86/boot/bzImage release=$release sha=$sha selftests=${selftests:-none}"
