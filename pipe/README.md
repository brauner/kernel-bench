pipe
====

This has what's needed to run the measurements of the cover letter of
"[PATCH RFC 00/83] pipe: don't sleep with the pipe locked" again
(cf. [1]).

The per-boot data of the two machines in the cover letter is not part
of this repository. Their tables are in the cover letter.

[1]: https://lore.kernel.org/r/20261218-work-pipe-mutex-legible-spinlock-v1-0-363587629cf2@kernel.org

The kernels
-----------

The series is based on mainline at 55b53566aca7. Apply it and git has
the tree that the sessions name:

    git checkout -b pipe 55b53566aca7ffffa2b0447ffc02e6b1dabca634
    b4 shazam 20261218-work-pipe-mutex-legible-spinlock-v1-0-363587629cf2@kernel.org
    git rev-parse HEAD^{tree}
    d2add2e3d72e8b0dff003d7cff470002d33a19c0

The commits get new ids when they are applied but the tree is the same
for everyone. So sessions/ names the series by its tree. pipe-bench
takes a tree in place of a commit.

The cover letter says for each table which version of the series it was
measured with. The first session of its first table ran the code that
was sent.

The machines
------------

    2x AMD EPYC 9965 with 768 CPUs
    2x AMD EPYC 7763 with 256 CPUs

Both are bare metal. Their kernels were built with gcc 15.2.0 and with
Ubuntu 26.04's config with all its modules and CONFIG_PREEMPT_LAZY=y.
That's configs/ubuntu-26.04-amd.config.

How it was measured
-------------------

A session is one measurement: which kernels, which cases and how many
boots. sessions/cover.toml has the cases of the first table of the
cover letter and sessions/robot.toml those of the second one. The
second table is what the kernel test robot runs for pipes and splice().

The kernels boot with kexec, one after the other. A round boots every
kernel once and the order moves on by one kernel from round to round.
The sessions of the cover letter have 5 rounds so every kernel has 5
boots.

In a boot pipe-bench waits until the machine is idle and nobody else is
logged in. Then every case of the session runs once. A case is a program
of programs/ that prints a time, per call or per MiB, or something else
that should be low. cases.toml says what every case does and
./pipe-bench cases prints it.

Mainline runs twice in every session, the second time as "mainline
again". What the two differ by is the noise of a case. In the sessions
of the cover letter the second mainline had its code moved by 32 bytes
so that the noise has what the layout of the image does. A session sets
that with

    shifted = "<the tree of mainline with its code moved>"
    shift = "<what was moved>"

Without it the second mainline is the same image booted again.

This is how we compute a row of a table:

- A kernel's value is the median of its boots. Mainline has the boots of
  both of its runs.
- The speed is median(mainline) / median(kernel) - 1. + is faster.
- The noise is the difference between the medians of the two mainlines.
- A kernel is "faster" or "SLOWER" only if the speed is beyond the noise
  and no boot of the kernel overlaps with a boot of mainline. Everything
  else is "level".
- The 95% interval behind a speed comes from drawing the boots of both
  kernels again 10000 times with replacement.
- The boots of a row can fall into two groups with a gap between them.
  The table says "2 levels" then and has the row once more with each
  level on its own. The median of such a row says more about how many
  boots were in which group than about the kernel.

The first table of the cover letter only has cases that are beyond the
noise with no boots that overlap in both of its sessions.

What's here
-----------

    pipe-bench       the command: it runs a session and makes the tables
    driver.py        the part of it that builds the kernels and boots
                     them
    cases.toml       the cases
    programs/        the programs of the cases, and the bpftrace and
                     perf scripts that count what a case does
    sessions/        the two sessions of the cover letter's tables
    examples/        a host file for a machine that is reached with ssh
                     and one for a machine that runs the kernels as KVM
                     guests
    configs/         the kernel configs
    metal-build.sh   builds one kernel on a machine
    metal-fallback.sh
                     brings a machine back to its own kernel if one of
                     ours doesn't come up
    sources.sh       makes the kernel source and history for the cases
                     with a kernel build, tar and git
    coreutils.sh     builds the cat and sort that the cases with real
                     programs run
    lkp-tools.sh     builds the programs of the kernel test robot
                     (stress-ng, hackbench, lmbench, netperf,
                     will-it-scale, unixbench) at fixed commits
    tools/           which versions of them were built and where our
                     runs differ from the robot's

Running it again
----------------

On a machine that is reached with ssh the kernels are built on the
machine, mainline first. Put mainline.tar.zst (git archive
--prefix=linux/ of 55b53566aca7), the diff of the series against it and
metal-build.sh into /opt/pipe-bench there:

    sudo ./metal-build.sh mainline \
            55b53566aca7ffffa2b0447ffc02e6b1dabca634 \
            cb6a8c2bc5dbfa168e98953b4cd38fbe22cf55db
    sudo ./metal-build.sh series \
            d2add2e3d72e8b0dff003d7cff470002d33a19c0 \
            d2add2e3d72e8b0dff003d7cff470002d33a19c0 series.patch

The first build takes the config of the running distribution kernel
without the modules that aren't loaded and every other kernel gets the
same config. MODULES=all keeps all modules. To build with the config of
the cover letter's machines copy configs/ubuntu-26.04-amd.config to
/opt/pipe-bench/config.common first. The boot loader isn't touched. The
kernels are only started with kexec.

The machine also needs kexec-tools, sudo without a password for the
user that logs in, and perf and bpftrace for the cases that count
something. sources.sh, coreutils.sh and lkp-tools.sh make what the
cases need. Their output goes to "sources" and "opt" of the host file.

    ./pipe-bench run sessions/cover.toml --host examples/machine.toml \
            --address USER@MACHINE
    ./pipe-bench table sessions/cover.toml
    ./pipe-bench columns sessions/cover.toml

The log of every boot comes back into raw/cover/ here and the tables
are computed from these logs. table has the series against mainline
with everything that's listed above and columns has one column per
kernel. ./pipe-bench -h lists the other commands.

To run the kernels as KVM guests instead see examples/guests.toml. That
needs qemu, virtme-ng and numactl on the machine, and a session that
picks one of the guests with guest = "NAME". pipe-bench then builds the
kernels itself from the repository that the host file names.
