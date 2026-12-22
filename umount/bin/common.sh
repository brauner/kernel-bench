# shellcheck shell=bash
# umount-bench: shared pieces of the host-side scripts (sourced)

BENCH_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# a kernel that complained, as seen on the console
COMPLAINTS='BUG:|WARNING:|Oops|KASAN|UBSAN|Kernel panic|hung task|soft lockup|sleeping function|circular locking|corruption|refcount_t'

die() { echo "$(basename "$0"): $*" >&2; exit 1; }

complaints() { grep -caE "$COMPLAINTS" "$1"; }

# the kernel a log came from: "===== BENCH START ... kernel=7.3.0-rc2-g1234"
log_kernel() { sed -n 's/.*===== BENCH START .*kernel=\([^ ]*\).*/\1/p' "$1" | head -1; }
