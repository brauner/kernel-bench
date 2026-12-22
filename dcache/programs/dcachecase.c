// SPDX-License-Identifier: GPL-2.0
/*
 * dcachecase - one benchmark case of dentry reference counting per run
 *
 * Runs the case for SECS seconds (environment, default 1) and prints one line
 *	RESULT ns_per_op VALUE		(per call or per round, see below)
 *	RESULT insns_per_op VALUE	(instructions in the kernel, "insns" only)
 *	RESULT cycles_per_op VALUE	(CPU cycles in the kernel, "cycles" only)
 *	RESULT misses_per_op VALUE	(mispredicted branches in the kernel,
 *					 "misses" only)
 * Lower is better. cases.toml has the plain name of every case. The files are
 * in a new directory below the current one, four components deep. Their names
 * are absolute, or relative to the current directory with "rel" as the first
 * word. A walk in RCU mode takes one reference either way, to the dentry
 * that it ends at: complete_walk() doesn't take one to the root dentry.
 *
 * What takes and drops a reference to a dentry in each of them:
 *
 *   open | opath
 *	open() + close() of one file, O_RDONLY or O_PATH. The path walk ends in
 *	lockref_get_not_dead() on the file's dentry, the struct file keeps that
 *	reference, close() drops it with lockref_put_return().
 *   stat
 *	stat() of one file: lockref_get_not_dead() and lockref_put_return() on
 *	its dentry.
 *   stat36
 *	stat() of a file whose name has 36 characters: with an inline name of
 *	40 bytes it is in the dentry, with one of 32 bytes it isn't.
 *   create
 *	open(O_CREAT | O_EXCL) + close() + unlink() of one name: a dentry is
 *	allocated, linked below its parent, deleted and freed, with the count
 *	changes that have ->d_lock held.
 *   reopen
 *	open("/proc/self/fd/N", O_PATH) + close() of an open file: the magic
 *	link takes its reference with path_get(), that's lockref_get().
 *   pipe
 *	pipe() + close() of both ends: a dentry that isn't hashed. The first
 *	close() drops a reference that isn't the last one, the second drops
 *	the last one and the dentry is killed, so dput() takes ->d_lock.
 *   ovl
 *	open() + close() of a file on an overlayfs whose layers are on tmpfs:
 *	each open takes two more references with lockref_get(), one on the
 *	overlayfs dentry and one on the dentry of the layer. Needs root.
 *   walk N [own]
 *	N processes: half of them stat() a file in a directory with a long
 *	name, the other half create and unlink files in that directory. Per
 *	stat() of one process. For kernels that keep the list of children in
 *	another cache line of the dentry than mainline does. With "own" every
 *	one of the first half has a file of its own there, so that they share
 *	the dentry of the directory and nothing else.
 *   many open|opath|stat N same|own
 *	N processes, each on a CPU of its own, all on the same file or each on
 *	a file of its own in the same directory. Per call: N * time / calls.
 *   cycles | misses | l1i | itlb | front open|opath|stat|create|reopen|pipe
 *	like insns below, for the CPU cycles, the mispredicted branches, the
 *	misses of the first level instruction cache and of the instruction
 *	TLB and the cycles that the frontend stalled, as the CPU counts them
 *	in the kernel. Two kernels that execute the same instructions can
 *	differ in all of them, by where their code is.
 *   insns open|opath|stat|create|reopen|pipe|ovl
 *	how many instructions one round takes in the kernel and not how long.
 *	The CPU counts them for this task in chunks of about a quarter of a
 *	millisecond. It's the median of the chunks, so the timer tick that some
 *	of them have in them doesn't count. Needs root.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double secs = 1;
static char top[256], dir[320], file[384], file36[384], name[384], link_[64], merged[320];
static int have_ovl, relative;

static void die(const char *what)
{
	fprintf(stderr, "dcachecase: %s: %s\n", what, strerror(errno));
	exit(1);
}

static uint64_t now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

static void pin(int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu % sysconf(_SC_NPROCESSORS_ONLN), &set);
	sched_setaffinity(0, sizeof(set), &set);
}

static void touch(const char *path)
{
	int fd = open(path, O_CREAT | O_WRONLY, 0600);

	if (fd < 0)
		die(path);
	close(fd);
}

static void cleanup(void)
{
	char cmd[320];

	if (have_ovl)
		umount2(merged, MNT_DETACH);
	snprintf(cmd, sizeof(cmd), "rm -rf %s", top);
	if (system(cmd))
		;
}

static void setup(void)
{
	char path[320], cwd[192];

	if (relative) {
		snprintf(top, sizeof(top), "dcachecase.%d", getpid());
	} else {
		if (!getcwd(cwd, sizeof(cwd)))
			die("getcwd");
		snprintf(top, sizeof(top), "%s/dcachecase.%d", strcmp(cwd, "/") ? cwd : "", getpid());
	}
	snprintf(dir, sizeof(dir), "%s/a/b/c", top);
	snprintf(path, sizeof(path), "%s/a", top);
	if (mkdir(top, 0700) || mkdir(path, 0700))
		die("mkdir");
	snprintf(path, sizeof(path), "%s/a/b", top);
	if (mkdir(path, 0700) || mkdir(dir, 0700))
		die("mkdir");
	snprintf(file, sizeof(file), "%s/file", dir);
	/* 36 characters: more than 32 and less than 40 */
	snprintf(file36, sizeof(file36), "%s/0123456789abcdef0123456789abcdef0123", dir);
	snprintf(name, sizeof(name), "%s/new", dir);
	touch(file);
	touch(file36);
	atexit(cleanup);
}

static void setup_ovl(void)
{
	char lower[320], upper[320], work[320], opts[1024], why[200] = "";
	FILE *f;

	snprintf(lower, sizeof(lower), "%s/lower", top);
	snprintf(upper, sizeof(upper), "%s/upper", top);
	snprintf(work, sizeof(work), "%s/work", top);
	snprintf(merged, sizeof(merged), "%s/merged", top);
	if (mkdir(lower, 0700) || mkdir(upper, 0700) || mkdir(work, 0700) || mkdir(merged, 0700))
		die("mkdir");
	snprintf(opts, sizeof(opts), "%s/file", lower);
	touch(opts);
	snprintf(opts, sizeof(opts), "lowerdir=%s,upperdir=%s,workdir=%s", lower, upper, work);
	if (mount("overlay", merged, "overlay", 0, opts)) {
		int err = errno;

		/* the kernel says why in its log */
		f = popen("dmesg | grep 'overlayfs: ' | tail -n 1", "r");
		if (f) {
			if (!fgets(why, sizeof(why), f))
				why[0] = 0;
			pclose(f);
		}
		fprintf(stderr, "dcachecase: mount overlay: %s: %s", strerror(err), why[0] ? why : "\n");
		exit(1);
	}
	have_ovl = 1;
	snprintf(file, sizeof(file), "%s/file", merged);
}

static void setup_reopen(void)
{
	int fd = open(file, O_PATH);

	if (fd < 0)
		die("open");
	snprintf(link_, sizeof(link_), "/proc/self/fd/%d", fd);
}

/* One round of each case. */
static void op_open(void)
{
	int fd = open(file, O_RDONLY);

	if (fd < 0)
		die("open");
	close(fd);
}

static void op_opath(void)
{
	int fd = open(file, O_PATH);

	if (fd < 0)
		die("open");
	close(fd);
}

static void op_stat(void)
{
	struct stat st;

	if (stat(file, &st))
		die("stat");
}

static void op_stat36(void)
{
	struct stat st;

	if (stat(file36, &st))
		die("stat");
}

static void op_create(void)
{
	int fd = open(name, O_CREAT | O_EXCL | O_WRONLY, 0600);

	if (fd < 0)
		die("create");
	close(fd);
	if (unlink(name))
		die("unlink");
}

static void op_reopen(void)
{
	int fd = open(link_, O_PATH);

	if (fd < 0)
		die("reopen");
	close(fd);
}

typedef void (*op_t)(void);

static void op_pipe(void)
{
	int fds[2];

	if (pipe(fds))
		die("pipe");
	close(fds[0]);
	close(fds[1]);
}

static op_t pick(const char *what)
{
	if (!strcmp(what, "pipe"))
		return op_pipe;
	if (!strcmp(what, "stat36"))
		return op_stat36;
	if (!strcmp(what, "open"))
		return op_open;
	if (!strcmp(what, "opath"))
		return op_opath;
	if (!strcmp(what, "stat"))
		return op_stat;
	if (!strcmp(what, "create"))
		return op_create;
	if (!strcmp(what, "reopen")) {
		setup_reopen();
		return op_reopen;
	}
	if (!strcmp(what, "ovl")) {
		setup_ovl();
		return op_open;
	}
	fprintf(stderr, "dcachecase: no case %s\n", what);
	exit(1);
}

static void bench_one(op_t op)
{
	uint64_t t0, t, ops = 0;

	pin(1);
	for (int i = 0; i < 10000; i++)
		op();
	t0 = now();
	do {
		for (int i = 0; i < 1000; i++)
			op();
		ops += 1000;
		t = now();
	} while (t - t0 < (uint64_t)(secs * 1e9));
	printf("RESULT ns_per_op %.2f\n", (double)(t - t0) / ops);
}

/* --- many processes --------------------------------------------------------- */
struct shared {
	volatile int go, stop;
	struct {
		volatile uint64_t ops;
		char pad[56];
	} task[];
};

static void bench_many(const char *what, int n, int own)
{
	struct shared *sh = mmap(NULL, sizeof(*sh) + n * sizeof(sh->task[0]), PROT_READ | PROT_WRITE,
				 MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	op_t op = pick(what);
	uint64_t t0, t, ops = 0;
	pid_t *pids = calloc(n, sizeof(*pids));

	if (sh == MAP_FAILED || !pids)
		die("mmap");
	for (int i = 0; i < n; i++) {
		pids[i] = fork();
		if (pids[i] < 0)
			die("fork");
		if (!pids[i]) {
			uint64_t mine = 0;

			pin(i);
			if (own) {
				snprintf(file, sizeof(file), "%s/file%d", dir, i);
				touch(file);
			}
			for (int j = 0; j < 1000; j++)
				op();
			sh->task[i].ops = 1;
			while (!sh->go)
				usleep(1000);
			while (!sh->stop) {
				for (int j = 0; j < 100; j++)
					op();
				mine += 100;
				sh->task[i].ops = mine;
			}
			_exit(0);
		}
	}
	for (int i = 0; i < n; i++)
		while (!sh->task[i].ops)
			usleep(1000);
	for (int i = 0; i < n; i++)
		sh->task[i].ops = 0;
	sh->go = 1;
	usleep(100000);
	for (int i = 0; i < n; i++)
		ops -= sh->task[i].ops;
	t0 = now();
	usleep((useconds_t)(secs * 1e6));
	for (int i = 0; i < n; i++)
		ops += sh->task[i].ops;
	t = now();
	sh->stop = 1;
	for (int i = 0; i < n; i++)
		waitpid(pids[i], NULL, 0);
	if (!ops)
		die("no calls");
	printf("RESULT ns_per_op %.2f\n", (double)(t - t0) * n / ops);
}

/* --- instructions ------------------------------------------------------------ */
static uint64_t count_rounds(int fd, op_t op, int rounds)
{
	uint64_t v;

	ioctl(fd, PERF_EVENT_IOC_RESET, 0);
	ioctl(fd, PERF_EVENT_IOC_ENABLE, 0);
	for (int i = 0; i < rounds; i++)
		op();
	ioctl(fd, PERF_EVENT_IOC_DISABLE, 0);
	if (read(fd, &v, sizeof(v)) != sizeof(v)) {
		fprintf(stderr, "dcachecase: no counter for instructions\n");
		exit(1);
	}
	return v;
}

static int by_value(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

	return x < y ? -1 : x > y;
}

/*
 * Half of the processes stat() a file in a directory whose name is longer
 * than eight characters, the other half create and unlink files of their
 * own in that directory. The path walk of the first half compares the name
 * of the directory, which reaches into the second cache line of its dentry.
 * What the second half writes of that dentry is its lock and its list of
 * children. Per stat() of one of the first half.
 *
 * With @own every walker has a file of its own in that directory. Then the
 * walkers share nothing but the dentry of the directory, and what they wait
 * for is its cache lines and not the count of one file.
 */
static void bench_walk(int n, int own)
{
	struct shared *sh = mmap(NULL, sizeof(*sh) + n * sizeof(sh->task[0]), PROT_READ | PROT_WRITE,
				 MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	static char longdir[448], target[512], mine_name[512];
	uint64_t t0, t, ops = 0;
	pid_t *pids = calloc(n, sizeof(*pids));
	int walkers = 0;

	if (sh == MAP_FAILED || !pids)
		die("mmap");
	snprintf(longdir, sizeof(longdir), "%s/a-directory-with-a-long-name", dir);
	if (mkdir(longdir, 0700))
		die("mkdir");
	snprintf(target, sizeof(target), "%s/file", longdir);
	touch(target);
	for (int i = 0; own && i < n; i += 2) {
		snprintf(mine_name, sizeof(mine_name), "%s/file%d", longdir, i);
		touch(mine_name);
	}
	for (int i = 0; i < n; i++) {
		int walker = !(i & 1);

		walkers += walker;
		pids[i] = fork();
		if (pids[i] < 0)
			die("fork");
		if (!pids[i]) {
			uint64_t mine = 0;
			struct stat st;
			int fd;

			pin(i);
			snprintf(mine_name, sizeof(mine_name), "%s/new%d", longdir, i);
			if (own && walker)
				snprintf(target, sizeof(target), "%s/file%d", longdir, i);
			sh->task[i].ops = 1;
			while (!sh->go)
				usleep(1000);
			while (!sh->stop) {
				for (int j = 0; j < 100; j++) {
					if (walker) {
						if (stat(target, &st))
							die("stat");
						continue;
					}
					fd = open(mine_name, O_CREAT | O_EXCL | O_WRONLY, 0600);
					if (fd < 0)
						die("create");
					close(fd);
					unlink(mine_name);
				}
				mine += 100;
				if (walker)
					sh->task[i].ops = mine;
			}
			_exit(0);
		}
	}
	for (int i = 0; i < n; i++)
		while (!sh->task[i].ops)
			usleep(1000);
	for (int i = 0; i < n; i++)
		sh->task[i].ops = 0;
	sh->go = 1;
	usleep(100000);
	for (int i = 0; i < n; i += 2)
		ops -= sh->task[i].ops;
	t0 = now();
	usleep((useconds_t)(secs * 1e6));
	for (int i = 0; i < n; i += 2)
		ops += sh->task[i].ops;
	t = now();
	sh->stop = 1;
	for (int i = 0; i < n; i++)
		waitpid(pids[i], NULL, 0);
	if (!ops)
		die("no calls");
	printf("RESULT ns_per_op %.2f\n", (double)(t - t0) * walkers / ops);
}

static uint64_t median(uint64_t *v, int n)
{
	qsort(v, n, sizeof(*v), by_value);
	return v[n / 2];
}

#define CHUNKS 8192

/* Read misses of one of the caches, with the type in the upper half. */
#define HW_CACHE(cache)	(((uint64_t)PERF_TYPE_HW_CACHE << 32) | (cache) | \
			 (PERF_COUNT_HW_CACHE_OP_READ << 8) | \
			 (PERF_COUNT_HW_CACHE_RESULT_MISS << 16))

static void bench_insns(op_t op, uint64_t config, const char *unit)
{
	struct perf_event_attr attr = {
		.type = config >> 32,
		.size = sizeof(attr),
		.config = (uint32_t)config,
		.disabled = 1,
		.pinned = 1,
		.exclude_user = 1,
	};
	int fd = syscall(SYS_perf_event_open, &attr, 0, -1, -1, 0);
	static uint64_t v[CHUNKS];
	uint64_t t0, empty;
	int rounds = 1, n = 0;

	if (fd < 0)
		die("perf_event_open");
	pin(1);
	for (int i = 0; i < 10000; i++)
		op();
	for (;;) {
		t0 = now();
		count_rounds(fd, op, rounds);
		if (now() - t0 > 250000)
			break;
		rounds *= 2;
	}
	/* What a chunk without a round has: the ends of the two ioctl()s. */
	for (int i = 0; i < 101; i++)
		v[i] = count_rounds(fd, op, 0);
	empty = median(v, 101);
	t0 = now();
	do {
		v[n++] = count_rounds(fd, op, rounds);
	} while (now() - t0 < (uint64_t)(secs * 1e9) && n < CHUNKS);
	printf("RESULT %s %.2f\n", unit, (double)((int64_t)median(v, n) - (int64_t)empty) / rounds);
	printf("CHUNKS %d of %d rounds, %lu without a round\n", n, rounds, (unsigned long)empty);
}

int main(int argc, char **argv)
{
	if (getenv("SECS"))
		secs = atof(getenv("SECS"));
	if (argc > 1 && !strcmp(argv[1], "rel")) {
		relative = 1;
		argv++;
		argc--;
	}
	if (argc < 2) {
		fprintf(stderr, "usage: dcachecase [rel] CASE...\n");
		return 1;
	}
	setup();
	if (!strcmp(argv[1], "walk") && argc == 3)
		bench_walk(atoi(argv[2]), 0);
	else if (!strcmp(argv[1], "walk") && argc == 4 && !strcmp(argv[3], "own"))
		bench_walk(atoi(argv[2]), 1);
	else if (!strcmp(argv[1], "many") && argc == 5)
		bench_many(argv[2], atoi(argv[3]), !strcmp(argv[4], "own"));
	else if (!strcmp(argv[1], "insns") && argc == 3)
		bench_insns(pick(argv[2]), PERF_COUNT_HW_INSTRUCTIONS, "insns_per_op");
	else if (!strcmp(argv[1], "cycles") && argc == 3)
		bench_insns(pick(argv[2]), PERF_COUNT_HW_CPU_CYCLES, "cycles_per_op");
	else if (!strcmp(argv[1], "misses") && argc == 3)
		bench_insns(pick(argv[2]), PERF_COUNT_HW_BRANCH_MISSES, "misses_per_op");
	else if (!strcmp(argv[1], "l1i") && argc == 3)
		bench_insns(pick(argv[2]), HW_CACHE(PERF_COUNT_HW_CACHE_L1I), "l1i_per_op");
	else if (!strcmp(argv[1], "itlb") && argc == 3)
		bench_insns(pick(argv[2]), HW_CACHE(PERF_COUNT_HW_CACHE_ITLB), "itlb_per_op");
	else if (!strcmp(argv[1], "front") && argc == 3)
		bench_insns(pick(argv[2]), PERF_COUNT_HW_STALLED_CYCLES_FRONTEND, "front_per_op");
	else if (argc == 2)
		bench_one(pick(argv[1]));
	else {
		fprintf(stderr, "dcachecase: bad arguments\n");
		return 1;
	}
	return 0;
}
