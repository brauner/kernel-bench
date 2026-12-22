kernel-bench
============

Benchmarks for changes to the Linux kernel. Each directory has what's
needed to run a set of measurements again and the numbers that were
sent to the mailing lists.

    dcache/   the reference count of dentries, the numbers of
              "[PATCH RFC 00/30] dcache: scale the reference count"
              (cf. [1])
    pipe/     pipes and splice(), the numbers of
              "[PATCH RFC 00/83] pipe: don't sleep with the pipe locked"
              (cf. [2])
    umount/   mount teardown: umount, lazy umount, namespace exit and
              detached trees, up to a million mounts
    tools/    scan.py, which every push to this repository has to pass,
              and export.py, which copies files from a git repository
              by an allowlist and rewrites them by a table of rules

Everything is licensed under the GPL-2.0, see LICENSE.

[1]: https://lore.kernel.org/r/20261221-work-dentry-atomic-v1-0-77c8f9faa3e1@kernel.org
[2]: https://lore.kernel.org/r/20261218-work-pipe-mutex-legible-spinlock-v1-0-363587629cf2@kernel.org
