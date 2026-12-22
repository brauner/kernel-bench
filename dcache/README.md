dcache
======

This has everything that's needed to run the measurements of the cover
letter of "[PATCH RFC 00/30] dcache: scale the reference count" again
(cf. [1]) and to check the numbers in its tables.

The per-boot data of the AMD EPYC 9754 is not part of this repository.
Its tables are in the cover letter. For the Intel Xeon 6975P-C and the
Graviton4 the logs of every boot are here and we can make the tables
again from them.

[1]: https://lore.kernel.org/r/20261221-work-dentry-atomic-v1-0-77c8f9faa3e1@kernel.org

The kernels
-----------

We measured three kernels:

    c12cdbbd335a  mainline, the base
    72306533a1fd  the base with the first 11 patches which remove d_time
    154b289d0083  the base with the whole series (EPYC and Xeon)
    a14e4e4a9475  the base with the whole series (Graviton4)

Note that these are an earlier version of the series than the one that
was sent. The version that was sent is based on 64d0b2eb8742 and has
three more patches which freeze the reference count in fuse, smb and
nfs. A few of the other patches changed as well and the helpers that
freeze the count were renamed. The commit for the Graviton4 has a later
version of these helpers than the one for the other two machines.

The machines
------------

    AMD EPYC 9754 with 256 CPUs
    Intel Xeon 6975P-C with 192 CPUs
    Graviton4 with 192 CPUs

machines/ says what each of them is and how we configured the kernels.
It's always the distribution's config cut down with localmodconfig and
CONFIG_PREEMPT_LAZY=y. configs/ has the config of the Xeon and of the
Graviton4. The config of the EPYC's kernels is not part of this
repository. All three machines run with AppArmor enabled.

How it was measured
-------------------

Each kernel was built in four code layouts. A pad is a function that
nothing calls and that the compiler puts in front of all other
functions of its file:

    static __used noinline __attribute__((__no_reorder__))
    void dcache_layout_pad(void)
    {
            asm volatile(".rept 1\n\tnop\n\t.endr");
    }

Layout 0 is the kernel as it is, layout 1 has a pad in fs/dcache.c
behind the comment on the lock order, layout 2 has one in fs/namei.c
behind #include "mount.h" and layout 3 has both. On x86 a pad is 32
bytes. So we have 12 images per machine. Each image was booted twice in
the order of final/gen*/queue.txt which makes 8 boots per kernel.

The kernels boot with kexec, one after the other. In every boot
final/runner.sh waits until the machine is idle and nobody is logged in
and then final/bench.sh runs the cases of steps.txt in that order. Each
case is a program of programs/ that prints the time of one operation or
of one run. cases.toml says what every case does. The log of a boot has
one CASE line per run.

This is how we compute the numbers:

- A boot's value is the mean of its runs of a case.
- An image's value is the mean of its boots.
- A kernel's value is the mean of its four images. Its standard error is
  the standard deviation of the four images divided by 2.
- A change is the difference of the two means in percent of mainline.
  Its standard error is the root of the sum of the two squared standard
  errors.
- If a kernel has boots that took more than twice the median of its
  boots we use the boots of each kernel without such boots for that row
  instead.
- A change that is smaller than two standard errors is "level". For the
  whole series a regression of less than 2.5% is "level" as well.
- How many times as fast is 100 / (100 + change).

In the column of the first 11 patches the cover letter has "level" in
every row. final/cover.py prints the change there whenever it is bigger
than two standard errors.

What's here
-----------

    cases.toml       the cases of the measurements
    programs/        the programs of the cases
    lkp-tools.sh     builds the programs of the kernel test robot
                     (stress-ng, lmbench, will-it-scale, unixbench, ...)
                     at fixed commits
    metal-build.sh   builds one image on the machine
    machines/        the three machines
    sessions/        the measurement of each machine: kernels, layouts,
                     cases, boots
    configs/         the kernel configs of the Xeon and the Graviton4
    final/           what runs on the machine (setup.sh, mkconfig.sh,
                     build.sh, start.sh, boot.sh, runner.sh, bench.sh,
                     lib.sh, status.sh, end.sh) and the programs that
                     make the tables (table.py, cover.py, compare.py)
    final/gen*/      per machine the images, their trees, the order of
                     the boots and what a boot runs (gen/ is the EPYC's)
    final/logs-*/    the logs of the boots of the Xeon and the Graviton4
    final/tables-*   what table.py prints for the Xeon and the Graviton4

The tables
----------

    cd dcache
    python3 -I final/table.py \
            sessions/2026-12-21-xeon-6975p-c-dentry-final.toml
    python3 -I final/cover.py \
            sessions/2026-12-21-xeon-6975p-c-dentry-final.toml \
            sessions/2026-12-21-graviton4-dentry-final.toml
    python3 -I final/compare.py

table.py prints final/tables-*.md byte for byte from the logs. cover.py
prints the tables of the cover letter for the same machines. compare.py
puts the machines next to each other. It leaves out the EPYC because its
logs aren't here.

Running it again
----------------

lib.sh says where everything goes on the machine (/opt/dentry-bench) and
which variables run/settings.sh has to set. setup.sh prepares the
machine once, mkconfig.sh makes the config from the running distribution
kernel, build.sh builds the 12 images with metal-build.sh and start.sh
does a trial run, a probe boot and then starts the boots. After the last
boot the machine is back in the distribution's kernel and the logs are
in /opt/dentry-bench/final/logs/.

metal-build.sh builds an image from mainline.tar.zst (git archive
--prefix=linux/ of c12cdbbd335a) and the diff of the image against it.
final/gen*/kernels.list has the tree of every image so the build can
check that it got the right one. The cases with a kernel tree and the
kernel build use linux.tar.zst which is git archive --prefix=linux/ of
55b53566aca7 compressed with zstd.
