# Methodology notes

What the modes exercise in the kernel and what a comparison needs to be
worth anything.

## What the modes exercise

Teardown in `fs/namespace.c` is `umount_tree()` under `namespace_sem` and
`mount_lock`, then `namespace_unlock()`: an expedited RCU grace period, the
mountpoint dentries put, the mounts' own references dropped (each final drop
goes through `mntput_no_expire()`'s slow path: `mount_lock`, a sum of the
per-cpu counters over all possible cpus, `cleanup_mnt()` via task work).  The
throughput modes take different roads there:

| tdbench mode | path | mounts per operation |
|---|---|---|
| `nsdeath` | `unshare(CLONE_NEWNS)`: `copy_mnt_ns()` of the init namespace (59 mounts in the VM), then `put_mnt_ns()` of the previous copy | 59 copied, 59 torn down |
| `nsuserns` | the same from inside a user namespace: every copied mount is `MNT_LOCKED`, so the tree stays connected in `umount_tree()` | 59 / 59, locked |
| `dissolveflat` | `open_tree(OPEN_TREE_CLONE \| AT_RECURSIVE)` of a tmpfs with 16 children, `close()`: `dissolve_on_fput()` | 17 / 17 |
| `dissolvechain` | the same for 16 mounts nested in each other: a chain puts one mount per level | 17 / 17 |
| `dissolveone` | the same for a single mount: the fixed cost of a tree copy and its dissolve | 1 / 1 |
| `dissolveheld` | flat tree, but an `O_PATH` fd on the copy's root outlives the tree fd: the 16 children die below a root that is still held (mainline: `mnt_stuck_children`; the series: vacant mounts) | 17 / 17 |
| `dissolvechainheld` | the chain, root held: only the first level is held by the root, the rest cascades | 17 / 17 |
| `mountumount` | `mount()` of a tmpfs and `umount2(0)`: the synchronous umount path | 1 / 1 |
| `lazytree` | tmpfs with 16 children, `umount2(MNT_DETACH)` of the parent | 17 / 17 |
| `detachlocked` | a child unshares user + mount namespace, pivots into a fresh tmpfs, `umount2(MNT_DETACH)` of the old root while its own path reference still holds it: the container runtime's exit path, `MNT_LOCKED` children below a held root | 59 / 59 |

The scale modes take the same roads at N mounts (see
[records.md](records.md) for the phases): `bind`/`sbmount` a lazy umount of N
siblings (bind mounts share the superblock, `sbmount` gives every mount its
own tmpfs so `deactivate_super()` is part of it), `nsdeath` a namespace with N
mounts dying at exit, `held` the dissolve of N mounts below a held root and
the later release of that root, `detach` the container exit with N locked
children, `propns` a lazy umount propagating into M namespaces, `overlap` the
2^(I+1)+1 overlapping propagation trees of the 2016/17 umount discussion
(Andrei Vagin), all built with syscalls.

## Numbers that mean something

* The 1-worker cells measure the work of one teardown.  The 8-worker cells
  measure the interaction with `namespace_sem`: `copy_tree()` holds it while
  `clone_mnt()` takes `mount_lock` twice per copied mount, and eight workers
  saturate that section at about 50 µs per operation, a ceiling of about 19
  kops/s on the 64-vcpu VM the reference runs used.  A change that makes
  teardown faster on other cpus can lower the 8-worker number a little
  (workers return to `copy_tree()` sooner and spin), and a change that puts
  more `mount_lock` sections inside somebody's `copy_tree()` lowers it a lot.
* Alternate the kernels every round (`matrix.sh` does), take five rounds, use
  medians.  With n = 15 the spread of a cell is usually 2-4 %; a delta inside
  the baseline's spread is nothing.  The reference runs show occasional
  outliers from host activity (a stray VM, a kernel build): medians survive
  them, means do not.
* One measurement VM per cpuset, nothing else on it.  Builds on another
  socket still cost a percent or two in the 8-worker cells.
* The function profiler (`FPROF`) gives exact call counts per operation and
  a rough split of time; a profiled run is 10-50 % slower than the same
  unprofiled one, more the more hits the profiled functions get.  Profile to
  understand, time without the profiler.
* `perf record -a -g` inside the VM (the `perf` suite) shows where the
  8-worker time goes: `osq_lock`/`rwsem_spin_on_owner` are the
  `namespace_sem` spinners, `native_queued_spin_lock_slowpath` the
  `mount_lock` waiters; the folded callers tell which section is contended.

## Adding a mode or a suite

* A tdbench mode is a `struct mode` entry in `bench/tdbench.c`: a name, an
  optional per-worker `setup()`, the `op()` that does one operation and
  returns non-zero on failure, and a one-line description (`tdbench -l`
  prints it).  Directories it needs go into `setup_trees()` in `vm/lib.sh`.
* A scalebench mode is a `mode_*()` function that `REPORT()`s each phase and
  leaves the tree torn down; add it to the dispatch in `main()` and to the
  header comment.
* A suite is a `suite_*()` function in `vm/lib.sh` reading its knobs from
  `bench_*` variables, plus a line in `vm/init`'s `case`.  Print records, not
  prose; add a record kind to `bin/benchlog.py` (`REQUIRED`) and a table to
  `bin/report.py` if the existing ones do not fit.
* Keep the programs static and free of libraries beyond glibc so that the
  initramfs boots any kernel; keep the topology in syscalls.
