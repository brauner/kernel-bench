#!/bin/bash
# Boot one kernel in qemu with the bench initramfs, run one suite, keep the
# console log; print a one-line summary that matrix.sh and humans can read.
set -u
. "$(dirname "$0")/common.sh"

usage() {
	cat <<USAGE
usage: run-vm.sh -k BZIMAGE -s SUITE [-i INITRD] [-t TAG] [-l LOG] [-o key=value]...
                 [-c CPUS] [-n VCPUS] [-m MEM] [-T SECONDS] [-I] [-x]
  -k  kernel image                     -s  suite: throughput scale propns heldprof perf selftests pin notify shell
  -i  initramfs (default build/initrd.cpio)
  -t  kernel tag in the records (default: the image's parent directory name)
  -l  console log (default LOG_DIR/SUITE-TAG.log, LOG_DIR=runs)
  -o  suite knob on the kernel command line, e.g. -o modes=nsdeath,lazytree -o reps=1
      (the bench_ prefix is added; see vm/lib.sh for the knobs of every suite)
  -c  host cpus for the VM (taskset list, default: all)   -n vcpus (default 64)
  -m  memory (default 16G)             -T  timeout in seconds (default 1500)
  -a  more kernel command line, e.g. -a "slab_nomerge" (added for -s pin by itself)
  -I  interactive console (for -s shell)                 -x  print the qemu command only
USAGE
	exit "${1:-2}"
}

initrd=$BENCH_ROOT/build/initrd.cpio; kernel=; suite=; tag=; log=; cpus=; vcpus=64; mem=16G; timeout=1500; interactive=; dry=; append=; extra=
while getopts "k:s:i:t:l:o:a:c:n:m:T:Ixh" opt; do
	case $opt in
	k) kernel=$OPTARG ;;
	s) suite=$OPTARG ;;
	i) initrd=$OPTARG ;;
	t) tag=$OPTARG ;;
	l) log=$OPTARG ;;
	o) append="$append bench_${OPTARG#bench_}" ;;
	a) extra="$extra $OPTARG" ;;
	c) cpus=$OPTARG ;;
	n) vcpus=$OPTARG ;;
	m) mem=$OPTARG ;;
	T) timeout=$OPTARG ;;
	I) interactive=1 ;;
	x) dry=1 ;;
	h) usage 0 ;;
	*) usage ;;
	esac
done
[ -n "$kernel" ] && [ -n "$suite" ] || usage
[ -f "$kernel" ] || die "no kernel image $kernel"
[ -f "$initrd" ] || die "no initramfs $initrd (make initrd)"
[ -n "$tag" ] || tag=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$(realpath "$kernel")")")")")")
[ -n "$log" ] || log=${LOG_DIR:-runs}/$suite-$tag.log
mkdir -p "$(dirname "$log")" || die "cannot create $(dirname "$log")"
# the pin suite reads slab counters by cache name, which slab merging hides
[ "$suite" = pin ] && extra="$extra slab_nomerge"

# the default i440fx machine stops at 255 vcpus
machine=(); [ "$vcpus" -gt 255 ] && machine=(-machine q35)
cmd=(qemu-system-x86_64 -enable-kvm "${machine[@]}" -cpu host -nographic -no-reboot -m "$mem" -smp "$vcpus"
     -kernel "$kernel" -initrd "$initrd"
     -append "console=ttyS0 panic=1 oops=panic quiet$extra bench_suite=$suite bench_tag=$tag$append")
[ -n "$cpus" ] && cmd=(taskset -c "$cpus" "${cmd[@]}")
if [ -n "$dry" ]; then
	printf '%q ' "${cmd[@]}"; echo
	exit 0
fi

t0=$(date +%s)
if [ -n "$interactive" ]; then
	"${cmd[@]}" | tee "$log"
	rc=$?
else
	timeout "$timeout" "${cmd[@]}" < /dev/null > "$log" 2>&1
	rc=$?
fi
secs=$(( $(date +%s) - t0 ))
echo "RUN suite=$suite tag=$tag kernel=$(log_kernel "$log") rc=$rc end=$(grep -ac '^===== BENCH END' "$log") records=$(grep -acE '^(TD|TDP|SB|PIN|FPROF|MEM) ' "$log") complaints=$(complaints "$log") secs=$secs log=$log"
