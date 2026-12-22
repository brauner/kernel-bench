// SPDX-License-Identifier: GPL-2.0
/*
 * claimstress - does everyone who waits for a pipe get woken up?
 *
 *   claimstress READERS POLLERS SPLICERS WRITERS SECONDS [SEED]
 *
 * For the pipe spinlock series, where a consumer claims the tail of the pipe while
 * it copies without the pipe lock and others have to wait for that. In rounds:
 * everyone who takes data out makes one call that gets some and then rests until the
 * next round. WRITERS write some bytes and then nobody does anything anymore. So
 * whoever sleeps has to be woken up by those who were there before, and nobody comes
 * back and hides that a wakeup got lost. If there is data in the pipe and a task sleeps
 * in its call for TIMEOUT seconds (environment, default 20) without anything moving,
 * that's reported with the kernel stacks of all tasks that aren't done. If the pipe
 * runs empty before everyone had a call that gets some, a few more bytes are written.
 *
 *   READERS	read() into memory that they have given back with MADV_DONTNEED, most of
 *		the time: each page takes a page fault, so they claim the tail
 *   POLLERS	the same through a file description with O_NONBLOCK, after poll()
 *   SPLICERS	splice() to /dev/null or to a file in memory
 *
 * Meanwhile a thread sends signals at random times, with and without SA_RESTART, to
 * every other task (SIGNALS=0: it doesn't). Not to all of them: a signal also wakes up
 * a task whose wakeup got lost. And another thread changes the size of the pipe
 * (RESIZE=0). At the end the write end is closed while everyone waits in a call, and
 * all of them have to see that. Prints "STRESS ok ..." or "STRESS HANG ...".
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define MAX_TASKS 1024
#define BUF (256 << 10)

enum { READER, POLLER, SPLICER, WRITER };

struct task {
	pthread_t thread;
	int kind;
	_Atomic pid_t tid;
	_Atomic int done;
	_Atomic int round;		/* the last one in which it got something */
	_Atomic uint64_t since;		/* in ms, when it began the call that it is in */
	uint64_t seed;
};

static struct task task[MAX_TASKS];
static int ntasks, nwriters, p[2], nonblock, null, file;
static _Atomic uint64_t consumed, signals, resizes, interrupted, faulted;
static char trash[BUF];
static _Atomic int64_t share;		/* what the writers still have to write in this round */
static _Atomic int round_nr, writers_busy, resting, stop;
static _Atomic int fresh;		/* of 8 calls, how many get fresh memory in this round */

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void die(const char *what)
{
	fprintf(stderr, "claimstress: %s: %s\n", what, strerror(errno));
	exit(2);
}

static uint64_t rnd(uint64_t *s)
{
	*s ^= *s << 13;
	*s ^= *s >> 7;
	*s ^= *s << 17;
	return *s;
}

static void nap(uint64_t ns)
{
	struct timespec ts = { ns / 1000000000, ns % 1000000000 };

	nanosleep(&ts, NULL);
}

static size_t some_size(uint64_t *s)
{
	switch (rnd(s) % 4) {
	case 0:
		return 1 + rnd(s) % 64;
	case 1:
		return 1 + rnd(s) % 4096;
	case 2:
		return 4096 * (1 + rnd(s) % 16);
	default:
		return 1 + rnd(s) % BUF;
	}
}

static void *consumer(void *arg)
{
	struct task *t = arg;
	uint64_t s = t->seed;
	char *buf = mmap(NULL, BUF, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	int seen = 0;

	if (buf == MAP_FAILED)
		die("mmap");
	/* A page fault for each page, whatever the machine has set. */
	madvise(buf, BUF, MADV_NOHUGEPAGE);
	memset(buf, 1, BUF);
	atomic_store(&t->tid, syscall(SYS_gettid));
	for (;;) {
		size_t size = some_size(&s);
		ssize_t r = -1;

		while (atomic_load(&round_nr) == seen)
			nap(1000);
		seen = atomic_load(&round_nr);
		if (t->kind != SPLICER && rnd(&s) % 8 < (unsigned)atomic_load(&fresh)) {
			madvise(buf, BUF, MADV_DONTNEED);
			atomic_fetch_add_explicit(&faulted, 1, memory_order_relaxed);
		}
		/* Not all at the same time. */
		if (rnd(&s) % 2)
			nap(rnd(&s) % 100000);
		atomic_store(&t->since, (uint64_t)(now() * 1000));
		while (r < 0) {
			if (t->kind == READER) {
				r = read(p[0], buf, size);
			} else if (t->kind == POLLER) {
				struct pollfd pfd = { .fd = nonblock, .events = POLLIN };

				r = read(nonblock, buf, size);
				if (r < 0 && errno == EAGAIN) {
					poll(&pfd, 1, -1);
					continue;
				}
			} else if (size % 2) {
				r = splice(p[0], NULL, null, NULL, size, 0);
			} else {
				loff_t off = 0;

				r = splice(p[0], NULL, file, &off, size, 0);
			}
			if (r < 0 && errno != EINTR)
				die("read or splice");
			if (r < 0)
				atomic_fetch_add_explicit(&interrupted, 1, memory_order_relaxed);
		}
		atomic_store(&t->since, 0);
		if (!r)
			break;
		atomic_fetch_add(&consumed, r);
		atomic_store(&t->round, seen);
		atomic_fetch_add(&resting, 1);
	}
	atomic_store(&t->done, 1);
	return NULL;
}

static void *writer(void *arg)
{
	struct task *t = arg;
	uint64_t s = t->seed;
	char *buf = calloc(1, BUF);
	int seen = 0;

	atomic_store(&t->tid, syscall(SYS_gettid));
	while (!atomic_load(&stop)) {
		if (atomic_load(&round_nr) == seen) {
			nap(1000);
			continue;
		}
		seen = atomic_load(&round_nr);
		for (;;) {
			int64_t size = some_size(&s), left = atomic_fetch_sub(&share, size);
			ssize_t r;

			if (left <= 0)
				break;
			if (size > left)
				size = left;
			for (int64_t n = 0; n < size; n += r) {
				r = write(p[1], buf, size - n);
				if (r < 0 && errno == EINTR)
					r = 0;
				else if (r < 0)
					die("write");
			}
		}
		atomic_fetch_sub(&writers_busy, 1);
	}
	atomic_store(&t->done, 1);
	return NULL;
}

static void *signaller(void *arg)
{
	uint64_t s = *(uint64_t *)arg;

	while (!atomic_load(&stop)) {
		struct task *t = &task[rnd(&s) % ((ntasks + 1) / 2) * 2];

		if (atomic_load(&t->tid) && !atomic_load(&t->done)) {
			syscall(SYS_tgkill, getpid(), atomic_load(&t->tid), rnd(&s) % 2 ? SIGUSR1 : SIGUSR2);
			atomic_fetch_add_explicit(&signals, 1, memory_order_relaxed);
		}
		nap(rnd(&s) % 10000);
	}
	return NULL;
}

static void *resizer(void *arg)
{
	uint64_t s = *(uint64_t *)arg;

	while (!atomic_load(&stop)) {
		/* EBUSY: more in it than that. */
		if (fcntl(p[1], F_SETPIPE_SZ, 4096 << (rnd(&s) % 9)) > 0)
			atomic_fetch_add_explicit(&resizes, 1, memory_order_relaxed);
		nap(rnd(&s) % 1000000);
	}
	return NULL;
}

static void handler(int sig)
{
}

/* By main(), which never blocks: what doesn't fit comes the next time. */
static void write_all(size_t size)
{
	static char buf[128 << 10];
	struct pollfd pfd = { .fd = p[1], .events = POLLOUT };

	if (poll(&pfd, 1, 0) == 1 && write(p[1], buf, size > 4096 ? size % 4096 + 1 : size) < 0 && errno != EINTR)
		die("write");
}

static void hang(const char *what, int rounds)
{
	int left = -1;

	ioctl(p[0], FIONREAD, &left);
	printf("STRESS HANG %s: round %d, %d of %d had their call, %d bytes in the pipe of %d\n", what, rounds,
	       atomic_load(&resting), ntasks - nwriters, left, fcntl(p[0], F_GETPIPE_SZ));
	for (int i = 0; i < ntasks; i++) {
		static const char *const name[] = { "reader", "poller", "splicer", "writer" };
		char path[64], buf[2048];
		ssize_t n = 0;
		int fd;

		if (atomic_load(&task[i].done) || !atomic_load(&task[i].since))
			continue;
		snprintf(path, sizeof(path), "/proc/self/task/%d/stack", atomic_load(&task[i].tid));
		fd = open(path, O_RDONLY);
		if (fd >= 0)
			n = read(fd, buf, sizeof(buf) - 1);
		buf[n > 0 ? n : 0] = 0;
		printf("-- %s %d, in this call for %.1f s\n%s", name[task[i].kind], atomic_load(&task[i].tid),
		       atomic_load(&task[i].since) ? now() - atomic_load(&task[i].since) / 1000.0 : 0, buf);
		if (fd >= 0)
			close(fd);
	}
	fflush(stdout);
	_exit(1);
}

int main(int argc, char **argv)
{
	double timeout = getenv("TIMEOUT") ? atof(getenv("TIMEOUT")) : 20, end;
	struct sigaction sa = { .sa_handler = handler };
	uint64_t s, s1, s2, slowest = 0, more = 0;
	int signals_on = !getenv("SIGNALS") || atoi(getenv("SIGNALS")), resize_on = !getenv("RESIZE") || atoi(getenv("RESIZE"));
	pthread_t sig, size;
	int n[4], rounds = 0;
	char path[64];

	if (argc < 6) {
		fprintf(stderr, "usage: claimstress READERS POLLERS SPLICERS WRITERS SECONDS [SEED]\n");
		return 2;
	}
	s = argc > 6 ? strtoull(argv[6], NULL, 0) : (uint64_t)(now() * 1e6) ^ getpid();
	s |= 1;
	for (int k = 0; k < 4; k++)
		ntasks += n[k] = atoi(argv[k + 1]);
	nwriters = n[WRITER];
	if (ntasks > MAX_TASKS || !nwriters)
		return 2;
	sigaction(SIGUSR1, &sa, NULL);
	sa.sa_flags = SA_RESTART;
	sigaction(SIGUSR2, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	if (pipe(p))
		die("pipe");
	snprintf(path, sizeof(path), "/proc/self/fd/%d", p[0]);
	nonblock = open(path, O_RDONLY | O_NONBLOCK);
	null = open("/dev/null", O_WRONLY);
	file = memfd_create("claimstress", 0);
	if (nonblock < 0 || null < 0 || file < 0)
		die("open");
	printf("STRESS seed %lu: %d readers, %d pollers, %d splicers, %d writers\n", s, n[0], n[1], n[2], n[3]);
	fflush(stdout);

	for (int k = 0, i = 0; k < 4; k++)
		for (int j = 0; j < n[k]; j++, i++) {
			task[i].kind = k;
			task[i].seed = rnd(&s) | 1;
			if (pthread_create(&task[i].thread, NULL, k == WRITER ? writer : consumer, &task[i]))
				die("pthread_create");
		}
	s1 = rnd(&s) | 1;
	s2 = rnd(&s) | 1;
	if ((signals_on && pthread_create(&sig, NULL, signaller, &s1)) || (resize_on && pthread_create(&size, NULL, resizer, &s2)))
		die("pthread_create");

	fcntl(p[0], F_GETPIPE_SZ);
	end = now() + atof(argv[5]);
	while (now() < end) {
		int consumers = ntasks - nwriters, last = -1, left, n;
		/* From next to nothing to more than everyone can take at once. */
		uint64_t total = 1 + rnd(&s) % (rnd(&s) % 2 ? 64 * consumers : consumers * (BUF / 2));
		double t = now(), moved = t, took;

		atomic_store(&resting, 0);
		atomic_store(&fresh, rnd(&s) % 9);
		atomic_store(&share, total);
		atomic_store(&writers_busy, nwriters);
		atomic_fetch_add(&round_nr, 1);
		rounds++;
		for (;;) {
			int busy = atomic_load(&writers_busy);

			n = atomic_load(&resting);
			ioctl(p[0], FIONREAD, &left);
			if (n == consumers && !left && !busy)
				break;
			if (n == consumers) {
				/* Nobody else takes it: the rest. */
				while (read(nonblock, trash, sizeof(trash)) > 0)
					;
			} else if (!left && !busy) {
				/* Too little for everyone, e.g., for one or for a few. */
				write_all(1 + rnd(&s) % (rnd(&s) % 2 ? 100 : 100000));
				more++;
				moved = now();
			}
			if (n * 2 + !left != last) {
				last = n * 2 + !left;
				moved = now();
			}
			if (now() - moved > timeout)
				hang("there is data and somebody sleeps", rounds);
			nap(2000);
		}
		took = now() - t;
		if (took * 1e6 > slowest)
			slowest = took * 1e6;
	}
	/* Everyone in a call on an empty pipe, and then nobody writes anymore. */
	atomic_fetch_add(&round_nr, 1);
	nap(200000000);
	atomic_store(&stop, 1);
	if (signals_on)
		pthread_join(sig, NULL);
	if (resize_on)
		pthread_join(size, NULL);
	for (int i = 0; i < ntasks; i++)
		if (task[i].kind == WRITER)
			pthread_join(task[i].thread, NULL);
	close(p[1]);
	end = now() + timeout;
	for (int i = 0; i < ntasks; i++)
		while (!atomic_load(&task[i].done)) {
			if (now() > end)
				hang("somebody does not see the end", rounds);
			nap(100000);
		}
	printf("STRESS ok %d rounds, %lu more writes, %lu MiB, %lu signals, %lu interrupted calls, %lu resizes, %lu calls with fresh memory, slowest round %lu us\n",
	       rounds, more, atomic_load(&consumed) >> 20, atomic_load(&signals), atomic_load(&interrupted), atomic_load(&resizes), atomic_load(&faulted), slowest);
	return 0;
}
