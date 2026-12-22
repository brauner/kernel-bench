// SPDX-License-Identifier: GPL-2.0
/*
 * manytasks - many tasks on one pipe
 *
 *   manytasks shared N SIZE proc|thread block|poll
 *       N tasks on one default pipe: half of them write SIZE bytes per call,
 *       the other half read SIZE bytes per call. One task (N = 1) does both.
 *       "poll": both ends are O_NONBLOCK and a call that would block polls
 *       first. An operation is one read() or write() that moved data.
 *   manytasks jobserver R proc|thread block|poll [free]
 *       a make jobserver: one writer keeps about 64 one-byte tokens in a
 *       pipe, R readers take them with one-byte read()s. An operation is one
 *       token read. "poll": the readers are O_NONBLOCK and poll when there is
 *       no token. The writer is bound like the readers, to the CPU after
 *       theirs: with at least as many readers as CPUs it shares it with one
 *       of them. "free": only the readers are bound, the scheduler puts the
 *       writer where it likes.
 *   manytasks messages W R SIZE PIPESZ proc|thread [touched]
 *       W writers and R readers of SIZE-byte messages on a pipe of PIPESZ
 *       bytes. An operation is one message written. "touched" is TOUCH=1, see
 *       below.
 *   manytasks mixed W splice|vmsplice [US]
 *       one task splices 64 KiB at a time from a file on a tmpfs into a
 *       default pipe, or vmsplices 64 KiB that were never touched, while W
 *       others write 4 KiB at a time and mostly sleep for space. One reader
 *       takes up to 64 KiB per read(). Per MiB that it read. Who got how much into
 *       the pipe makes a difference: the splice moves pages, a write copies. So it
 *       also prints "ALSO NAME VALUE" for spliced_MiB_s, written_MiB_s,
 *       written_percent and read_MiB_s, on which NUMA node the file and the
 *       task that splices it are, and per MiB that was read how often
 *       the splicer, the reader and the writers slept and how many write()s
 *       there were. And how many tasks of each kind were on a CPU at a time
 *       (splicer_on_cpu, reader_on_cpu, writers_on_cpu), from the scheduler's
 *       own time of each task: W writers that all spin for the pipe are W, W
 *       that sleep are 0. US: the reader burns that many microseconds after
 *       every read(), so it comes back later.
 *
 * Every task is bound to a CPU of its own: first one per core, then the SMT
 * siblings, then around again. After a start signal and WARMUP seconds
 * (default 0.3) the operations of all tasks are counted over SECS seconds
 * (default 1). TOUCH=1: the buffers have been touched before the first read()
 * or write(). Prints
 *   RESULT ns_per_op VALUE           (messages, mixed: RESULT us_per_MiB VALUE)
 * the time over all tasks divided by what they did, and "TASKS n" for how many
 * tasks ran. With STATS in the environment also "STAT ..." lines: what the
 * writer of the jobserver spent per FIONREAD and per write(), how many tokens
 * it wrote at once, how often the readers found nothing (EAGAIN) per token.
 * One reader in 16 also looks at how often it slept in each read() (or whether
 * a poll() came before it): who gets the tokens, readers that were woken up
 * for them or readers that came by and never slept.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_TASKS 4096
#define MIXED_FILE (16 << 20)
#define MIXED_PIECE (64 << 10)

struct slot {
	_Alignas(128) _Atomic uint64_t ops;
	_Atomic uint64_t again;
	/* Of a watched reader: tokens without and after sleeping, sleeps, wakeups for nothing. */
	_Atomic uint64_t barged, woken, sleeps, futile;
};

struct shared {
	_Atomic int ready;
	struct slot slot[MAX_TASKS];
};

static struct shared *sh;
static int data[2], startp[2];
static size_t size = 1;
static int use_poll, nonblock_read_only, free_writer, file = -1, want_file;
static int file_node = -1, cpu_node = -1;
static double late;
static pid_t pids[MAX_TASKS];
static int cpus[MAX_TASKS], ncpus;

static void die(const char *what)
{
	fprintf(stderr, "manytasks: %s: %s\n", what, strerror(errno));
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
	struct timespec ts = { .tv_sec = (time_t)s, .tv_nsec = (long)((s - (time_t)s) * 1e9) };

	while (nanosleep(&ts, &ts) && errno == EINTR)
		;
}

/* The NUMA node that has the page at @addr, which was touched. */
static int node_of_page(void *addr)
{
	int status = -1;

	if (syscall(SYS_move_pages, 0, 1UL, &addr, NULL, &status, 0))
		return -1;
	return status;
}

static int node_of_cpu(int cpu)
{
	char path[128];

	for (int n = 0; n < 1024; n++) {
		snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%d/node%d", cpu, n);
		if (!access(path, F_OK))
			return n;
	}
	return -1;
}

/* The CPUs in the order tasks are put on them: one per core first. */
static void cpu_order(void)
{
	int n = sysconf(_SC_NPROCESSORS_ONLN), second[MAX_TASKS], ns = 0;

	for (int c = 0; c < n && c < MAX_TASKS; c++) {
		char path[128], buf[256] = "";
		FILE *f;
		int first;

		snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%d/topology/thread_siblings_list", c);
		f = fopen(path, "r");
		if (f) {
			if (!fgets(buf, sizeof(buf), f))
				buf[0] = 0;
			fclose(f);
		}
		first = buf[0] ? atoi(buf) : c;
		if (first == c)
			cpus[ncpus++] = c;
		else
			second[ns++] = c;
	}
	for (int i = 0; i < ns; i++)
		cpus[ncpus++] = second[i];
	if (!ncpus)
		cpus[ncpus++] = 0;
}

static void bind_to(int i)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpus[i % ncpus], &set);
	sched_setaffinity(0, sizeof(set), &set);
}

static void wait_start(void)
{
	char c;

	atomic_fetch_add(&sh->ready, 1);
	/* Returns 0 when the parent closes its end. */
	while (read(startp[0], &c, 1) < 0 && errno == EINTR)
		;
}

static inline void count(int i)
{
	atomic_fetch_add_explicit(&sh->slot[i].ops, 1, memory_order_relaxed);
}

static void wait_fd(int fd, short events)
{
	struct pollfd pfd = { .fd = fd, .events = events };

	poll(&pfd, 1, -1);
}

/*
 * The first read() or write() of a thread finds memory that was never touched.
 * With TOUCH in the environment it was.
 */
static char *buffer(void)
{
	char *buf = calloc(1, size);

	if (getenv("TOUCH"))
		memset(buf, 1, size);
	return buf;
}

static void writer(int i)
{
	char *buf = buffer();

	for (;;) {
		ssize_t r = write(data[1], buf, size);

		if (r > 0)
			count(i);
		else if (r < 0 && errno == EAGAIN)
			wait_fd(data[1], POLLOUT);
		else if (r < 0 && errno != EINTR)
			return;
	}
}

static long nvcsw(void)
{
	struct rusage ru;

	getrusage(RUSAGE_THREAD, &ru);
	return ru.ru_nvcsw;
}

/* A reader that also counts whether it was asleep before it got its token. */
static void watched_reader(int i)
{
	struct slot *s = &sh->slot[i];
	int polled = 0;
	char c;

	for (;;) {
		long before = use_poll ? 0 : nvcsw(), slept;
		ssize_t r = read(data[0], &c, 1);

		slept = use_poll ? polled : nvcsw() - before;
		if (r > 0) {
			count(i);
			atomic_fetch_add_explicit(slept ? &s->woken : &s->barged, 1, memory_order_relaxed);
			/* More than one sleep in a read(): woken up, nothing left, slept again. */
			if (!use_poll && slept) {
				atomic_fetch_add_explicit(&s->sleeps, slept, memory_order_relaxed);
				atomic_fetch_add_explicit(&s->futile, slept - 1, memory_order_relaxed);
			}
			polled = 0;
		} else if (r < 0 && errno == EAGAIN) {
			atomic_fetch_add_explicit(&s->again, 1, memory_order_relaxed);
			if (polled)
				atomic_fetch_add_explicit(&s->futile, 1, memory_order_relaxed);
			wait_fd(data[0], POLLIN);
			atomic_fetch_add_explicit(&s->sleeps, 1, memory_order_relaxed);
			polled = 1;
		} else if (r == 0 || errno != EINTR) {
			return;
		}
	}
}

static void reader(int i)
{
	char *buf = buffer();

	for (;;) {
		ssize_t r = read(data[0], buf, size);

		if (r > 0) {
			count(i);
		} else if (r < 0 && errno == EAGAIN) {
			atomic_fetch_add_explicit(&sh->slot[i].again, 1, memory_order_relaxed);
			wait_fd(data[0], POLLIN);
		}
		else if (r == 0 || errno != EINTR)
			return;
	}
}

/* mixed: into the pipe without a write(), from @file or from memory. */
static void splicer(void)
{
	char *mem = mmap(NULL, MIXED_PIECE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	struct iovec iov = { .iov_base = mem, .iov_len = MIXED_PIECE };
	loff_t off = 0;
	ssize_t r;

	for (;;) {
		if (file >= 0) {
			if (off + MIXED_PIECE > MIXED_FILE)
				off = 0;
			r = splice(file, &off, data[1], NULL, MIXED_PIECE, 0);
		} else {
			madvise(mem, MIXED_PIECE, MADV_DONTNEED);
			r = vmsplice(data[1], &iov, 1, 0);
		}
		if (r > 0)
			atomic_fetch_add_explicit(&sh->slot[0].ops, r, memory_order_relaxed);
		if (r < 0 && errno != EINTR)
			return;
	}
}

/* Like reader() but it counts bytes. */
static void byte_reader(int i)
{
	char *buf = calloc(1, MIXED_PIECE);

	for (;;) {
		ssize_t r = read(data[0], buf, MIXED_PIECE);

		if (r > 0)
			atomic_fetch_add_explicit(&sh->slot[i].ops, r, memory_order_relaxed);
		else if (r == 0 || errno != EINTR)
			return;
		if (late) {
			double end = now() + late;

			while (now() < end)
				;
		}
	}
}

static void both(int i)
{
	char *buf = calloc(1, size);

	for (;;) {
		if (write(data[1], buf, size) <= 0 || read(data[0], buf, size) <= 0)
			return;
		atomic_fetch_add_explicit(&sh->slot[i].ops, 2, memory_order_relaxed);
	}
}

static void task(int i, int n, int kind)
{
	bind_to(i);
	wait_start();
	switch (kind) {
	case 's':
		if (n == 1)
			both(i);
		else if (i & 1)
			reader(i);
		else
			writer(i);
		break;
	case 'j':
		if (i % 16 == 0 && getenv("STATS"))
			watched_reader(i);
		else
			reader(i);
		break;
	case 'm':
		/* n is the number of writers here. */
		if (i < n)
			writer(i);
		else
			reader(i);
		break;
	case 'x':
		if (i == 0)
			splicer();
		else if (i < n - 1)
			writer(i);
		else
			byte_reader(i);
		break;
	}
}

struct targ {
	int i, n, kind;
};

static void *thread_main(void *p)
{
	struct targ *a = p;

	task(a->i, a->n, a->kind);
	return NULL;
}

static void run(int tasks, int n, int kind, int threads, pid_t *pg)
{
	static struct targ args[MAX_TASKS];

	*pg = 0;
	for (int i = 0; i < tasks; i++) {
		if (threads) {
			pthread_t t;

			args[i] = (struct targ){ i, n, kind };
			if (pthread_create(&t, NULL, thread_main, &args[i]))
				die("pthread_create");
		} else {
			pid_t pid = fork();

			if (pid < 0)
				die("fork");
			if (!pid) {
				setpgid(0, *pg);
				close(startp[1]);
				if (kind == 'j')
					close(data[1]);
				task(i, n, kind);
				_exit(0);
			}
			pids[i] = pid;
			setpgid(pid, *pg ? *pg : pid);
			if (!*pg)
				*pg = pid;
		}
	}
	while (atomic_load(&sh->ready) < tasks)
		snooze(0.001);
	close(startp[1]);
}

/* Of the first TASKS tasks: all of them, or the writers (messages). */
static uint64_t total(int tasks)
{
	uint64_t s = 0;

	for (int i = 0; i < tasks; i++)
		s += atomic_load_explicit(&sh->slot[i].ops, memory_order_relaxed);
	return s;
}

/*
 * How often these tasks, processes, have slept so far. Read from outside, so it
 * costs them nothing.
 */
static uint64_t slept(int first, int end)
{
	uint64_t s = 0;

	for (int i = first; i < end; i++) {
		char path[64], line[256];
		unsigned long long v;
		FILE *f;

		snprintf(path, sizeof(path), "/proc/%d/status", pids[i]);
		f = fopen(path, "r");
		if (!f)
			die(path);
		while (fgets(line, sizeof(line), f))
			if (sscanf(line, "voluntary_ctxt_switches: %llu", &v) == 1)
				s += v;
		fclose(f);
	}
	return s;
}

/*
 * How long these tasks, processes, were on a CPU so far, in ns. Also read from
 * outside: the scheduler's own number, or utime and stime where it isn't
 * kept. A task that spins for a lock is on a CPU, one that sleeps isn't. In a
 * guest with paravirt spinlocks a waiter that halts is on its CPU as well.
 */
static uint64_t on_cpu(int first, int end)
{
	uint64_t s = 0;

	for (int i = first; i < end; i++) {
		unsigned long long ns = 0, ut = 0, st = 0;
		char path[64];
		FILE *f;

		snprintf(path, sizeof(path), "/proc/%d/schedstat", pids[i]);
		f = fopen(path, "r");
		if (f) {
			if (fscanf(f, "%llu", &ns) != 1)
				ns = 0;
			fclose(f);
		}
		if (!ns) {
			snprintf(path, sizeof(path), "/proc/%d/stat", pids[i]);
			f = fopen(path, "r");
			if (!f)
				die(path);
			/* The name of a task of ours has no ")" in it. */
			if (fscanf(f, "%*d %*[^)]) %*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %llu %llu", &ut, &st) == 2)
				ns = (ut + st) * (1000000000ull / sysconf(_SC_CLK_TCK));
			fclose(f);
		}
		s += ns;
	}
	return s;
}

/* The writer of the jobserver: the main task. */
static void feed(double secs, int tasks, uint64_t *a, double *t0, uint64_t *b, double *t1, double warm)
{
	static const char tok[64] = "+";
	double end0 = now() + warm, end1 = end0 + secs, tf = 0, tw = 0, t2 = 0;
	uint64_t nf = 0, nw = 0, tokens = 0, again = 0;
	int counting = 0, stats = getenv("STATS") != NULL;

	if (!free_writer)
		bind_to(tasks);
	for (;;) {
		int avail = 0;
		double t = now();

		if (!counting && t >= end0) {
			*a = total(tasks);
			*t0 = t;
			counting = 1;
			end1 = t + secs;
		} else if (counting && t >= end1) {
			*b = total(tasks);
			*t1 = t;
			if (stats) {
				for (int i = 0; i < tasks; i++)
					again += atomic_load_explicit(&sh->slot[i].again, memory_order_relaxed);
				printf("STAT writer: %.0f ns per FIONREAD, %.0f ns per write(), %.1f tokens per write, %.0f writes/s\n",
				       nf ? tf * 1e9 / nf : 0, nw ? tw * 1e9 / nw : 0, nw ? (double)tokens / nw : 0, nw / secs);
				printf("STAT readers: %.2f EAGAIN per token\n", (double)again / (*b - *a + 1));
				uint64_t bg = 0, wk = 0, sl = 0, fu = 0;

				for (int i = 0; i < tasks; i += 16) {
					bg += atomic_load_explicit(&sh->slot[i].barged, memory_order_relaxed);
					wk += atomic_load_explicit(&sh->slot[i].woken, memory_order_relaxed);
					sl += atomic_load_explicit(&sh->slot[i].sleeps, memory_order_relaxed);
					fu += atomic_load_explicit(&sh->slot[i].futile, memory_order_relaxed);
				}
				printf("STAT watched readers: %.1f%% of their tokens without having slept, %.2f wakeups per token got after a wakeup, %.1f%% of the wakeups for nothing\n",
				       100.0 * bg / (bg + wk + 1), (double)sl / (wk + 1), 100.0 * fu / (sl + 1));
			}
			return;
		}
		if (stats)
			t2 = now();
		if (ioctl(data[0], FIONREAD, &avail))
			avail = 64;
		if (stats && counting) {
			tf += now() - t2;
			nf++;
		}
		if (avail < 64) {
			if (stats)
				t2 = now();
			if (write(data[1], tok, 64 - avail) < 0 && errno != EAGAIN && errno != EINTR)
				die("write");
			if (stats && counting) {
				tw += now() - t2;
				nw++;
				tokens += 64 - avail;
			}
		}
	}
}

int main(int argc, char **argv)
{
	double secs = getenv("SECS") ? atof(getenv("SECS")) : 1;
	double warm = getenv("WARMUP") ? atof(getenv("WARMUP")) : 0.3;
	int tasks, n, kind, threads, pipesz = 0;
	uint64_t a = 0, b = 0, in0 = 0, in1 = 0, wr0 = 0, wr1 = 0;
	uint64_t s_splicer = 0, s_reader = 0, s_writers = 0;
	uint64_t c_splicer = 0, c_reader = 0, c_writers = 0;
	double t0 = 0, t1 = 1;
	char name[160];
	pid_t pg;

	signal(SIGPIPE, SIG_IGN);
	if (argc == 6 && !strcmp(argv[1], "shared")) {
		kind = 's';
		tasks = n = atoi(argv[2]);
		size = atol(argv[3]);
		threads = !strcmp(argv[4], "thread");
		use_poll = !strcmp(argv[5], "poll");
		snprintf(name, sizeof(name), "shared-%d-%zu-%s-%s", n, size, argv[4], argv[5]);
		if (tasks != 1 && tasks & 1)
			tasks++;
	} else if ((argc == 5 || (argc == 6 && !strcmp(argv[5], "free"))) && !strcmp(argv[1], "jobserver")) {
		kind = 'j';
		tasks = n = atoi(argv[2]);
		threads = !strcmp(argv[3], "thread");
		use_poll = !strcmp(argv[4], "poll");
		nonblock_read_only = 1;
		free_writer = argc == 6;
		snprintf(name, sizeof(name), "jobserver-%d-%s-%s%s", n, argv[3], argv[4], free_writer ? "-free" : "");
	} else if ((argc == 7 || (argc == 8 && !strcmp(argv[7], "touched"))) && !strcmp(argv[1], "messages")) {
		if (argc == 8)
			setenv("TOUCH", "1", 1);
		kind = 'm';
		n = atoi(argv[2]);
		tasks = n + atoi(argv[3]);
		size = atol(argv[4]);
		pipesz = atoi(argv[5]);
		threads = !strcmp(argv[6], "thread");
		snprintf(name, sizeof(name), "messages-%dw%dr-%zu-%s", n, tasks - n, size, argv[6]);
	} else if ((argc == 4 || argc == 5) && !strcmp(argv[1], "mixed")) {
		if (argc == 5)
			late = atof(argv[4]) / 1e6;
		kind = 'x';
		tasks = n = atoi(argv[2]) + 2;
		size = 4096;
		threads = 0;
		want_file = !strcmp(argv[3], "splice");
		snprintf(name, sizeof(name), "mixed-%d-%s", n - 2, argv[3]);
	} else {
		fprintf(stderr, "usage: manytasks shared N SIZE proc|thread block|poll\n"
			"       manytasks jobserver R proc|thread block|poll [free]\n"
			"       manytasks messages W R SIZE PIPESZ proc|thread [touched]\n"
			"       manytasks mixed W splice|vmsplice [US]\n");
		return 2;
	}
	if (tasks < 1 || tasks > MAX_TASKS - 1)
		return 2;
	cpu_order();
	if (want_file) {
		static char block[1 << 20];
		cpu_set_t all;

		/* Written on the CPU of the task that splices it: in the memory of its node. */
		sched_getaffinity(0, sizeof(all), &all);
		bind_to(0);
		file = memfd_create("manytasks", 0);
		for (int i = 0; i < MIXED_FILE; i += sizeof(block))
			if (write(file, block, sizeof(block)) != sizeof(block))
				die("memfd");
		/* Say where it is: on another node than the task every splice is slower. */
		{
			volatile char *map = mmap(NULL, MIXED_FILE, PROT_READ, MAP_SHARED, file, 0);

			if (map != MAP_FAILED) {
				(void)map[MIXED_FILE / 2];
				file_node = node_of_page((void *)(map + MIXED_FILE / 2));
				munmap((void *)map, MIXED_FILE);
			}
			cpu_node = node_of_cpu(cpus[0]);
		}
		sched_setaffinity(0, sizeof(all), &all);
	}
	sh = mmap(NULL, sizeof(*sh), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (sh == MAP_FAILED || pipe(data) || pipe(startp))
		die("setup");
	if (pipesz && fcntl(data[1], F_SETPIPE_SZ, pipesz) < 0)
		die("F_SETPIPE_SZ");
	if (use_poll) {
		fcntl(data[0], F_SETFL, O_NONBLOCK);
		if (!nonblock_read_only)
			fcntl(data[1], F_SETFL, O_NONBLOCK);
	}
	run(tasks, n, kind, threads, &pg);
	if (kind == 'j') {
		feed(secs, tasks, &a, &t0, &b, &t1, warm);
	} else {
		int counted = kind == 'm' ? n : tasks;

		snooze(warm);
		if (kind == 'x') {
			s_splicer = slept(0, 1);
			s_writers = slept(1, tasks - 1);
			s_reader = slept(tasks - 1, tasks);
			c_splicer = on_cpu(0, 1);
			c_writers = on_cpu(1, tasks - 1);
			c_reader = on_cpu(tasks - 1, tasks);
		}
		/* mixed: what the reader got, it's the last task. The first one splices. */
		a = kind == 'x' ? atomic_load(&sh->slot[tasks - 1].ops) : total(counted);
		in0 = atomic_load(&sh->slot[0].ops);
		wr0 = total(tasks - 1) - in0;
		t0 = now();
		snooze(secs);
		b = kind == 'x' ? atomic_load(&sh->slot[tasks - 1].ops) : total(counted);
		in1 = atomic_load(&sh->slot[0].ops);
		wr1 = total(tasks - 1) - in1;
		t1 = now();
		if (kind == 'x') {
			s_splicer = slept(0, 1) - s_splicer;
			s_writers = slept(1, tasks - 1) - s_writers;
			s_reader = slept(tasks - 1, tasks) - s_reader;
			c_splicer = on_cpu(0, 1) - c_splicer;
			c_writers = on_cpu(1, tasks - 1) - c_writers;
			c_reader = on_cpu(tasks - 1, tasks) - c_reader;
		}
	}
	if (kind == 'x') {
		double spliced = (in1 - in0) / 1048576.0, written = (wr1 - wr0) * (double)size / 1048576;

		printf("RESULT us_per_MiB %.4f\n", (t1 - t0) * 1e6 / ((double)(b - a) / 1048576));
		printf("ALSO spliced_MiB_s %.1f\nALSO written_MiB_s %.1f\nALSO written_percent %.2f\nALSO read_MiB_s %.1f\n",
		       spliced / (t1 - t0), written / (t1 - t0), 100 * written / (spliced + written), (b - a) / 1048576.0 / (t1 - t0));
		if (want_file)
			printf("ALSO file_on_node %d\nALSO splicer_on_node %d\n", file_node, cpu_node);
		printf("ALSO splicer_sleeps_per_MiB %.3f\nALSO reader_sleeps_per_MiB %.3f\nALSO writer_sleeps_per_MiB %.3f\nALSO writes_per_MiB %.3f\n",
		       s_splicer * 1048576.0 / (b - a), s_reader * 1048576.0 / (b - a), s_writers * 1048576.0 / (b - a),
		       (wr1 - wr0) * 1048576.0 / (b - a));
		/* How many of them are on a CPU at a time: 1 is one task all the time. */
		printf("ALSO splicer_on_cpu %.3f\nALSO reader_on_cpu %.3f\nALSO writers_on_cpu %.3f\n",
		       c_splicer / 1e9 / (t1 - t0), c_reader / 1e9 / (t1 - t0), c_writers / 1e9 / (t1 - t0));
	} else if (kind == 'm') {
		/* Messages written, in MiB/s. */
		printf("RESULT us_per_MiB %.4f\n", (t1 - t0) * 1e6 / ((double)(b - a) * size / 1048576));
	} else {
		printf("RESULT ns_per_op %.2f\n", (t1 - t0) * 1e9 / (double)(b - a));
	}
	printf("TASKS %s %d\n", name, tasks + (kind == 'j'));
	fflush(stdout);
	if (!threads) {
		kill(-pg, SIGKILL);
		while (waitpid(-pg, NULL, 0) > 0)
			;
	}
	_exit(0);
}
