#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# metal-fallback.sh [test]
#
# For a machine that nobody can reset while a session runs. Run it there once, as
# root. It installs pipe-bench-fallback.timer: if a kernel of pipe-bench (its
# name has "-pb-") runs and nobody has stopped the timer 15 minutes after the
# boot, the machine reboots. The boot loader then starts the distribution's
# kernel. pipe-bench stops the timer, like all timers, as soon as it has reached
# the machine. So it only fires if a kernel came up without a network or if
# pipe-bench is gone.
#
# A panic or a lockup is for the kernel itself: put "panic=60 softlockup_panic=1
# nmi_watchdog=panic" into "append" of the host file. A kernel that hangs before
# any of that works needs a hardware watchdog or a hand.
#
# "test" only checks what the timer would do now and leaves the machine alone.
U=/etc/systemd/system/pipe-bench-fallback
[ $(id -u) = 0 ] || { echo "run it as root"; exit 1; }
mkdir -p /opt/pipe-bench
cat > /opt/pipe-bench/fallback.sh <<'END'
#!/bin/bash
# See metal-fallback.sh of pipe-bench.
case $(uname -r) in *-pb-*) ;; *) echo "this is the distribution's kernel"; exit 0;; esac
[ "$1" = test ] && { echo "would reboot into the distribution's kernel"; exit 0; }
# systemctl reboot would use a kernel that is loaded for kexec.
kexec -u 2> /dev/null
SYSTEMCTL_SKIP_AUTO_KEXEC=1 systemctl reboot
END
cat > $U.service <<'END'
[Unit]
Description=Back to the distribution's kernel if pipe-bench does not show up
[Service]
Type=oneshot
ExecStart=/bin/bash /opt/pipe-bench/fallback.sh
END
cat > $U.timer <<'END'
[Unit]
Description=Back to the distribution's kernel if pipe-bench does not show up
DefaultDependencies=no
Before=timers.target shutdown.target
Conflicts=shutdown.target
[Timer]
OnBootSec=15min
AccuracySec=1s
[Install]
WantedBy=sysinit.target
END
systemctl daemon-reload && systemctl enable $(basename $U).timer 2>&1 || exit 1
[ "$1" != test ] || bash /opt/pipe-bench/fallback.sh test
systemctl is-enabled $(basename $U).timer
