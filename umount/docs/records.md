# Records

Every suite prints its results on the serial console as one record per line,
`KIND key=value ...`, with kernel messages and time stamps in between.
`bin/benchlog.py` parses them; `bin/report.py` tabulates them.  `k=` is the
kernel tag from `bench_tag=` on the kernel command line, the first column of
every table is the baseline.

| record | printed by | fields |
|---|---|---|
| `TD` | tdbench | `m` mode, `w` workers, `ops` operations in the measured window, `secs` window, `kops` thousand operations per second, `usop` worker-microseconds per operation (`w * secs / ops`), `allops` operations of the whole run including the warm-up, `errors` failed operations, `wexit` workers that did not exit cleanly |
| `TDP` | tdbench under the function profiler | the same fields; the `FPROF` lines that follow belong to it (`tag=` is the mode) |
| `SB` | scalebench | `mode`, `N`, `K`, `phase`, `ms`; a failed mode prints `SB k= mode= N= K= FAIL what: errno` instead |
| `PIN` | pinbench | `mode` clone or fresh, `N`, `phase` before/held/after with `mnt_cache` `shmem_inode` `dentry` (active slab objects), `slab_kb` `sunreclaim_kb` `percpu_kb` `memfree_kb`; `phase=hold` and `phase=release` with `usop` microseconds per tree and (hold) `errors` |
| `FPROF` | vm/lib.sh `prof_off` | `tag` the run, `fn` function, `hits` calls, `us` total microseconds inside the function, summed over all cpus |
| `MEM` | vm/lib.sh `mem` | `tag`, `memfree_kb`, `slab_kb`, `percpu_kb`, `mnt_cache` |
| `NOTIFY` | notifybench (suite notify) | `mode` flat/prop/flat-live/prop-live, `groups`, then the `phase=` record of the program: `mount` (`n` or `round`/`attached`, `us`, `per_mount_ns`), `umount` (`n`, `us`, `per_mount_ns`), `drain` (`events`, `attach`, `detach`, `move`, `overflow`, `us`, `per_event_ns`), `consumer`/`consumer_umount` (the epoll consumer: `events`, `wakeups`, `busy_us`), `hot` (`threads`, `ops`, `per_op_ns`, `mops_per_sec`: stat() of a per-thread file on one shared mount) |
| `NOTIFYP` | notifybench under the function profiler | the same; the `FPROF` lines that follow belong to it |
| `STRESS` | a stress program | `test`, `iters`, `hits` (failures), test specific fields |

Markers: `===== BENCH START suite= k= kernel= cpus=` when init is up,
`===== BENCH END suite= k=` before power-off; a log without END was cut
short (timeout, panic, oops).  `run-vm.sh` prints one `RUN ...` summary line
per VM with the record count and the number of kernel complaints
(`BUG:|WARNING:|Oops|KASAN|...`, the regex is in `bin/common.sh`).

## scalebench phases

| mode | phase | what is timed |
|---|---|---|
| bind, sbmount | `create-mkdir` | N `mkdir()` |
| | `create-mount` | N `mount()` (a bind of /src, or a fresh tmpfs) |
| | `lazyumount` | `umount2("/sb", MNT_DETACH)` of the tree, including the task work run before the syscall returns |
| nsdeath | `nsexit` | exit of the child that owns the namespace with N binds: the whole namespace dies |
| held | `treecopy` | `open_tree(OPEN_TREE_CLONE \| AT_RECURSIVE)` of the N-mount tree |
| | `dissolve` | `close()` of the tree fd while an O_PATH fd holds the copy's root: N mounts die below a root that stays |
| | `release` | `close()` of the O_PATH fd: the root goes |
| | `lazyumount` | detach of the original tree |
| detach | `nscopy` | `unshare(CLONE_NEWUSER \| CLONE_NEWNS)` of a namespace with N binds below / |
| | `detach` | `umount2("/old", MNT_DETACH)` of the pivoted-away root with N locked children, while the caller's path reference holds it |
| propns | `namespaces` | creating M mount namespaces (own user namespace each) that receive from the shared /pr |
| | `propmount` | `move_mount()` of a tree of K children onto /pr/mp: M*(K+1) propagated mounts |
| | `propumount` | `umount2("/pr/mp", MNT_DETACH)`: the tree goes from every namespace |
| | `nsrelease` | closing the M namespace fds: the namespaces die |
| overlap | `overlap-binds` | I self-binds of /mnt/1/1 on a shared /mnt/1: 2^I overlapping mounts |
| | `overlap-rbind` | `mount --rbind /mnt/1 /mnt/2`: 2^(I+1)+1 mounts in all |
| | `overlap-umount1` | `umount2("/mnt/1", MNT_DETACH)` (the propagation-heavy umount of the 2016/17 discussion) |
| | `overlap-umount2` | `umount2("/mnt/2", MNT_DETACH)` of what is left |
| time | argv[0] | wall time of the command (`rc=` its exit status) |
