#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# boot.sh: what a boot of the final EPYC 9754 session starts. The command line
# of every test kernel and of the probe (lib.sh test_cmdline) has
# systemd.run=/opt/dentry-bench/final/run/boot.sh with
# systemd.run_success_action=none and systemd.run_failure_action=none, from
# which systemd-run-generator makes kernel-command-line.service; it also has
# systemd.unit=UNIT (the unit Ubuntu boots into, so that the boot is the
# normal one and not the kernel-command-line.target that the generator
# makes default.target) and systemd.wants=kernel-command-line.service, from
# which systemd-debug-generator adds the service to UNIT. So it runs once in
# that boot, which is otherwise the normal one. Nothing is installed: a boot
# from the boot loader (Ubuntu's kernel and command line) has none of it
# and doesn't run this.
#
# That service is part of the boot itself: while it runs, the boot isn't
# done and systemctl is-system-running says "starting". So it only hands
# over to runner.sh in a unit of its own and returns.
exec systemd-run --unit=dentry-final-$(date +%s) --description="dentry final session: one boot" --setenv=HOME=/root --no-block /bin/bash /opt/dentry-bench/final/run/runner.sh
