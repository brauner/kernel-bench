// SPDX-License-Identifier: GPL-2.0
/*
 * feed - times a program that reads or writes a pipe
 *
 *   feed lines|bytes SIZE PIECE COMMAND ARG...
 *	SIZE bytes go from memory through a pipe to the standard input of
 *	COMMAND, PIECE bytes per write(). lines: text in lines of 20 to 100
 *	characters, all of it made before. bytes: the same PIECE bytes again and
 *	again.
 *   feed drain SIZE COMMAND ARG...
 *	COMMAND writes SIZE bytes into a pipe, read() of 128 KiB into one
 *	buffer takes them out.
 *   feed run SIZE COMMAND ARG...
 *	No pipe from here or to here. SIZE is what COMMAND moves.
 *   feed write SIZE PIECE
 *	SIZE bytes from memory to the standard output, for a COMMAND that
 *	somebody else starts. Nothing is timed.
 *
 * The standard output of COMMAND goes to /dev/null or to the file OUT, which is
 * new in every run and has to have SIZE bytes at the end.
 *
 * The first run isn't timed (WARM=0: it is). Then COMMAND runs again and again
 * for 2 * SECS seconds, at least RUNS times (3). Prints the median time from
 * right before COMMAND starts until it has ended:
 *   RESULT us_per_MiB VALUE	or, with UNIT=s,
 *   RESULT s_per_run VALUE
 * and what the two sides cost, from getrusage(), so with nothing attached to
 * them: the CPU time in the kernel and outside of it and how often they gave
 * up the CPU by themselves, summed over the timed runs, per MiB:
 *   ALSO SIDE_system_us_per_MiB, SIDE_user_us_per_MiB, SIDE_sleeps_per_MiB
 * SIDE is "writer" or "reader" for this program, by what it does with the
 * pipe, and the other one for COMMAND with all that it waited for ("command"
 * without a pipe). A task that spins for a lock is in its system time, one
 * that sleeps for it isn't.
 * ONCE=1: one run and nothing else, for slowpaths.sh. With REPORT=1 that one
 * run prints the same lines: a run with an instrument on it says what it was
 * like.
 */
#define _GNU_SOURCE
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DRAIN	(128 * 1024)

extern char **environ;

static enum { LINES, BYTES, DRAINED, RUN } mode;
static size_t size, piece;
static char *mem, **command;
static const char *outname;
/* Of all runs so far: [0] this program, [1] COMMAND. */
static struct cost {
	double user, sys;
	long sleeps;
} cost[2];

static double seconds(struct timeval tv)
{
	return tv.tv_sec + tv.tv_usec / 1e6;
}

static void add_cost(struct cost *c, const struct rusage *after, const struct rusage *before)
{
	c->user += seconds(after->ru_utime) - (before ? seconds(before->ru_utime) : 0);
	c->sys += seconds(after->ru_stime) - (before ? seconds(before->ru_stime) : 0);
	c->sleeps += after->ru_nvcsw - (before ? before->ru_nvcsw : 0);
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static size_t number(const char *s)
{
	char *end;
	unsigned long long v = strtoull(s, &end, 0);

	if (!v || *end)
		errx(1, "not a size: %s", s);
	return v;
}

static char *memory(size_t len)
{
	char *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);

	if (p == MAP_FAILED)
		err(1, "%zu bytes", len);
	return p;
}

/* The same text every time, on every machine. */
static void make_lines(char *p, size_t len)
{
	static const char chars[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 _";
	uint64_t x = 88172645463325252ull, bits = 0;
	size_t i, eol = 0;
	int left = 0;

	for (i = 0; i < len; i++) {
		if (left == 0) {
			x ^= x << 13;
			x ^= x >> 7;
			x ^= x << 17;
			bits = x;
			left = 10;
		}
		if (i == eol) {
			if (i)
				p[i - 1] = '\n';
			eol += 21 + x % 81;
		}
		p[i] = chars[bits & 63];
		bits >>= 6;
		left--;
	}
	p[len - 1] = '\n';
}

static pid_t start(int in, int out)
{
	posix_spawn_file_actions_t fa;
	posix_spawnattr_t attr;
	sigset_t set;
	pid_t pid;
	int ret;

	posix_spawn_file_actions_init(&fa);
	if (in >= 0)
		posix_spawn_file_actions_adddup2(&fa, in, 0);
	else
		posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
	if (out >= 0)
		posix_spawn_file_actions_adddup2(&fa, out, 1);
	else
		posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
	/* We ignore SIGPIPE, the program is to have it as usual. */
	posix_spawnattr_init(&attr);
	sigemptyset(&set);
	sigaddset(&set, SIGPIPE);
	posix_spawnattr_setsigdefault(&attr, &set);
	posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF);
	ret = posix_spawnp(&pid, command[0], &fa, &attr, command, environ);
	if (ret) {
		errno = ret;
		err(1, "%s", command[0]);
	}
	posix_spawn_file_actions_destroy(&fa);
	posix_spawnattr_destroy(&attr);
	return pid;
}

static void write_all(int fd)
{
	size_t done;
	ssize_t n;

	for (done = 0; done < size; done += n) {
		n = write(fd, mode == LINES ? mem + done : mem, size - done < piece ? size - done : piece);
		if (n <= 0)
			err(1, "write after %zu bytes", done);
	}
}

static double run(void)
{
	int p[2], out = -1, status;
	struct rusage self0, self1, child;
	struct stat st;
	size_t done = 0;
	ssize_t n;
	double t;
	pid_t pid;

	if (mode != RUN && pipe2(p, O_CLOEXEC))
		err(1, "pipe2");
	if (outname) {
		unlink(outname);
		out = open(outname, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
		if (out < 0)
			err(1, "%s", outname);
	}
	getrusage(RUSAGE_SELF, &self0);
	t = now();
	switch (mode) {
	case LINES:
	case BYTES:
		pid = start(p[0], out);
		close(p[0]);
		write_all(p[1]);
		close(p[1]);
		break;
	case DRAINED:
		pid = start(-1, p[1]);
		close(p[1]);
		while ((n = read(p[0], mem, DRAIN)) > 0)
			done += n;
		if (n < 0 || done != size)
			errx(1, "%zu bytes instead of %zu from %s", done, size, command[0]);
		close(p[0]);
		break;
	default:
		pid = start(-1, out);
	}
	if (wait4(pid, &status, 0, &child) != pid || status)
		errx(1, "%s: status %#x", command[0], status);
	t = now() - t;
	getrusage(RUSAGE_SELF, &self1);
	add_cost(&cost[0], &self1, &self0);
	add_cost(&cost[1], &child, NULL);
	if (outname) {
		if (fstat(out, &st) || (size_t)st.st_size != size)
			errx(1, "%s has %lld bytes instead of %zu", outname, (long long)st.st_size, size);
		close(out);
		unlink(outname);
	}
	return t;
}

static int by_time(const void *a, const void *b)
{
	double x = *(const double *)a, y = *(const double *)b;

	return (x > y) - (x < y);
}

static long env(const char *name, long otherwise)
{
	const char *v = getenv(name);

	return v && *v ? atol(v) : otherwise;
}

int main(int argc, char **argv)
{
	static const char * const modes[] = { "lines", "bytes", "drain", "run", "write" };
	const char *unit = getenv("UNIT"), *secs = getenv("SECS");
	static const char * const sides[][2] = { { "writer", "reader" }, { "writer", "reader" }, { "reader", "writer" }, { NULL, "command" } };
	static double t[1000];
	double end, median, mib;
	int m, n = 0, i;

	for (m = 0; m < 5 && (argc < 2 || strcmp(argv[1], modes[m])); m++)
		;
	if (m == 5 || argc < (m == 2 || m == 3 || m == 4 ? 4 : 5)) {
		fprintf(stderr, "usage: feed lines|bytes SIZE PIECE COMMAND... | drain|run SIZE COMMAND... | write SIZE PIECE\n");
		return 1;
	}
	size = number(argv[2]);
	if (m == 2 || m == 3) {
		mode = m == 2 ? DRAINED : RUN;
		command = argv + 3;
		mem = memory(DRAIN);
	} else {
		mode = m == 0 ? LINES : BYTES;
		command = argv + 4;
		piece = number(argv[3]);
		mem = memory(m == 0 ? size : piece);
		make_lines(mem, m == 0 ? size : piece);
	}
	if (m == 4) {
		write_all(1);
		return 0;
	}
	signal(SIGPIPE, SIG_IGN);
	outname = getenv("OUT");
	if (outname && !*outname)
		outname = NULL;

	if (env("ONCE", 0)) {
		t[n++] = run();
		if (!env("REPORT", 0))
			return 0;
	} else {
		if (env("WARM", 1))
			run();
		memset(cost, 0, sizeof(cost));
		end = now() + 2 * (secs && *secs ? atof(secs) : 1);
		do {
			t[n++] = run();
		} while (n < 1000 && (n < env("RUNS", 3) || now() < end));
	}
	qsort(t, n, sizeof(t[0]), by_time);
	median = (t[(n - 1) / 2] + t[n / 2]) / 2;
	if (unit && !strcmp(unit, "s"))
		printf("RESULT s_per_run %.4f\n", median);
	else
		printf("RESULT us_per_MiB %.4f\n", median * 1e6 / (size / 1048576.0));
	mib = (double)n * size / 1048576;
	for (i = 0; i < 2; i++)
		if (sides[mode][i])
			printf("ALSO %s_system_us_per_MiB %.3f\nALSO %s_user_us_per_MiB %.3f\nALSO %s_sleeps_per_MiB %.3f\n",
			       sides[mode][i], cost[i].sys * 1e6 / mib, sides[mode][i], cost[i].user * 1e6 / mib,
			       sides[mode][i], cost[i].sleeps / mib);
	printf("STAT runs %d fastest %.4f slowest %.4f s\n", n, t[0], t[n - 1]);
	return 0;
}
