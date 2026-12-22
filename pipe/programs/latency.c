// SPDX-License-Identifier: GPL-2.0
/*
 * latency - how late does a realtime task get its CPU next to pipe I/O?
 *
 *   latency SIZE PIPESZ|0 [idle]
 *	One task writes and then reads SIZE bytes on one pipe, over and over, on
 *	CPU 1. The pipe has PIPESZ bytes, 0: the default size. A SCHED_FIFO
 *	thread on the same CPU sleeps until the next point in time, one every
 *	100 us, and looks at how late it runs. Whatever the kernel does with
 *	preemption disabled makes it late, e.g. a copy under a spinlock. "idle":
 *	without the pipe I/O, for comparison.
 *
 * Runs for SECS seconds (environment, default 1) and prints
 *   RESULT ns_late VALUE	99.9% of the wakeups weren't later than that
 *   LATENCY n N median A p99 B p999 C max D rt 0|1
 * Needs root for SCHED_FIFO, without it "rt 0" and it fails.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define STEP 100000	/* ns */

static double secs = 1;
static uint64_t *late;
static long nr, max;

static void die(const char *what)
{
	fprintf(stderr, "latency: %s: %s\n", what, strerror(errno));
	exit(1);
}

static uint64_t ns(const struct timespec *ts)
{
	return ts->tv_sec * 1000000000ULL + ts->tv_nsec;
}

static void pin(pthread_t t, int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	errno = pthread_setaffinity_np(t, sizeof(set), &set);
	if (errno)
		die("affinity");
}

static void *watch(void *arg)
{
	struct timespec next, t;

	clock_gettime(CLOCK_MONOTONIC, &next);
	while (nr < max) {
		next.tv_nsec += STEP;
		if (next.tv_nsec >= 1000000000) {
			next.tv_nsec -= 1000000000;
			next.tv_sec++;
		}
		while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) == EINTR)
			;
		clock_gettime(CLOCK_MONOTONIC, &t);
		late[nr++] = ns(&t) - ns(&next);
		/* More than one step late: the points in between are gone. */
		while (ns(&next) + STEP < ns(&t)) {
			next.tv_nsec += STEP;
			if (next.tv_nsec >= 1000000000) {
				next.tv_nsec -= 1000000000;
				next.tv_sec++;
			}
		}
	}
	return arg;
}

static int by_value(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

	return x < y ? -1 : x > y;
}

int main(int argc, char **argv)
{
	struct sched_param prio = { .sched_priority = 50 };
	int p[2], idle = argc > 3 && !strcmp(argv[3], "idle"), rt;
	size_t size = argc > 2 ? atol(argv[1]) : 0;
	pthread_t t;
	char *buf;

	if (!size)
		return 2;
	if (getenv("SECS"))
		secs = atof(getenv("SECS"));
	max = secs * 1e9 / STEP;
	late = calloc(max, sizeof(*late));
	buf = malloc(size);
	if (!late || !buf || pipe(p))
		die("setup");
	memset(late, 0xff, max * sizeof(*late));
	memset(buf, 1, size);
	if (atol(argv[2]) && fcntl(p[1], F_SETPIPE_SZ, atol(argv[2])) < 0)
		die("F_SETPIPE_SZ");
	if (fcntl(p[1], F_GETPIPE_SZ) < (long)size)
		die("the pipe is too small");
	pin(pthread_self(), 1);
	errno = pthread_create(&t, NULL, watch, NULL);
	if (errno)
		die("pthread_create");
	pin(t, 1);
	rt = !pthread_setschedparam(t, SCHED_FIFO, &prio);

	while (__atomic_load_n(&nr, __ATOMIC_RELAXED) < max) {
		if (idle) {
			usleep(1000);
			continue;
		}
		if (write(p[1], buf, size) != (ssize_t)size || read(p[0], buf, size) != (ssize_t)size)
			die("pipe I/O");
	}
	pthread_join(t, NULL);
	qsort(late, nr, sizeof(*late), by_value);
	if (rt)
		printf("RESULT ns_late %lu\n", (unsigned long)late[nr * 999 / 1000]);
	printf("LATENCY n %ld median %lu p99 %lu p999 %lu max %lu rt %d\n", nr, (unsigned long)late[nr / 2],
	       (unsigned long)late[nr * 99 / 100], (unsigned long)late[nr * 999 / 1000], (unsigned long)late[nr - 1], rt);
	return !rt;
}
