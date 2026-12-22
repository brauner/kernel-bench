# SPDX-License-Identifier: GPL-2.0
"""captures.py run|asyncio N SIZE COMMAND ARG...: capture what a child prints, N
times, the two ways that Python programs do it: subprocess.run(capture_output=True),
or asyncio.create_subprocess_exec() and communicate(). COMMAND prints SIZE bytes
(0: any number). For usecase.sh, which takes the time of the whole process."""
import asyncio
import subprocess
import sys


def check(out, size):
    if size and len(out) != size:
        sys.exit('%d bytes instead of %d' % (len(out), size))


async def capture(command):
    p = await asyncio.create_subprocess_exec(*command, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    out, _ = await p.communicate()
    if p.returncode:
        sys.exit('%s: status %d' % (command[0], p.returncode))
    return out


def main():
    mode, n, size, command = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:]
    for _ in range(n):
        if mode == 'asyncio':
            check(asyncio.run(capture(command)), size)
        else:
            check(subprocess.run(command, capture_output=True, check=True).stdout, size)


main()
