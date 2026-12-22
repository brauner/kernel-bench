kernel-bench
============

Benchmarks for changes to the Linux kernel. Each directory has what's
needed to run a set of measurements again and the numbers that were
sent to the mailing lists.

    dcache/   the reference count of dentries, the numbers of
              "[PATCH RFC 00/30] dcache: scale the reference count"
              (cf. [1])
    umount/   mount teardown: umount, lazy umount, namespace exit and
              detached trees, up to a million mounts
    tools/    scan.py, which every push to this repository has to pass,
              and export.py, which copies files from a git repository
              by an allowlist and rewrites them by a table of rules

The pipe benchmarks are not part of this repository yet.

Everything is licensed under the GPL-2.0, see LICENSE.

[1]: https://lore.kernel.org/r/20261221-work-dentry-atomic-v1-0-77c8f9faa3e1@kernel.org
