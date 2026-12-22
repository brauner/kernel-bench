#!/bin/bash
# Run one suite on several kernels, round after round in alternating order, so
# that every kernel sees the same host conditions; then print the report.
set -u
. "$(dirname "$0")/common.sh"

usage() {
	cat <<USAGE
usage: matrix.sh -d RUNDIR -s SUITE [-r ROUNDS] [-i INITRD] [-o key=value]... [-a CMDLINE] [-c CPUS] [-n VCPUS]
                 [-m MEM] [-T SECONDS] [-g MAXLOAD] TAG=BZIMAGE [TAG=BZIMAGE...]
  -d  directory for the logs (SUITE-TAG-rN.log) and matrix.log
  -r  rounds (default 5); odd rounds run the kernels in the given order, even rounds reversed
  -g  wait until the host's 1-minute load is below MAXLOAD before each run
  the other options go to run-vm.sh; the first kernel is the baseline of the report
USAGE
	exit "${1:-2}"
}

rundir=; suite=; rounds=5; gate=; passthru=()
while getopts "d:s:r:i:o:a:c:n:m:T:g:h" opt; do
	case $opt in
	d) rundir=$OPTARG ;;
	s) suite=$OPTARG ;;
	r) rounds=$OPTARG ;;
	g) gate=$OPTARG ;;
	i|o|a|c|n|m|T) passthru+=("-$opt" "$OPTARG") ;;
	h) usage 0 ;;
	*) usage ;;
	esac
done
shift $((OPTIND - 1))
[ -n "$rundir" ] && [ -n "$suite" ] && [ $# -ge 1 ] || usage

tags=(); declare -A image
for spec in "$@"; do
	tag=${spec%%=*}; img=${spec#*=}
	[ "$tag" != "$spec" ] && [ -f "$img" ] || die "expected TAG=BZIMAGE, got '$spec'"
	tags+=("$tag"); image[$tag]=$img
done
mkdir -p "$rundir"
{
	echo "# umount-bench matrix: suite=$suite rounds=$rounds started $(date -u +%FT%TZ) on $(hostname)"
	for tag in "${tags[@]}"; do echo "# kernel $tag $(realpath "${image[$tag]}")"; done
} | tee -a "$rundir/matrix.log"

wait_for_load() {
	[ -n "$gate" ] || return 0
	until [ "$(cut -d. -f1 /proc/loadavg)" -lt "$gate" ]; do sleep 30; done
}

for ((r = 1; r <= rounds; r++)); do
	if ((r % 2)); then order=("${tags[@]}"); else order=(); for ((i = ${#tags[@]} - 1; i >= 0; i--)); do order+=("${tags[$i]}"); done; fi
	for tag in "${order[@]}"; do
		wait_for_load
		line=$("$BENCH_ROOT/bin/run-vm.sh" -k "${image[$tag]}" -s "$suite" -t "$tag" -l "$rundir/$suite-$tag-r$r.log" "${passthru[@]}")
		echo "round $r $line" | tee -a "$rundir/matrix.log"
	done
done
echo "# finished $(date -u +%FT%TZ)" | tee -a "$rundir/matrix.log"
python3 "$BENCH_ROOT/bin/report.py" "$rundir" --kernels "$(IFS=,; echo "${tags[*]}")" | tee "$rundir/report.txt"
