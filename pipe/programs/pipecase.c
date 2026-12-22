// SPDX-License-Identifier: GPL-2.0
/*
 * pipecase - one benchmark case of pipe I/O and of the splice family per run
 *
 * Runs the case for SECS seconds (environment, default 1) and prints one line
 *	RESULT ns_per_op VALUE		(per round, per write() ...: see below)
 *	RESULT us_per_MiB VALUE		(per MiB that went through)
 *	RESULT insns_per_op VALUE	(instructions, rw-insns only)
 * Lower is better in all of them. cases.toml has the plain name of every case. Where
 * two tasks work together each has a CPU of its own (CPUs 1 and 2, the
 * writers of splice-file from CPU 2 on).
 *
 *   rw SIZE [fresh-read|fresh-write|fresh-ahead]
 *	write(SIZE) + read(SIZE) on one pipe in one task, per round. Fresh: the
 *	buffer is given back with MADV_DONTNEED before every call, so each page
 *	of it takes a page fault. fresh-ahead: the read()s fill one big new buffer
 *	piece by piece, like a program that reads until the end. Each starts on the
 *	page on which the last one ended, which is there, and goes on into new ones.
 *   rw-insns SIZE
 *	the same round, but how many instructions it takes in the kernel and
 *	not how long. The CPU counts them for this task, in chunks of about
 *	half a millisecond. It's the median of the chunks, so the timer tick
 *	that some of them have in them doesn't count. Needs root.
 *   pingpong
 *	two tasks pass a byte back and forth through two pipes, per round trip
 *   stream SIZE
 *	a thread writes SIZE bytes at a time, another reads 64 KiB at a time,
 *	per write()
 *   small-write SIZE N | small-read SIZE N
 *	N write()s of SIZE bytes that share pages, then one read() of all of
 *	it: per write(), or per read()
 *   big-write SIZE
 *	write(SIZE) into a default pipe that another process reads all the
 *	time, per write()
 *   file-null PIPESZ | sendfile-pipe PIPESZ
 *	splice() or sendfile() from a file into a pipe of PIPESZ bytes, then
 *	splice() to /dev/null, per MiB
 *   file-sock
 *	splice(file -> pipe) + splice(pipe -> unix socket), per MiB
 *   proxy | sock-null
 *	splice(TCP -> pipe) + splice(pipe -> TCP or /dev/null), per MiB
 *   sendfile-file | sendfile-tcp | copy-file-range
 *	1 MiB at a time from a tmpfs file into a tmpfs file or a TCP socket,
 *	per MiB
 *   tee
 *	tee(64 KiB pipe -> pipe) + splice(pipe -> /dev/null), per round
 *   splice-pipe
 *	splice(64 KiB pipe A -> pipe B) + splice(B -> /dev/null), per round; A
 *	is filled again with a tee() from a third pipe
 *   vmsplice-in PAGES [threads]
 *	vmsplice(PAGES pages -> pipe) + splice(pipe -> /dev/null) in one task,
 *	per round; with "threads" another thread empties the pipe, per
 *	vmsplice()
 *   vmsplice-out PAGES
 *	write(PAGES pages) + vmsplice(pipe -> memory), per round
 *   file-read PIPESZ
 *	splice(file -> pipe) + read(pipe -> memory), per MiB
 *   splice-file WRITERS SIZE spread|same
 *	WRITERS processes of write(SIZE) keep a 1 MiB pipe full, a splice() of
 *	1 MiB at a time puts it into a tmpfs file, per MiB. "same": the writers
 *	run on the CPU of the splicer.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/perf_event.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define FILE_SIZE	(256UL << 20)
#define MIB		(1UL << 20)

static double secs = 1;
static volatile int stop;

static void die(const char *what)
{
	fprintf(stderr, "pipecase: %s: %s\n", what, strerror(errno));
	exit(1);
}

static uint64_t now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

static int running(uint64_t t0, uint64_t *t)
{
	*t = now();
	return *t - t0 < (uint64_t)(secs * 1e9);
}

static void result_op(uint64_t ns, uint64_t ops)
{
	printf("RESULT ns_per_op %.2f\n", (double)ns / ops);
}

static void result_mib(uint64_t ns, uint64_t bytes)
{
	printf("RESULT us_per_MiB %.3f\n", (double)ns / 1000 / ((double)bytes / MIB));
}

static void pin(int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu % sysconf(_SC_NPROCESSORS_ONLN), &set);
	sched_setaffinity(0, sizeof(set), &set);
}

static void *mem(size_t len, int fill)
{
	char *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);

	if (p == MAP_FAILED)
		die("mmap");
	memset(p, fill, len);
	return p;
}

static void make_pipe(int p[2], int size)
{
	if (pipe(p))
		die("pipe");
	if (size && fcntl(p[1], F_SETPIPE_SZ, size) < 0)
		die("F_SETPIPE_SZ");
}

static int null_fd(void)
{
	int fd = open("/dev/null", O_WRONLY);

	if (fd < 0)
		die("/dev/null");
	return fd;
}

/* A tmpfs file of FILE_SIZE bytes, all of it in the page cache. */
static int data_file(void)
{
	int fd = memfd_create("pipecase", 0);
	char *map;

	if (fd < 0 || ftruncate(fd, FILE_SIZE))
		die("memfd_create");
	map = mmap(NULL, FILE_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED)
		die("mmap");
	memset(map, 0x5a, FILE_SIZE);
	munmap(map, FILE_SIZE);
	return fd;
}

static void tcp_pair(int sv[2])
{
	struct sockaddr_in addr = {
		.sin_family = AF_INET,
		.sin_addr.s_addr = htonl(INADDR_LOOPBACK),
	};
	socklen_t len = sizeof(addr);
	int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;

	if (ls < 0 || bind(ls, (struct sockaddr *)&addr, sizeof(addr)) ||
	    listen(ls, 1) || getsockname(ls, (struct sockaddr *)&addr, &len))
		die("listen");
	sv[0] = socket(AF_INET, SOCK_STREAM, 0);
	if (sv[0] < 0 || connect(sv[0], (struct sockaddr *)&addr, sizeof(addr)))
		die("connect");
	sv[1] = accept(ls, NULL, NULL);
	if (sv[1] < 0)
		die("accept");
	close(ls);
	setsockopt(sv[0], IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
}

static void *drain(void *arg)
{
	char *buf = mem(MIB, 0);

	pin(2);
	while (read((long)arg, buf, MIB) > 0)
		;
	return NULL;
}

static void *feed(void *arg)
{
	char *buf = mem(MIB, 0x33);

	pin(3);
	while (write((long)arg, buf, MIB) > 0)
		;
	return NULL;
}

static void thread(void *(*fn)(void *), long arg)
{
	pthread_t t;

	if (pthread_create(&t, NULL, fn, (void *)arg))
		die("pthread_create");
}

static void splice_all(int in, int out, size_t n, unsigned int flags)
{
	while (n) {
		ssize_t m = splice(in, NULL, out, NULL, n, flags);

		if (m <= 0)
			die("splice out of the pipe");
		n -= m;
	}
}

static void bench_rw(size_t size, const char *how)
{
	int fresh_read = how && !strcmp(how, "fresh-read"), fresh_write = how && !strcmp(how, "fresh-write");
	int ahead = how && !strcmp(how, "fresh-ahead");
	char *wbuf, *rbuf = mem(size, 1), *big = NULL;
	size_t all = 64 * size + 8192;
	uint64_t t0, t, ops = 0;
	int p[2];

	if (how && !fresh_read && !fresh_write && !ahead)
		exit(2);
	if (ahead) {
		big = mmap(NULL, all, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (big == MAP_FAILED)
			die("mmap");
		/* Small pages everywhere: a huge one is there for many read()s. */
		madvise(big, all, MADV_NOHUGEPAGE);
	}
	/* Shared memory for the write buffer: its pages come back zeroed, not missing. */
	wbuf = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (wbuf == MAP_FAILED)
		die("mmap");
	memset(wbuf, 1, size);
	make_pipe(p, size > 65536 ? MIB : 0);
	t0 = now();
	do {
		if (ahead) {
			madvise(big, all, MADV_DONTNEED);
			big[0] = 1;
		}
		for (int i = 0; i < 64; i++) {
			if (ahead)
				rbuf = big + 100 + i * size;
			if (fresh_write)
				madvise(wbuf, size, MADV_DONTNEED);
			if (write(p[1], wbuf, size) != (ssize_t)size)
				die("write");
			if (fresh_read)
				madvise(rbuf, size, MADV_DONTNEED);
			if (read(p[0], rbuf, size) != (ssize_t)size)
				die("read");
		}
		ops += 64;
	} while (running(t0, &t));
	result_op(t - t0, ops);
}

/* Instructions in the kernel for that many rounds. */
static uint64_t count_rounds(int fd, int p[2], char *buf, size_t size, int rounds)
{
	uint64_t v;

	if (ioctl(fd, PERF_EVENT_IOC_RESET, 0) || ioctl(fd, PERF_EVENT_IOC_ENABLE, 0))
		die("perf event");
	for (int i = 0; i < rounds; i++) {
		if (write(p[1], buf, size) != (ssize_t)size)
			die("write");
		if (read(p[0], buf, size) != (ssize_t)size)
			die("read");
	}
	if (ioctl(fd, PERF_EVENT_IOC_DISABLE, 0))
		die("perf event");
	/* An event that the CPU has no counter for reads as end of file. */
	if (read(fd, &v, sizeof(v)) != sizeof(v)) {
		fprintf(stderr, "pipecase: no counter for instructions\n");
		exit(1);
	}
	return v;
}

static int by_value(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

	return x < y ? -1 : x > y;
}

static uint64_t median(uint64_t *v, int n)
{
	qsort(v, n, sizeof(*v), by_value);
	return v[n / 2];
}

#define CHUNKS 8192

static void bench_rw_insns(size_t size)
{
	struct perf_event_attr attr = {
		.type = PERF_TYPE_HARDWARE,
		.size = sizeof(attr),
		.config = PERF_COUNT_HW_INSTRUCTIONS,
		.disabled = 1,
		.pinned = 1,
		.exclude_user = 1,
	};
	int fd = syscall(SYS_perf_event_open, &attr, 0, -1, -1, 0);
	uint64_t *v = mem(CHUNKS * sizeof(*v), 0), t0, t, empty;
	char *buf = mem(size, 1);
	int p[2], rounds = 1, n = 0;

	if (fd < 0)
		die("perf_event_open");
	make_pipe(p, size > 65536 ? MIB : 0);
	for (;;) {
		t0 = now();
		count_rounds(fd, p, buf, size, rounds);
		if (now() - t0 > 250000)
			break;
		rounds *= 2;
	}
	/* What a chunk without a round has: the ends of the two ioctl()s. */
	for (int i = 0; i < 101; i++)
		v[i] = count_rounds(fd, p, buf, size, 0);
	empty = median(v, 101);
	t0 = now();
	do {
		v[n++] = count_rounds(fd, p, buf, size, rounds);
	} while (running(t0, &t) && n < CHUNKS);
	printf("RESULT insns_per_op %.2f\n", (double)(median(v, n) - empty) / rounds);
	printf("CHUNKS %d of %d rounds, %lu without a round\n", n, rounds, (unsigned long)empty);
}

static void bench_pingpong(void)
{
	uint64_t t0, t, ops = 0;
	int a[2], b[2];
	char c = 0;
	pid_t pid;

	make_pipe(a, 0);
	make_pipe(b, 0);
	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid) {
		pin(2);
		close(a[1]);
		close(b[0]);
		while (read(a[0], &c, 1) == 1 && write(b[1], &c, 1) == 1)
			;
		_exit(0);
	}
	pin(1);
	close(a[0]);
	close(b[1]);
	t0 = now();
	do {
		for (int i = 0; i < 64; i++)
			if (write(a[1], &c, 1) != 1 || read(b[0], &c, 1) != 1)
				die("ping-pong");
		ops += 64;
	} while (running(t0, &t));
	close(a[1]);
	waitpid(pid, NULL, 0);
	result_op(t - t0, ops);
}

static void *stream_reader(void *arg)
{
	char *buf = mem(65536, 0);

	pin(2);
	while (read((long)arg, buf, 65536) > 0)
		;
	return NULL;
}

static void bench_stream(size_t size)
{
	char *buf = mem(size, 1);
	uint64_t t0, t, ops = 0;
	int p[2];

	make_pipe(p, 0);
	thread(stream_reader, p[0]);
	pin(1);
	t0 = now();
	do {
		for (int i = 0; i < 64; i++)
			if (write(p[1], buf, size) != (ssize_t)size)
				die("write");
		ops += 64;
	} while (running(t0, &t));
	result_op(t - t0, ops);
}

static void bench_small(size_t size, int n, int reads)
{
	char *buf = mem(size * n, 1);
	uint64_t t0, t, a, tw = 0, tr = 0, rounds = 0;
	int p[2];

	make_pipe(p, 0);
	t0 = now();
	do {
		a = now();
		for (int i = 0; i < n; i++)
			if (write(p[1], buf + i * size, size) != (ssize_t)size)
				die("write");
		tw += now() - a;
		a = now();
		if (read(p[0], buf, size * n) != (ssize_t)(size * n))
			die("read");
		tr += now() - a;
		rounds++;
	} while (running(t0, &t));
	if (reads)
		result_op(tr, rounds);
	else
		result_op(tw, rounds * n);
}

static void bench_big_write(size_t size)
{
	char *buf = mem(size, 1);
	uint64_t t0, t, ops = 0;
	int p[2];
	pid_t pid;

	make_pipe(p, 0);
	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid) {
		pin(2);
		close(p[1]);
		while (read(p[0], buf, size) > 0)
			;
		_exit(0);
	}
	pin(1);
	t0 = now();
	do {
		if (write(p[1], buf, size) != (ssize_t)size)
			die("write");
		ops++;
	} while (running(t0, &t));
	close(p[1]);
	waitpid(pid, NULL, 0);
	result_op(t - t0, ops);
}

/* From a file into a pipe of @psz bytes and out of it, @psz at a time. */
static void bench_file(int psz, int how)
{
	int file = data_file(), out, p[2];
	uint64_t t0, t, bytes = 0;
	char *buf = NULL;
	loff_t off = 0;

	make_pipe(p, psz == 65536 ? 0 : psz);
	if (how == 's') {		/* to a unix socket */
		int sv[2];

		if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv))
			die("socketpair");
		thread(drain, sv[1]);
		out = sv[0];
	} else if (how == 'r') {	/* read() into memory */
		buf = mem(psz, 0);
		out = -1;
	} else {
		out = null_fd();
	}
	pin(1);
	t0 = now();
	do {
		ssize_t n;

		if (off >= (loff_t)FILE_SIZE)
			off = 0;
		if (how == 'f') {	/* sendfile() into the pipe */
			off_t o = off;

			n = sendfile(p[1], file, &o, psz);
			off = o;
		} else {
			n = splice(file, &off, p[1], NULL, psz, 0);
		}
		if (n <= 0)
			die("from the file into the pipe");
		bytes += n;
		if (how == 'r') {
			for (ssize_t left = n; left > 0;) {
				ssize_t m = read(p[0], buf, left);

				if (m <= 0)
					die("read");
				left -= m;
			}
		} else {
			splice_all(p[0], out, n, 0);
		}
	} while (running(t0, &t));
	result_mib(t - t0, bytes);
}

/* From a TCP socket into a pipe and on to another one or to /dev/null. */
static void bench_sock(int proxy)
{
	uint64_t t0, t, bytes = 0;
	int in[2], out[2], p[2];

	tcp_pair(in);
	make_pipe(p, MIB);
	if (proxy) {
		tcp_pair(out);
		thread(drain, out[1]);
	} else {
		out[0] = null_fd();
	}
	thread(feed, in[0]);
	pin(1);
	t0 = now();
	do {
		ssize_t n = splice(in[1], NULL, p[1], NULL, MIB, SPLICE_F_MOVE | SPLICE_F_MORE);

		if (n <= 0)
			die("splice from the socket");
		bytes += n;
		splice_all(p[0], out[0], n, SPLICE_F_MOVE | (proxy ? SPLICE_F_MORE : 0));
	} while (running(t0, &t));
	result_mib(t - t0, bytes);
}

static void bench_sendfile(int how)
{
	int file = data_file(), out;
	uint64_t t0, t, bytes = 0;

	if (how == 't') {
		int sv[2];

		tcp_pair(sv);
		thread(drain, sv[1]);
		out = sv[0];
	} else {
		out = memfd_create("pipecase-out", 0);
		if (out < 0 || ftruncate(out, FILE_SIZE))
			die("memfd_create");
	}
	pin(1);
	t0 = now();
	do {
		off_t off = 0, oout = 0;

		if (how != 't' && lseek(out, 0, SEEK_SET))
			die("lseek");
		while (off < (off_t)FILE_SIZE) {
			ssize_t n;

			if (how == 'c') {
				n = copy_file_range(file, &off, out, &oout, MIB, 0);
			} else {
				n = sendfile(out, file, &off, MIB);
			}
			if (n <= 0)
				die(how == 'c' ? "copy_file_range" : "sendfile");
			bytes += n;
			if (!running(t0, &t))
				break;
		}
	} while (running(t0, &t));
	result_mib(t - t0, bytes);
}

static void bench_tee(int splice_between)
{
	int a[2], b[2], m[2], null = null_fd();
	static char buf[65536];
	uint64_t t0, t, ops = 0;

	make_pipe(m, 0);
	make_pipe(a, 0);
	make_pipe(b, 0);
	if (write(m[1], buf, sizeof(buf)) != sizeof(buf))
		die("write");
	t0 = now();
	do {
		for (int i = 0; i < 16; i++) {
			if (splice_between) {
				if (tee(m[0], a[1], sizeof(buf), 0) != sizeof(buf))
					die("tee");
				if (splice(a[0], NULL, b[1], NULL, sizeof(buf), 0) != sizeof(buf))
					die("splice from pipe to pipe");
			} else if (tee(m[0], b[1], sizeof(buf), 0) != sizeof(buf)) {
				die("tee");
			}
			splice_all(b[0], null, sizeof(buf), 0);
		}
		ops += 16;
	} while (running(t0, &t));
	result_op(t - t0, ops);
}

static int vm_pipe[2];

static void *vm_reader(void *arg)
{
	int null = (long)arg;

	pin(2);
	while (!stop)
		if (splice(vm_pipe[0], NULL, null, NULL, MIB, SPLICE_F_NONBLOCK) < 0 && errno != EAGAIN)
			die("splice");
	return NULL;
}

static void bench_vmsplice(size_t pages, int out, int threads)
{
	size_t len = pages * 4096;
	char *buf = mem(len, 7), *ubuf = mem(len, 0);
	uint64_t t0, t, ops = 0;
	int null = null_fd();

	make_pipe(vm_pipe, MIB);
	if (threads)
		thread(vm_reader, null);
	pin(1);
	t0 = now();
	do {
		struct iovec iov = { out ? ubuf : buf, len };

		if (out) {
			if (write(vm_pipe[1], buf, len) != (ssize_t)len)
				die("write");
			if (vmsplice(vm_pipe[0], &iov, 1, 0) != (ssize_t)len)
				die("vmsplice to memory");
		} else {
			if (vmsplice(vm_pipe[1], &iov, 1, 0) != (ssize_t)len)
				die("vmsplice");
			if (!threads)
				splice_all(vm_pipe[0], null, len, 0);
		}
		ops++;
	} while (running(t0, &t));
	stop = 1;
	result_op(t - t0, ops);
}

static void bench_splice_file(int writers, size_t wsz, int same)
{
	uint64_t t0, t, bytes = 0;
	pid_t pid[64];
	int p[2], fd;
	char *buf;

	if (writers < 1 || writers > 64)
		exit(2);
	make_pipe(p, MIB);
	fd = memfd_create("pipecase-dst", 0);
	buf = mem(MIB, 1);
	if (fd < 0 || pwrite(fd, buf, MIB, 0) != (ssize_t)MIB)
		die("memfd_create");
	for (int w = 0; w < writers; w++) {
		pid[w] = fork();
		if (pid[w] < 0)
			die("fork");
		if (!pid[w]) {
			char *wbuf = mem(wsz, 2);

			close(p[0]);
			pin(same ? 1 : 2 + w);
			while (write(p[1], wbuf, wsz) > 0)
				;
			_exit(0);
		}
	}
	pin(1);
	/* Until the pipe is full. */
	for (int i = 0; i < 2000; i++) {
		int avail = 0;

		ioctl(p[0], FIONREAD, &avail);
		if (avail >= (int)MIB)
			break;
		usleep(1000);
	}
	t0 = now();
	do {
		loff_t off = 0;
		ssize_t n = splice(p[0], NULL, fd, &off, MIB, 0);

		if (n <= 0)
			die("splice into the file");
		bytes += n;
	} while (running(t0, &t));
	for (int w = 0; w < writers; w++)
		kill(pid[w], SIGKILL);
	for (int w = 0; w < writers; w++)
		waitpid(pid[w], NULL, 0);
	result_mib(t - t0, bytes);
}

static const char *arg(int argc, char **argv, int i)
{
	if (i >= argc)
		exit(2);
	return argv[i];
}

int main(int argc, char **argv)
{
	const char *c = argc > 1 ? argv[1] : "";
#define ARG(i)	arg(argc, argv, i)
#define NUM(i)	atol(ARG(i))

	signal(SIGPIPE, SIG_IGN);
	if (getenv("SECS"))
		secs = atof(getenv("SECS"));
	/*
	 * The cases that bind their tasks to CPUs 1 to 3 start out on CPU 1. What
	 * they allocate before the tasks are bound, like the file that is spliced
	 * and the buffers, is then in the memory of the node of these CPUs and not
	 * of the one where the scheduler happened to start the program. The cases
	 * with one task that the scheduler places stay as they are.
	 */
	if (strcmp(c, "rw") && strcmp(c, "rw-insns") && strcmp(c, "small-write") &&
	    strcmp(c, "small-read") && strcmp(c, "tee") && strcmp(c, "splice-pipe"))
		pin(1);
	if (!strcmp(c, "rw"))
		bench_rw(NUM(2), argc > 3 ? argv[3] : NULL);
	else if (!strcmp(c, "rw-insns"))
		bench_rw_insns(NUM(2));
	else if (!strcmp(c, "pingpong"))
		bench_pingpong();
	else if (!strcmp(c, "stream"))
		bench_stream(NUM(2));
	else if (!strcmp(c, "small-write"))
		bench_small(NUM(2), NUM(3), 0);
	else if (!strcmp(c, "small-read"))
		bench_small(NUM(2), NUM(3), 1);
	else if (!strcmp(c, "big-write"))
		bench_big_write(NUM(2));
	else if (!strcmp(c, "file-null"))
		bench_file(NUM(2), 'n');
	else if (!strcmp(c, "sendfile-pipe"))
		bench_file(NUM(2), 'f');
	else if (!strcmp(c, "file-sock"))
		bench_file(65536, 's');
	else if (!strcmp(c, "file-read"))
		bench_file(NUM(2), 'r');
	else if (!strcmp(c, "proxy"))
		bench_sock(1);
	else if (!strcmp(c, "sock-null"))
		bench_sock(0);
	else if (!strcmp(c, "sendfile-file"))
		bench_sendfile('f');
	else if (!strcmp(c, "sendfile-tcp"))
		bench_sendfile('t');
	else if (!strcmp(c, "copy-file-range"))
		bench_sendfile('c');
	else if (!strcmp(c, "tee"))
		bench_tee(0);
	else if (!strcmp(c, "splice-pipe"))
		bench_tee(1);
	else if (!strcmp(c, "vmsplice-in"))
		bench_vmsplice(NUM(2), 0, argc > 3 && !strcmp(argv[3], "threads"));
	else if (!strcmp(c, "vmsplice-out"))
		bench_vmsplice(NUM(2), 1, 0);
	else if (!strcmp(c, "splice-file"))
		bench_splice_file(NUM(2), NUM(3), !strcmp(ARG(4), "same"));
	else
		return 2;
	fflush(stdout);
	_exit(0);
}
