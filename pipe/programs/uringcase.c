// SPDX-License-Identifier: GPL-2.0
/*
 * uringcase SIZE fresh|spliced - read and write a pipe through io_uring
 *
 * One task writes SIZE bytes into a pipe and reads them back, each with a
 * request of its own that it waits for, per round. "spliced": one splice()
 * into and one out of the pipe came first. The files of a pipe may be used
 * without blocking (FMODE_NOWAIT), so io_uring does such a request inline.
 * Older kernels take that away with the first splice() and every request goes
 * to a worker from then on.
 *
 * Runs for SECS seconds (environment, default 1), prints "RESULT ns_per_op
 * VALUE". Raw system calls, no liburing.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static int ring;
static unsigned *sq_tail, *sq_mask, *sq_array, *cq_head, *cq_tail, *cq_mask;
static struct io_uring_sqe *sqes;
static struct io_uring_cqe *cqes;

static void die(const char *what)
{
	fprintf(stderr, "uringcase: %s: %s\n", what, strerror(errno));
	exit(1);
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void setup(void)
{
	struct io_uring_params p = { .flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_COOP_TASKRUN };
	size_t len;
	char *sq;

	ring = syscall(SYS_io_uring_setup, 8, &p);
	if (ring < 0)
		die("io_uring_setup");
	if (!(p.features & IORING_FEAT_SINGLE_MMAP))
		die("no IORING_FEAT_SINGLE_MMAP");
	len = p.sq_off.array + p.sq_entries * sizeof(unsigned);
	if (len < p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe))
		len = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
	sq = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, ring, IORING_OFF_SQ_RING);
	sqes = mmap(NULL, p.sq_entries * sizeof(*sqes), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE,
		    ring, IORING_OFF_SQES);
	if (sq == MAP_FAILED || sqes == MAP_FAILED)
		die("mmap");
	sq_tail = (unsigned *)(sq + p.sq_off.tail);
	sq_mask = (unsigned *)(sq + p.sq_off.ring_mask);
	sq_array = (unsigned *)(sq + p.sq_off.array);
	cq_head = (unsigned *)(sq + p.cq_off.head);
	cq_tail = (unsigned *)(sq + p.cq_off.tail);
	cq_mask = (unsigned *)(sq + p.cq_off.ring_mask);
	cqes = (struct io_uring_cqe *)(sq + p.cq_off.cqes);
}

static void request(int op, int fd, void *buf, unsigned len)
{
	unsigned tail = *sq_tail, i = tail & *sq_mask, head;
	struct io_uring_sqe *s = &sqes[i];

	memset(s, 0, sizeof(*s));
	s->opcode = op;
	s->fd = fd;
	s->addr = (uintptr_t)buf;
	s->len = len;
	s->off = (uint64_t)-1;
	sq_array[i] = i;
	__atomic_store_n(sq_tail, tail + 1, __ATOMIC_RELEASE);
	while (syscall(SYS_io_uring_enter, ring, 1, 1, IORING_ENTER_GETEVENTS, NULL, 0) < 0)
		if (errno != EINTR)
			die("io_uring_enter");
	head = *cq_head;
	while (head == __atomic_load_n(cq_tail, __ATOMIC_ACQUIRE))
		syscall(SYS_io_uring_enter, ring, 0, 1, IORING_ENTER_GETEVENTS, NULL, 0);
	if (cqes[head & *cq_mask].res != (int)len) {
		fprintf(stderr, "uringcase: result %d\n", cqes[head & *cq_mask].res);
		exit(1);
	}
	__atomic_store_n(cq_head, head + 1, __ATOMIC_RELEASE);
}

int main(int argc, char **argv)
{
	size_t size = argc > 1 ? atol(argv[1]) : 1;
	int spliced = argc > 2 && !strcmp(argv[2], "spliced");
	double secs = getenv("SECS") ? atof(getenv("SECS")) : 1, t0, t;
	uint64_t ops = 0;
	cpu_set_t set;
	char *buf;
	int p[2];

	if (argc < 3 || (!spliced && strcmp(argv[2], "fresh")) || size < 1 || size > 65536)
		return 2;
	CPU_ZERO(&set);
	CPU_SET(1 % sysconf(_SC_NPROCESSORS_ONLN), &set);
	sched_setaffinity(0, sizeof(set), &set);
	buf = aligned_alloc(4096, 65536);
	if (!buf || pipe(p))
		die("setup");
	memset(buf, 1, 65536);
	if (spliced) {
		int file = memfd_create("uringcase", 0), null = open("/dev/null", O_WRONLY);
		loff_t off = 0;

		if (file < 0 || null < 0 || write(file, buf, 4096) != 4096 ||
		    splice(file, &off, p[1], NULL, 4096, 0) != 4096 ||
		    splice(p[0], NULL, null, NULL, 4096, 0) != 4096)
			die("splice");
	}
	setup();
	t0 = now();
	do {
		for (int i = 0; i < 16; i++) {
			request(IORING_OP_WRITE, p[1], buf, size);
			request(IORING_OP_READ, p[0], buf, size);
		}
		ops += 16;
	} while ((t = now()) - t0 < secs);
	printf("RESULT ns_per_op %.1f\n", (t - t0) * 1e9 / ops);
	return 0;
}
