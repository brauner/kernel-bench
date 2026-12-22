#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Build the umount-bench initramfs without root privileges.

The archive is a newc cpio with a static busybox, the benchmark binaries,
vm/init and vm/lib.sh, the console device node, and optionally the host's
perf binary with its shared libraries (--perf) and a directory of kernel
selftest binaries (--selftests).  Only busybox and the compiled benchmarks
are taken from the host, so the same archive boots any kernel under test.
"""
import argparse
import os
import stat
import subprocess
import sys

APPLETS = """sh mount umount mkdir rmdir echo sed cat awk head tail poweroff uname
sleep grep wc unshare tr cut ls sync dd losetup mv rm cp ln basename dirname sort
uniq printf test true false env expr seq date chmod touch readlink find xargs id
ps kill pgrep nproc setsid stat""".split()

PROGRAMS = ("tdbench", "scalebench", "pinbench", "notifybench")

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(SCRIPT_DIR)


class Cpio:
    """A newc cpio archive writer (the format the kernel unpacks)."""

    def __init__(self, out):
        self.out = out
        self.ino = 721
        self.seen = set()

    def _pad(self, n):
        if n % 4:
            self.out.write(b"\0" * (4 - n % 4))

    def _entry(self, name, mode, data=b"", size=None, rdev=(0, 0), nlink=1):
        name = name.lstrip("/") or "."
        if name in self.seen:
            return
        self.seen.add(name)
        self.ino += 1
        namebytes = name.encode() + b"\0"
        size = len(data) if size is None else size
        hdr = "070701" + "".join("%08X" % v for v in (
            self.ino, mode, 0, 0, nlink, 0, size, 3, 1, rdev[0], rdev[1], len(namebytes), 0))
        self.out.write(hdr.encode() + namebytes)
        self._pad(110 + len(namebytes))
        if data:
            self.out.write(data)
            self._pad(size)

    def dir(self, name):
        parts = name.strip("/").split("/")
        for i in range(1, len(parts) + 1):
            self._entry("/".join(parts[:i]), stat.S_IFDIR | 0o755, nlink=2)

    def file(self, name, path, mode=0o755):
        self.dir(os.path.dirname(name))
        with open(path, "rb") as f:
            data = f.read()
        self._entry(name, stat.S_IFREG | mode, data)

    def symlink(self, name, target):
        self.dir(os.path.dirname(name))
        self._entry(name, stat.S_IFLNK | 0o777, target.encode())

    def chardev(self, name, major, minor):
        self.dir(os.path.dirname(name))
        self._entry(name, stat.S_IFCHR | 0o600, rdev=(major, minor))

    def trailer(self):
        self._entry("TRAILER!!!", 0)
        # the kernel accepts an archive padded to a block boundary
        pos = self.out.tell()
        if pos % 512:
            self.out.write(b"\0" * (512 - pos % 512))


def is_static(path):
    """True when the ELF binary at path has no program interpreter."""
    try:
        out = subprocess.run(["readelf", "-l", path], capture_output=True, text=True, check=True).stdout
        return "INTERP" not in out
    except (OSError, subprocess.CalledProcessError):
        with open(path, "rb") as f:
            return b"ld-linux" not in f.read()


def shared_libs(path):
    """The shared libraries and the loader an ELF binary needs, from ldd."""
    out = subprocess.run(["ldd", path], capture_output=True, text=True, check=True).stdout
    libs = []
    for line in out.splitlines():
        parts = line.split()
        if "=>" in parts:
            target = parts[parts.index("=>") + 1]
            if target.startswith("/"):
                libs.append(target)
        elif parts and parts[0].startswith("/"):
            libs.append(parts[0])  # the loader
    return libs


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-o", "--output", required=True, help="the cpio archive to write")
    ap.add_argument("--bench-dir", default=os.path.join(REPO, "build"), help="directory with tdbench, scalebench, pinbench (default build/)")
    ap.add_argument("--busybox", default="/bin/busybox", help="a statically linked busybox (default /bin/busybox)")
    ap.add_argument("--init", default=os.path.join(REPO, "vm", "init"))
    ap.add_argument("--lib", default=os.path.join(REPO, "vm", "lib.sh"))
    ap.add_argument("--perf", nargs="?", const="perf", metavar="PATH", help="pack this perf binary (default: the one on PATH) with its libraries")
    ap.add_argument("--selftests", metavar="DIR", help="pack the executables in DIR as /t/NAME (the selftests suite runs them)")
    ap.add_argument("--add", action="append", default=[], metavar="SRC[:DEST]", help="pack another file (default DEST: /basename)")
    args = ap.parse_args()

    if not is_static(args.busybox):
        sys.exit(f"{args.busybox} is dynamically linked; pass a static one with --busybox")
    for prog in PROGRAMS:
        path = os.path.join(args.bench_dir, prog)
        if not os.path.exists(path):
            sys.exit(f"{path} missing: run make first")
        if not is_static(path):
            sys.exit(f"{path} is dynamically linked: build with LDFLAGS=-static")

    with open(args.output, "wb") as out:
        c = Cpio(out)
        for d in ("proc", "sys", "dev", "bin", "tmp", "t", "usr/bin"):
            c.dir(d)
        c.chardev("dev/console", 5, 1)
        c.file("init", args.init)
        c.file("lib.sh", args.lib, 0o644)
        c.file("bin/busybox", args.busybox)
        for a in APPLETS:
            c.symlink(f"bin/{a}", "busybox")
        for prog in PROGRAMS:
            c.file(f"bin/{prog}", os.path.join(args.bench_dir, prog))
        if args.perf:
            perf = args.perf if "/" in args.perf else subprocess.run(["which", args.perf], capture_output=True, text=True).stdout.strip()
            if not perf:
                sys.exit("perf not found")
            c.file("usr/bin/perf", perf)
            for lib in shared_libs(perf):
                c.file(lib.lstrip("/"), os.path.realpath(lib))
        if args.selftests:
            for name in sorted(os.listdir(args.selftests)):
                path = os.path.join(args.selftests, name)
                if os.path.isfile(path) and os.access(path, os.X_OK):
                    c.file(f"t/{name}", path)
        for spec in args.add:
            src, _, dest = spec.partition(":")
            c.file(dest or os.path.basename(src), src, 0o755 if os.access(src, os.X_OK) else 0o644)
        c.trailer()
    print(f"{args.output}: {os.path.getsize(args.output)} bytes, {len(c.seen)} entries")


if __name__ == "__main__":
    main()
