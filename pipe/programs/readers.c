// SPDX-License-Identifier: GPL-2.0
/*
 * readers - many readers of one pipe, whose memory may have to be faulted in
 *
 *   readers N SIZE PIPESZ [fresh] [switches]
 *	One thread writes 64 KiB at a time into a pipe of PIPESZ bytes, N
 *	threads read SIZE bytes at a time. What goes through the pipe is
 *	numbered and the readers check that every read() got consecutive
 *	numbers. The scheduler places the threads. "fresh": the buffer is given
 *	back with MADV_DONTNEED before every read(), so each page of it takes a
 *	page fault and the kernel can't copy with the pipe locked.
 *
 * After WARMUP seconds (environment, default 0.3) it counts for SECS seconds
 * (default 1) and prints
 *   RESULT us_per_MiB VALUE		time per MiB that was read
 * or with "switches"
 *   RESULT switches_per_GB VALUE	context switches of the whole machine
 *					(/proc/stat) per 1e9 bytes
 * and "READERS n served S": how many of the readers got anything. It fails if
 * a read() wasn't consecutive.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define NUMBERS 8192	/* per write(), 64 KiB */

struct reader {
	_Alignas(128) _Atomic uint64_t bytes;
};

static int p[2], fresh;
static size_t size;
static atomic_int broken;

static void die(const char *what)
{
	fprintf(stderr, "readers: %s: %s\n", what, strerror(errno));
	exit(1);
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void snooze(double s)
{
	struct timespec ts = { .tv_sec = s, .tv_nsec = (s - (long)s) * 1e9 };

	while (nanosleep(&ts, &ts) && errno == EINTR)
		;
}

static void *writer(void *arg)
{
	static uint64_t buf[NUMBERS];
	uint64_t seq = 0;

	for (;;) {
		for (int i = 0; i < NUMBERS; i++)
			buf[i] = seq++;
		for (size_t off = 0; off < sizeof(buf); ) {
			ssize_t n = write(p[1], (char *)buf + off, sizeof(buf) - off);

			if (n <= 0)
				die("write");
			off += n;
		}
	}
	return arg;
}

static void *reader(void *arg)
{
	struct reader *me = arg;
	uint64_t *buf = mmap(NULL, size, PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);

	if (buf == MAP_FAILED)
		die("mmap");
	for (;;) {
		ssize_t n;

		if (fresh && madvise(buf, size, MADV_DONTNEED))
			die("madvise");
		n = read(p[0], buf, size);
		if (n <= 0)
			die("read");
		if (n % 8)
			atomic_store(&broken, 1);
		for (size_t i = 1; i < (size_t)n / 8; i++)
			if (buf[i] != buf[i - 1] + 1)
				atomic_store(&broken, 1);
		atomic_fetch_add_explicit(&me->bytes, n, memory_order_relaxed);
	}
	return NULL;
}

static uint64_t switches(void)
{
	FILE *f = fopen("/proc/stat", "r");
	unsigned long long v = 0;
	char line[8192];

	if (!f)
		die("/proc/stat");
	while (fgets(line, sizeof(line), f))
		if (sscanf(line, "ctxt %llu", &v) == 1)
			break;
	fclose(f);
	if (!v)
		die("no ctxt in /proc/stat");
	return v;
}

int main(int argc, char **argv)
{
	double secs = getenv("SECS") ? atof(getenv("SECS")) : 1;
	double warm = getenv("WARMUP") ? atof(getenv("WARMUP")) : 0.3;
	int count = 0, n, served = 0;
	uint64_t a = 0, b = 0, c0, c1;
	struct reader *r;
	double t0, t1;
	pthread_t t;

	if (argc < 4)
		return 2;
	n = atoi(argv[1]);
	size = atol(argv[2]);
	for (int i = 4; i < argc; i++) {
		if (!strcmp(argv[i], "fresh"))
			fresh = 1;
		else if (!strcmp(argv[i], "switches"))
			count = 1;
		else
			return 2;
	}
	if (n < 1 || size < 8 || size % 8)
		return 2;
	if (pipe(p) || fcntl(p[1], F_SETPIPE_SZ, atol(argv[3])) < 0)
		die("pipe");
	r = aligned_alloc(128, n * sizeof(*r));
	if (!r)
		die("memory");
	memset(r, 0, n * sizeof(*r));
	if (pthread_create(&t, NULL, writer, NULL))
		die("pthread_create");
	for (int i = 0; i < n; i++)
		if (pthread_create(&t, NULL, reader, &r[i]))
			die("pthread_create");

	snooze(warm);
	for (int i = 0; i < n; i++)
		a += atomic_load(&r[i].bytes);
	c0 = switches();
	t0 = now();
	snooze(secs);
	for (int i = 0; i < n; i++)
		b += atomic_load(&r[i].bytes);
	c1 = switches();
	t1 = now();
	for (int i = 0; i < n; i++)
		served += !!atomic_load(&r[i].bytes);

	if (atomic_load(&broken)) {
		fprintf(stderr, "readers: a read() wasn't consecutive\n");
		_exit(1);
	}
	if (b == a) {
		fprintf(stderr, "readers: nothing was read\n");
		_exit(1);
	}
	if (count)
		printf("RESULT switches_per_GB %.1f\n", (c1 - c0) / ((b - a) / 1e9));
	else
		printf("RESULT us_per_MiB %.4f\n", (t1 - t0) * 1e6 / ((double)(b - a) / 1048576));
	printf("READERS %d served %d\n", n, served);
	fflush(stdout);
	_exit(0);
}
