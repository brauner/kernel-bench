# SPDX-License-Identifier: GPL-2.0
"""capture.py SIZE COMMAND ARG...: subprocess.run(capture_output=True), how Python
programs usually get at what another program prints. COMMAND prints SIZE bytes.
Runs it once, then again and again for 2 * SECS seconds and prints the median
time of one subprocess.run() as "RESULT us_per_MiB VALUE". ONCE=1: only one run,
for slowpaths.sh."""
import os
import statistics
import subprocess
import sys
import time


def run(size, command):
    t = time.perf_counter()
    out = subprocess.run(command, capture_output=True, check=True).stdout
    t = time.perf_counter() - t
    if len(out) != size:
        sys.exit('%d bytes instead of %d' % (len(out), size))
    return t


def main():
    size, command = int(sys.argv[1]), sys.argv[2:]
    run(size, command)
    if os.environ.get('ONCE') == '1':
        return
    times, end = [], time.perf_counter() + 2 * float(os.environ.get('SECS') or 1)
    while len(times) < 3 or time.perf_counter() < end:
        times.append(run(size, command))
    print('RESULT us_per_MiB %.4f' % (statistics.median(times) * 1e6 / (size / 1048576)))


main()
