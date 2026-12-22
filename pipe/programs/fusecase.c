// SPDX-License-Identifier: GPL-2.0
/*
 * fusecase - splice() between a pipe and /dev/fuse
 *
 *   fusecase reply N
 *	a FUSE server that splices its replies: each is a header and N - 1
 *	pieces of 8 bytes, N buffers in a pipe, spliced into /dev/fuse at once.
 *	A child calls getxattr() on the mount in a loop. The time from when a
 *	request is there until its reply is in /dev/fuse, per reply.
 *   fusecase read
 *	a FUSE mount with one file of 256 MiB whose server splices the data
 *	from a tmpfs file into a pipe and from there into /dev/fuse. A child
 *	read()s the file, opened for direct I/O, 1 MiB at a time. Per MiB read.
 *
 * Runs for SECS seconds (environment, default 1) after 0.2 s and prints
 * "RESULT ns_per_op VALUE" or "RESULT us_per_MiB VALUE". The server has CPU
 * 1, the child CPU 2. Needs root.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fuse.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#define FILE_SIZE	(256UL << 20)
#define MIB		(1UL << 20)

static double secs = 1;
static char dir[] = "/tmp/fusecase-XXXXXX";
static int dev, data;
static char in[(1 << 20) + 4096];

static void die(const char *what)
{
	fprintf(stderr, "fusecase: %s: %s\n", what, strerror(errno));
	umount2(dir, MNT_DETACH);
	rmdir(dir);
	exit(1);
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void pin(int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu % sysconf(_SC_NPROCESSORS_ONLN), &set);
	sched_setaffinity(0, sizeof(set), &set);
}

static void reply(uint64_t unique, int error, const void *arg, size_t len)
{
	struct fuse_out_header oh = { .len = sizeof(oh) + len, .error = error, .unique = unique };
	struct iovec iov[2] = { { &oh, sizeof(oh) }, { (void *)arg, len } };

	/* ENOENT: the request was interrupted meanwhile. */
	if (writev(dev, iov, len ? 2 : 1) < 0 && errno != ENOENT)
		die("write to /dev/fuse");
}

static void init(const struct fuse_in_header *ih)
{
	const struct fuse_init_in *ii = (const void *)(ih + 1);
	struct fuse_init_out io = {
		.major = FUSE_KERNEL_VERSION,
		.minor = ii->minor < FUSE_KERNEL_MINOR_VERSION ? ii->minor : FUSE_KERNEL_MINOR_VERSION,
		.max_readahead = ii->max_readahead,
		.flags = FUSE_MAX_PAGES | FUSE_ASYNC_READ,
		.max_background = 16,
		.congestion_threshold = 12,
		.max_write = 4096,
		.time_gran = 1,
		.max_pages = 256,
	};

	reply(ih->unique, 0, &io, sizeof(io));
}

static void attr(struct fuse_attr *a, uint64_t node)
{
	memset(a, 0, sizeof(*a));
	a->ino = node;
	a->mode = node == 1 ? S_IFDIR | 0755 : S_IFREG | 0644;
	a->nlink = 1;
	a->size = node == 1 ? 4096 : FILE_SIZE;
	a->blocks = a->size / 512;
	a->blksize = 4096;
}

/* Everything but the requests that are measured. 0 if it was one of those. */
static int handle(const struct fuse_in_header *ih)
{
	struct fuse_attr_out ao = { .attr_valid = 3600 };
	struct fuse_entry_out eo = { .nodeid = 2, .entry_valid = 3600, .attr_valid = 3600 };
	struct fuse_open_out oo = { .fh = 1, .open_flags = FOPEN_DIRECT_IO };

	switch (ih->opcode) {
	case FUSE_GETXATTR:
	case FUSE_READ:
		return 0;
	case FUSE_INIT:
		init(ih);
		break;
	case FUSE_GETATTR:
		attr(&ao.attr, ih->nodeid);
		reply(ih->unique, 0, &ao, sizeof(ao));
		break;
	case FUSE_LOOKUP:
		if (ih->nodeid != 1 || strcmp((const char *)(ih + 1), "file")) {
			reply(ih->unique, -ENOENT, NULL, 0);
			break;
		}
		attr(&eo.attr, 2);
		reply(ih->unique, 0, &eo, sizeof(eo));
		break;
	case FUSE_OPEN:
		reply(ih->unique, 0, &oo, sizeof(oo));
		break;
	case FUSE_FLUSH:
	case FUSE_RELEASE:
	case FUSE_ACCESS:
		reply(ih->unique, 0, NULL, 0);
		break;
	case FUSE_FORGET:
	case FUSE_BATCH_FORGET:
	case FUSE_INTERRUPT:
	case FUSE_DESTROY:
		break;
	default:
		reply(ih->unique, -ENOSYS, NULL, 0);
	}
	return 1;
}

static const struct fuse_in_header *next(void)
{
	const struct fuse_in_header *ih = (const void *)in;

	for (;;) {
		ssize_t n = read(dev, in, sizeof(in));

		if (n < 0 && (errno == EINTR || errno == ENOENT || errno == EAGAIN))
			continue;
		if (n < (ssize_t)sizeof(*ih))
			die("read /dev/fuse");
		if (!handle(ih))
			return ih;
	}
}

static void mount_it(void)
{
	char opts[128];

	dev = open("/dev/fuse", O_RDWR);
	if (dev < 0)
		die("/dev/fuse");
	if (!mkdtemp(dir))
		die("mkdtemp");
	snprintf(opts, sizeof(opts), "fd=%d,rootmode=40000,user_id=0,group_id=0", dev);
	if (mount("fusecase", dir, "fuse.fusecase", MS_NOSUID | MS_NODEV, opts))
		die("mount");
}

static void serve_replies(int nbuf)
{
	static struct fuse_out_header oh;
	size_t dlen = (size_t)(nbuf - 1) * 8, len = sizeof(oh) + dlen;
	char *payload = calloc(1, dlen + 1);
	double t_first = now(), t = 0;
	uint64_t n = 0;
	int p[2];

	if (pipe(p) || fcntl(p[1], F_SETPIPE_SZ, 1 << 20) < 0)
		die("pipe");
	for (;;) {
		struct iovec iov = { &oh, sizeof(oh) };
		double t0, t1;

		oh.len = len;
		oh.error = 0;
		oh.unique = next()->unique;
		t0 = now();
		if (vmsplice(p[1], &iov, 1, 0) != sizeof(oh))
			die("vmsplice");
		for (int i = 0; i < nbuf - 1; i++) {
			iov = (struct iovec){ payload + i * 8, 8 };
			if (vmsplice(p[1], &iov, 1, 0) != 8)
				die("vmsplice");
		}
		if (splice(p[0], NULL, dev, NULL, len, 0) != (ssize_t)len)
			die("splice into /dev/fuse");
		t1 = now();
		if (t1 - t_first > 0.2) {
			t += t1 - t0;
			n++;
		}
		if (t1 - t_first > 0.2 + secs)
			break;
	}
	printf("RESULT ns_per_op %.1f\n", t * 1e9 / n);
}

/* Until the child is done. */
static void serve_reads(pid_t child)
{
	int p[2], status;

	if (pipe(p) || fcntl(p[1], F_SETPIPE_SZ, 2 << 20) < 0)
		die("pipe");
	while (waitpid(child, &status, WNOHANG) != child) {
		const struct fuse_in_header *ih = next();
		const struct fuse_read_in *ri = (const void *)(ih + 1);
		struct fuse_out_header oh = { .len = sizeof(oh) + ri->size, .unique = ih->unique };
		struct iovec iov = { &oh, sizeof(oh) };
		loff_t off = ri->offset;
		size_t left = ri->size;

		if (vmsplice(p[1], &iov, 1, 0) != sizeof(oh))
			die("vmsplice");
		while (left) {
			ssize_t n = splice(data, &off, p[1], NULL, left, 0);

			if (n <= 0)
				die("splice from the file");
			left -= n;
		}
		if (splice(p[0], NULL, dev, NULL, oh.len, 0) != (ssize_t)oh.len)
			die("splice into /dev/fuse");
	}
	if (!WIFEXITED(status) || WEXITSTATUS(status)) {
		fprintf(stderr, "fusecase: the reader failed\n");
		umount2(dir, MNT_DETACH);
		rmdir(dir);
		exit(1);
	}
}

int main(int argc, char **argv)
{
	int replies = argc > 2 && !strcmp(argv[1], "reply");
	pid_t pid;

	if (!replies && (argc < 2 || strcmp(argv[1], "read")))
		return 2;
	if (getenv("SECS"))
		secs = atof(getenv("SECS"));
	/* The file is in the memory of the node of the tasks, which are bound later. */
	pin(1);
	if (!replies) {
		char *map;

		data = memfd_create("fusecase", 0);
		if (data < 0 || ftruncate(data, FILE_SIZE))
			die("memfd_create");
		map = mmap(NULL, FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, data, 0);
		if (map == MAP_FAILED)
			die("mmap");
		memset(map, 0x5a, FILE_SIZE);
		munmap(map, FILE_SIZE);
	}
	mount_it();
	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid && replies) {
		static char v[65536];

		pin(2);
		close(dev);
		for (;;)
			if (getxattr(dir, "user.pipe", v, sizeof(v)) < 0)
				_exit(1);
	}
	if (!pid) {
		double t0, t1;
		uint64_t bytes = 0;
		char path[64], *buf;
		int fd;

		pin(2);
		close(dev);
		snprintf(path, sizeof(path), "%s/file", dir);
		fd = open(path, O_RDONLY);
		buf = aligned_alloc(4096, MIB);
		if (fd < 0 || !buf)
			_exit(1);
		memset(buf, 0, MIB);
		t0 = now() + 0.2;
		for (off_t off = 0;; off = (off + MIB) % FILE_SIZE) {
			if (pread(fd, buf, MIB, off) != (ssize_t)MIB)
				_exit(1);
			t1 = now();
			if (t1 > t0)
				bytes += MIB;
			else
				bytes = 0;
			if (t1 > t0 + secs)
				break;
		}
		printf("RESULT us_per_MiB %.2f\n", (t1 - t0) * 1e6 / (bytes / (double)MIB));
		fflush(stdout);
		_exit(0);
	}
	pin(1);
	if (replies)
		serve_replies(atoi(argv[2]));
	else
		serve_reads(pid);
	fflush(stdout);
	if (replies)
		kill(pid, SIGKILL);
	umount2(dir, MNT_DETACH);
	close(dev);
	waitpid(pid, NULL, 0);
	rmdir(dir);
	return 0;
}
