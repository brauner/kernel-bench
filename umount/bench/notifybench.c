// SPDX-License-Identifier: GPL-2.0
/*
 * Microbenchmark for fanotify mount notifications (FAN_REPORT_MNT).
 *
 * Run as: unshare -Urm ./bench [-n N] [-g GROUPS] [-p] [-s] [-w] [-M] [-L]
 *
 *  -n N   number of bind mounts (flat mode) or 2^N mounts (prop mode)
 *  -g G   number of fanotify groups watching the mount namespace (0 = none)
 *  -p     propagation doubling mode: k self-binds on a shared mount
 *  -s     statmount(STATMOUNT_MNT_BASIC) every attached mount id while draining
 *  -w     concurrent consumer thread blocked in epoll_wait() (realistic wakeups)
 *  -M     also time one read of /proc/self/mountinfo while N mounts exist
 *  -L     also time listmount(LSMT_ROOT) + statmount of every mount
 *  -r R   repeat the whole mount+umount cycle R times (for perf sampling)
 *  -H T   hot path: T threads pinned to cpus 0..T-1 stat() their own file on
 *         one shared tmpfs mount for -S secs, then exit (no mount tree)
 *  -S S   seconds for -H (default 3)
 *
 * Output is one "REC key=value ..." line per measurement.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <linux/mount.h>
#include <sys/mount.h>
#include <sys/epoll.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/fanotify.h>

#ifndef __NR_statmount
#define __NR_statmount 457
#endif
#ifndef __NR_listmount
#define __NR_listmount 458
#endif

#define MAX_GROUPS 128
#define BUFSZ (1 << 20)

static double now_us(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

static void die(const char *what)
{
	perror(what);
	exit(1);
}

static int sm(uint64_t id, struct statmount *buf, size_t sz)
{
	struct mnt_id_req req = {
		.size = MNT_ID_REQ_SIZE_VER0,
		.mnt_id = id,
		.param = STATMOUNT_MNT_BASIC,
	};

	return syscall(__NR_statmount, &req, buf, sz, 0);
}

static ssize_t lm(uint64_t *ids, size_t n)
{
	struct mnt_id_req req = {
		.size = MNT_ID_REQ_SIZE_VER0,
		.mnt_id = LSMT_ROOT,
	};

	return syscall(__NR_listmount, &req, ids, n, 0);
}


static long meminfo_kb(const char *key)
{
	FILE *f = fopen("/proc/meminfo", "r");
	char line[256];
	long v = -1;

	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f)) {
		if (!strncmp(line, key, strlen(key))) {
			sscanf(line + strlen(key), " %ld", &v);
			break;
		}
	}
	fclose(f);
	return v;
}

struct drain {
	unsigned long events, attach, detach, move, overflow, sm_ok, sm_err;
	double us;
};

static int do_statmount;

static void parse_events(char *buf, ssize_t len, struct drain *d)
{
	struct fanotify_event_metadata *m;
	static __thread char smbuf[4096];

	for (m = (void *)buf; FAN_EVENT_OK(m, len); m = FAN_EVENT_NEXT(m, len)) {
		struct fanotify_event_info_mnt *mi = (void *)(m + 1);

		d->events++;
		if (m->mask & FAN_Q_OVERFLOW) {
			d->overflow++;
			continue;
		}
		if ((m->mask & (FAN_MNT_ATTACH | FAN_MNT_DETACH)) ==
		    (FAN_MNT_ATTACH | FAN_MNT_DETACH))
			d->move++;
		else if (m->mask & FAN_MNT_ATTACH)
			d->attach++;
		else if (m->mask & FAN_MNT_DETACH)
			d->detach++;
		if (do_statmount && (m->mask & FAN_MNT_ATTACH)) {
			if (sm(mi->mnt_id, (void *)smbuf, sizeof(smbuf)) == 0)
				d->sm_ok++;
			else
				d->sm_err++;
		}
	}
}

/* Drain one group synchronously (non-blocking fd) */
static void drain(int fd, struct drain *d, char *buf)
{
	double t0 = now_us();

	for (;;) {
		ssize_t len = read(fd, buf, BUFSZ);

		if (len < 0) {
			if (errno == EAGAIN)
				break;
			die("read");
		}
		if (len == 0)
			break;
		parse_events(buf, len, d);
	}
	d->us += now_us() - t0;
}

/* Concurrent consumer: epoll on all group fds, drains as events arrive. */
struct consumer {
	int epfd;
	int nfds;
	int fds[MAX_GROUPS];
	volatile int stop;
	struct drain d;
	double busy_us;	/* time spent in read()+parse */
	unsigned long wakeups;
	pthread_t thr;
};

static void *consumer_fn(void *arg)
{
	struct consumer *c = arg;
	char *buf = malloc(BUFSZ);
	struct epoll_event ev[MAX_GROUPS];

	if (!buf)
		die("malloc");
	while (!c->stop) {
		int n = epoll_wait(c->epfd, ev, MAX_GROUPS, 100);
		double t0;

		if (n < 0) {
			if (errno == EINTR)
				continue;
			die("epoll_wait");
		}
		if (!n)
			continue;
		c->wakeups++;
		t0 = now_us();
		for (int i = 0; i < n; i++) {
			for (;;) {
				ssize_t len = read(ev[i].data.fd, buf, BUFSZ);

				if (len < 0) {
					if (errno == EAGAIN)
						break;
					die("read");
				}
				if (!len)
					break;
				parse_events(buf, len, &c->d);
			}
		}
		c->busy_us += now_us() - t0;
	}
	/* final sweep */
	for (int i = 0; i < c->nfds; i++) {
		for (;;) {
			ssize_t len = read(c->fds[i], buf, BUFSZ);

			if (len <= 0)
				break;
			parse_events(buf, len, &c->d);
		}
	}
	free(buf);
	return NULL;
}

static void drain_all(int *fds, int ngroups, char *buf, const char *tag,
		      unsigned long expect)
{
	for (int g = 0; g < ngroups; g++) {
		struct drain d = {};

		drain(fds[g], &d, buf);
		printf("REC phase=drain tag=%s group=%d events=%lu attach=%lu detach=%lu move=%lu overflow=%lu sm_ok=%lu sm_err=%lu us=%.1f per_event_ns=%.1f expect=%lu\n",
		       tag, g, d.events, d.attach, d.detach, d.move, d.overflow,
		       d.sm_ok, d.sm_err, d.us,
		       d.events ? d.us * 1000.0 / d.events : 0.0, expect);
	}
}

static void time_mountinfo(const char *tag)
{
	char *buf = malloc(BUFSZ);
	size_t total = 0;
	ssize_t r;
	int fd;
	double t0;
	unsigned long lines = 0;

	t0 = now_us();
	fd = open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		die("open mountinfo");
	while ((r = read(fd, buf, BUFSZ)) > 0) {
		for (ssize_t i = 0; i < r; i++)
			lines += buf[i] == '\n';
		total += r;
	}
	close(fd);
	printf("REC phase=mountinfo tag=%s bytes=%zu lines=%lu us=%.1f per_line_ns=%.1f\n",
	       tag, total, lines, now_us() - t0,
	       lines ? (now_us() - t0) * 1000.0 / lines : 0.0);
	free(buf);
}

static void time_listmount(const char *tag)
{
	size_t cap = 1 << 18;
	uint64_t *ids = calloc(cap, sizeof(*ids));
	char smbuf[4096];
	ssize_t n;
	double t0, t1;
	unsigned long ok = 0;

	t0 = now_us();
	n = lm(ids, cap);
	t1 = now_us();
	if (n < 0)
		die("listmount");
	for (ssize_t i = 0; i < n; i++)
		if (sm(ids[i], (void *)smbuf, sizeof(smbuf)) == 0)
			ok++;
	printf("REC phase=listmount tag=%s mounts=%zd list_us=%.1f statmount_all_us=%.1f per_mount_ns=%.1f sm_ok=%lu\n",
	       tag, n, t1 - t0, now_us() - t1,
	       n ? (now_us() - t1) * 1000.0 / n : 0.0, ok);
	free(ids);
}

/* -H: every thread stats its own file, the mount is the only shared object */
struct hot {
	int cpu;
	char path[PATH_MAX];
	double secs;
	unsigned long ops;
	pthread_t thr;
};

static void *hot_fn(void *arg)
{
	struct hot *h = arg;
	cpu_set_t set;
	struct stat st;
	double end;

	CPU_ZERO(&set);
	CPU_SET(h->cpu, &set);
	pthread_setaffinity_np(pthread_self(), sizeof(set), &set);
	end = now_us() + h->secs * 1e6;
	while (now_us() < end) {
		for (int i = 0; i < 256; i++)
			if (stat(h->path, &st))
				die("stat");
		h->ops += 256;
	}
	return NULL;
}

static void run_hot(const char *base, int threads, double secs)
{
	struct hot *h = calloc(threads, sizeof(*h));
	unsigned long ops = 0;
	double t0, t1;
	int fd;

	if (!h)
		die("calloc");
	for (int i = 0; i < threads; i++) {
		h[i].cpu = i;
		h[i].secs = secs;
		snprintf(h[i].path, sizeof(h[i].path), "%s/f%d", base, i);
		fd = open(h[i].path, O_CREAT | O_WRONLY | O_CLOEXEC, 0644);
		if (fd < 0)
			die("create");
		close(fd);
	}
	t0 = now_us();
	for (int i = 0; i < threads; i++)
		if (pthread_create(&h[i].thr, NULL, hot_fn, &h[i]))
			die("pthread_create");
	for (int i = 0; i < threads; i++) {
		pthread_join(h[i].thr, NULL);
		ops += h[i].ops;
	}
	t1 = now_us();
	printf("REC phase=hot threads=%d secs=%.1f ops=%lu per_op_ns=%.1f mops_per_sec=%.3f\n",
	       threads, (t1 - t0) / 1e6, ops, (t1 - t0) * 1000.0 * threads / ops,
	       ops / (t1 - t0));
	free(h);
}

int main(int argc, char **argv)
{
	int N = 1000, G = 1, prop = 0, concurrent = 0, want_mi = 0, want_lm = 0, reps = 1;
	int hot = 0;
	double hot_secs = 3.0;
	int fds[MAX_GROUPS], nsfd, opt;
	char base[] = "/tmp/mntbench.XXXXXX";
	char path[PATH_MAX], src[PATH_MAX];
	char *buf;
	double t0, t1;
	unsigned long nmounts;
	struct consumer cons = {};

	while ((opt = getopt(argc, argv, "n:g:pswMLr:H:S:")) != -1) {
		switch (opt) {
		case 'n': N = atoi(optarg); break;
		case 'g': G = atoi(optarg); break;
		case 'p': prop = 1; break;
		case 's': do_statmount = 1; break;
		case 'w': concurrent = 1; break;
		case 'M': want_mi = 1; break;
		case 'L': want_lm = 1; break;
		case 'r': reps = atoi(optarg); break;
		case 'H': hot = atoi(optarg); break;
		case 'S': hot_secs = atof(optarg); break;
		default:
			fprintf(stderr, "usage: %s [-n N] [-g G] [-p] [-s] [-w] [-M] [-L] [-r R] [-H T [-S secs]]\n", argv[0]);
			return 2;
		}
	}
	if (G > MAX_GROUPS)
		G = MAX_GROUPS;
	buf = malloc(BUFSZ);
	if (!buf)
		die("malloc");

	if (mount("none", "/", NULL, MS_REC | MS_PRIVATE, NULL))
		die("make / private");
	if (!mkdtemp(base))
		die("mkdtemp");
	if (hot) {
		if (mount("tmpfs", base, "tmpfs", 0, "size=64m"))
			die("mount tmpfs");
		run_hot(base, hot, hot_secs);
		umount2(base, MNT_DETACH);
		rmdir(base);
		return 0;
	}

	nsfd = open("/proc/self/ns/mnt", O_RDONLY | O_CLOEXEC);
	if (nsfd < 0)
		die("open ns");

	for (int g = 0; g < G; g++) {
		fds[g] = fanotify_init(FAN_REPORT_MNT | FAN_NONBLOCK | FAN_CLOEXEC, 0);
		if (fds[g] < 0)
			die("fanotify_init");
		if (fanotify_mark(fds[g], FAN_MARK_ADD | FAN_MARK_MNTNS,
				  FAN_MNT_ATTACH | FAN_MNT_DETACH, nsfd, NULL))
			die("fanotify_mark");
	}

	if (concurrent && G) {
		cons.epfd = epoll_create1(EPOLL_CLOEXEC);
		if (cons.epfd < 0)
			die("epoll_create1");
		cons.nfds = G;
		for (int g = 0; g < G; g++) {
			struct epoll_event ev = { .events = EPOLLIN, .data.fd = fds[g] };

			cons.fds[g] = fds[g];
			if (epoll_ctl(cons.epfd, EPOLL_CTL_ADD, fds[g], &ev))
				die("epoll_ctl");
		}
		if (pthread_create(&cons.thr, NULL, consumer_fn, &cons))
			die("pthread_create");
	}

for (int rep = 0; rep < reps; rep++) {
	if (mount("tmpfs", base, "tmpfs", 0, "size=256m"))
		die("mount tmpfs");
	snprintf(src, sizeof(src), "%s/src", base);
	if (mkdir(src, 0755))
		die("mkdir src");

	long pcpu0 = meminfo_kb("Percpu:");

	if (!prop) {
		/* flat: N separate mount(2) calls, one attach event each */
		for (int i = 0; i < N; i++) {
			snprintf(path, sizeof(path), "%s/d%06d", base, i);
			if (mkdir(path, 0755))
				die("mkdir");
		}
		t0 = now_us();
		for (int i = 0; i < N; i++) {
			snprintf(path, sizeof(path), "%s/d%06d", base, i);
			if (mount(src, path, NULL, MS_BIND, NULL))
				die("bind mount");
		}
		t1 = now_us();
		nmounts = N;
		printf("REC phase=mount mode=flat n=%d groups=%d us=%.1f per_mount_ns=%.1f\n",
		       N, G, t1 - t0, (t1 - t0) * 1000.0 / N);
	} else {
		/* propagation doubling: round k attaches 2^(k-1) mounts in one go */
		if (mount("", base, NULL, MS_SHARED, NULL))
			die("make shared");
		nmounts = 0;
		for (int k = 1; k <= N; k++) {
			t0 = now_us();
			if (mount(base, base, NULL, MS_BIND, NULL))
				die("self bind");
			t1 = now_us();
			nmounts += 1UL << (k - 1);
			printf("REC phase=mount mode=prop round=%d groups=%d attached=%lu us=%.1f per_mount_ns=%.1f\n",
			       k, G, 1UL << (k - 1), t1 - t0,
			       (t1 - t0) * 1000.0 / (1UL << (k - 1)));
		}
	}

	printf("REC phase=mem mounts=%lu percpu_kb_before=%ld percpu_kb_after=%ld per_mount_bytes=%.0f\n",
	       nmounts, pcpu0, meminfo_kb("Percpu:"),
	       nmounts ? (meminfo_kb("Percpu:") - pcpu0) * 1024.0 / nmounts : 0.0);
	if (want_mi)
		time_mountinfo("mounted");
	if (want_lm)
		time_listmount("mounted");

	if (!concurrent)
		drain_all(fds, G, buf, "after_mount", nmounts);

	unsigned long wk0 = cons.wakeups, ev0 = cons.d.events;
	double busy0 = cons.busy_us;

	if (concurrent && G)
		usleep(100000);	/* let the consumer settle after the mount phase */
	wk0 = cons.wakeups; ev0 = cons.d.events; busy0 = cons.busy_us;

	/* one umount2(MNT_DETACH) takes the whole subtree down in one hold */
	t0 = now_us();
	if (umount2(base, MNT_DETACH))
		die("umount2");
	t1 = now_us();
	printf("REC phase=umount mode=%s n=%lu groups=%d us=%.1f per_mount_ns=%.1f\n",
	       prop ? "prop" : "flat", nmounts + 1, G, t1 - t0,
	       (t1 - t0) * 1000.0 / (nmounts + 1));

	if (concurrent && G) {
		/* give the consumer a moment to pick everything up */
		usleep(200000);
		cons.stop = 1;
		pthread_join(cons.thr, NULL);
		printf("REC phase=consumer_umount groups=%d events=%lu wakeups=%lu busy_us=%.1f per_event_ns=%.1f\n",
		       G, cons.d.events - ev0, cons.wakeups - wk0, cons.busy_us - busy0,
		       cons.d.events - ev0 ? (cons.busy_us - busy0) * 1000.0 / (cons.d.events - ev0) : 0.0);
		printf("REC phase=consumer groups=%d events=%lu attach=%lu detach=%lu move=%lu overflow=%lu wakeups=%lu busy_us=%.1f per_event_ns=%.1f expect=%lu\n",
		       G, cons.d.events, cons.d.attach, cons.d.detach, cons.d.move,
		       cons.d.overflow, cons.wakeups, cons.busy_us,
		       cons.d.events ? cons.busy_us * 1000.0 / cons.d.events : 0.0,
		       (unsigned long)G * (2 * nmounts + 1));
	} else {
		drain_all(fds, G, buf, "after_umount", nmounts + 1);
	}
}
	rmdir(base);
	return 0;
}
