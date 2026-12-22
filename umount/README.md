# umount-bench

Reproducible mount-teardown benchmarks for the Linux kernel: how fast do
mounts go away (`umount2()`, lazy umount, namespace exit, dissolving detached
trees, propagated umounts), how does that scale to a million mounts, and
where does the time go.  Kernels under test boot in qemu from a small
initramfs; every suite prints its results as parseable records on the serial
console; the report tabulates several kernels side by side with medians,
spreads and deltas against a baseline.

The suite grew out of the work on the vacant-mount series for `fs/namespace.c`
in September 2026. The results of its runs are not part of this
repository.

## What it measures

| suite | program | measures |
|---|---|---|
| `throughput` | tdbench | operations per second of a teardown loop at 1 and 8 workers, per mode: namespace death (plain and inside a user namespace), dissolve of a cloned flat tree / chain / single mount, the same while the copy's root is still held, mount+umount, lazy umount of a small tree, lazy detach of a pivoted-away root with locked children; plus per-operation call counts and time from the function profiler |
| `scale` | scalebench | milliseconds per phase at 1000 to 1,000,000 mounts, single threaded: bind trees, fresh superblocks, namespace exit, held trees (dissolve / release), container-style detach of a locked root, propagation into hundreds of namespaces, overlapping propagation trees (Andrei Vagin's 2^20 case) |
| `propns` | scalebench | repeated propagated umounts for medians |
| `heldprof` | scalebench + profiler | the held tree at N with the function profiler, unprofiled reps first |
| `perf` | tdbench + perf | `perf record -a -g` around a throughput mode, flat profile and folded callers of the lock slow paths (needs `mkinitrd.py --perf`) |
| `pin` | pinbench | what a held root keeps pinned (slab objects, percpu, shmem) for tree copies and for fresh tmpfs children |
| `selftests` | the kernel's mount_cycle selftests | TAP totals on a KASAN + lockdep kernel (needs `mkinitrd.py --selftests`) |
| `shell` | | a console shell in the VM with everything set up |

Everything runs inside the VM as init: no distribution, no disk, a boot takes
a few seconds, and the kernel's own state (mounts, slabs, tracefs) is the only
thing on the machine.

## Requirements

* a host with KVM, `qemu-system-x86_64`, `taskset`, bash, python3 (3.8+)
* `gcc` able to link statically (glibc's static libraries)
* a statically linked busybox (`/bin/busybox` on Debian's `busybox-static`);
  `mkinitrd.py --busybox PATH` for another one
* a kernel tree to build from; the kernels need the options in
  `configs/perf.fragment` (tmpfs, user namespaces, the function profiler)
* for `perf`: the host's `perf` (packed with its libraries), for
  `selftests`: the statically built tests (`build-kernel.sh -t`)

## Quick start

```sh
make                                 # build/tdbench build/scalebench build/pinbench
make initrd                          # build/initrd.cpio: busybox + the programs + vm/init + vm/lib.sh

# two kernels from one tree: the baseline and the branch under test (each -r
# gets a worktree in OUTDIR/src; -w DIR shares one worktree between builds)
bin/build-kernel.sh -s /path/to/linux -r v7.3-rc2       -o /var/tmp/k/base -j 64
bin/build-kernel.sh -s /path/to/linux -r my-branch      -o /var/tmp/k/new  -j 64

# throughput, 5 rounds in alternating order, on cpus 0-63, 64 vcpus, 16G
bin/matrix.sh -d runs/tp -s throughput -r 5 -c 0-63 \
    base=/var/tmp/k/base/arch/x86/boot/bzImage new=/var/tmp/k/new/arch/x86/boot/bzImage

# scale, one round each, 96G for a million mounts
bin/matrix.sh -d runs/scale -s scale -r 1 -c 0-63 -m 96G \
    base=/var/tmp/k/base/arch/x86/boot/bzImage new=/var/tmp/k/new/arch/x86/boot/bzImage

bin/report.py runs/tp                # the tables (matrix.sh prints them at the end as well)
```

One VM, one suite, by hand:

```sh
bin/run-vm.sh -k /var/tmp/k/new/arch/x86/boot/bzImage -s throughput -t new -c 0-63 \
    -o modes=dissolvechain,dissolveheld -o workers=1,8 -o reps=3 -o secs=2
bin/run-vm.sh -k ... -s shell -I -n 8 -m 4G       # poke at it interactively
```

`-o key=value` puts `bench_key=value` on the kernel command line; the kernel
hands it to init as an environment variable and `vm/lib.sh` reads it.  Lists
are comma separated.  The knobs of every suite are documented at the top of
its function in `vm/lib.sh`.

## Reading a report

```
===== throughput: kops/s, median of n runs [min..max], delta vs base
mode                w |              base               |              new
dissolvechain       8 |    18.98 n=15 [18.6..19.4]      |    17.64 n=15 [17.4..18.0] -7.1%
```

* `kops` is thousands of completed operations per second over the measured
  window (default 2 s after a 0.3 s warm-up), `n` the number of runs behind the
  median (rounds times repetitions), `[min..max]` their spread.  With 5 rounds
  and 3 repetitions per VM, n = 15; deltas inside the spread of the baseline
  are noise.
* The per-operation profiler table follows: calls and microseconds inside
  `umount_tree()`, `namespace_unlock()`, `mntput_no_expire_slowpath()`,
  `cleanup_mnt()`, ... for one operation of one worker.  The kops in that
  table's header are taken with the profiler on and are lower.
* Scale phases are milliseconds; see [docs/records.md](docs/records.md) for
  what each phase times.  A `held` tree's `dissolve` is the teardown of
  mounts below a root that a file descriptor still holds, `release` the
  moment that holder goes; `detach` is a container's `umount2(MNT_DETACH)`
  of its old root with locked children; `propumount` a lazy umount that
  propagates into M namespaces; `overlap-umount1` the umount of 2^I
  overlapping propagation trees.

## Method

* **Alternate the kernels, repeat, take medians.**  `matrix.sh` runs round
  after round, forward then reversed, so that drift on the host (thermal,
  other load) hits every kernel alike; five rounds of three 2-second
  repetitions give 15 samples per cell.  Compare medians and look at the
  spreads before believing a delta of a few percent.
* **Pin the VM.**  `-c CPUS` restricts qemu to one cpuset (a socket, a NUMA
  node); keep other load off it and never run two measurement VMs on the same
  cpus.  Kernel builds elsewhere on the machine still move the numbers by a
  percent or two: build first, measure later.
* **`-cpu host`, one vcpu per worker.**  The 8-worker cells are bound by
  `namespace_sem` (see the methodology notes), so they measure how a change
  interacts with the lock, not raw CPU speed; the 1-worker cells measure the
  work.
* **The function profiler costs.**  A profiled run is slower (the header of
  the profiler table shows by how much); its call counts are exact, its
  microseconds indicative.  The scale suite therefore profiles nothing unless
  `-o prof=1`.
* **Syscalls only, no `/proc/self/mounts`.**  Reading `/proc/self/mounts`
  costs O(mounts x depth) (`prepend_path()`); at 2^18 overlapping mounts
  busybox `umount` spent 322 s reading it before the 3.5 s kernel umount.
  Every mode builds and tears down its topology with syscalls.
* **Memory counters need `slab_nomerge`.**  `run-vm.sh` adds it for the `pin`
  suite; without it the dentry cache is merged into a generic slab and
  invisible in `/proc/slabinfo`.
* **Millions of mounts need memory.**  A million bind mounts take about
  1.5 GB of slab and percpu memory plus the same for the tree copy of the
  held mode; use `-m 96G` for the default scale suite.

[docs/methodology.md](docs/methodology.md) has the longer notes: what the
modes exercise in the kernel, what was learned about the 8-worker ceiling,
the per-cpu counter sums and the cost of a held tree, and how to add a mode.

## Layout

```
bench/      tdbench.c scalebench.c pinbench.c common.h   static programs for the VM
vm/         init lib.sh                                  the VM init and the suites
bin/        mkinitrd.py run-vm.sh matrix.sh build-kernel.sh report.py benchlog.py common.sh
configs/    perf.fragment debug.fragment                 kernel configuration on top of x86_64_defconfig
docs/       records.md methodology.md
```

## License

GPL-2.0, see [LICENSE](../LICENSE).
