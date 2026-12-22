// SPDX-License-Identifier: GPL-2.0
/*
 * tdbench: mount teardown throughput.
 *
 * W worker processes, pinned to CPUs 0..W-1, repeat one operation that
 * creates and tears down mounts until the run ends; the parent reports the
 * completed operations per second over the measured window.
 *
 *   tdbench -m MODE [-w WORKERS] [-d SECONDS] [-W WARMUP] [-k TAG] [-P]
 *   tdbench -l
 *
 * One record per run:
 *
 *   TD k=TAG m=MODE w=W ops=N secs=S kops=K usop=U allops=A errors=E wexit=X
 *
 * ops, secs, kops and usop cover the measured window; allops counts every
 * operation of the run (for per-operation figures from the function
 * profiler, which sees the warm-up as well); errors are failed operations
 * and wexit the workers that did not exit cleanly.
 *
 * The modes expect the layout that vm/lib.sh sets up:
 *
 *   /ds/flat   tmpfs with KIDS tmpfs children
 *   /ds/chain  tmpfs with KIDS tmpfs mounts nested in each other
 *   /ds/one    a single tmpfs
 *   /mu/wN     a directory per worker (mountumount)
 *   /lt/wN     a directory per worker (lazytree)
 *   /new       an empty directory (detachlocked)
 */
#include "common.h"

#include <stdatomic.h>
#include <stdint.h>
#include <sys/mman.h>

#define MAX_WORKERS 1024

struct worker {
	int idx;
	char dir[64];
};

struct mode {
	const char *name;
	int (*setup)(struct worker *w);
	int (*op)(struct worker *w);
	const char *desc;
};

struct slot {
	_Alignas(64) _Atomic uint64_t count;
	_Atomic uint64_t errors;
};

struct shared {
	_Atomic int go;
	_Atomic int stop;
	struct slot s[];
};

static struct shared *sh;
static int pin_workers = 1;

static void pin(int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	sched_setaffinity(0, sizeof(set), &set);
}

/* copy the namespace, the previous copy dies: put_mnt_ns(), nothing locked */
static int op_nsdeath(struct worker *w)
{
	(void)w;
	return unshare(CLONE_NEWNS);
}

/* the same from inside a user namespace: every copied child is MNT_LOCKED */
static int setup_userns(struct worker *w)
{
	(void)w;
	return unshare(CLONE_NEWUSER | CLONE_NEWNS);
}

/* open_tree(OPEN_TREE_CLONE | AT_RECURSIVE) + close: dissolve_on_fput() */
static int dissolve(const char *src)
{
	int fd = clone_tree(src);

	if (fd < 0)
		return -1;
	close(fd);
	return 0;
}

static int op_dissolve_flat(struct worker *w)
{
	(void)w;
	return dissolve("/ds/flat");
}

static int op_dissolve_chain(struct worker *w)
{
	(void)w;
	return dissolve("/ds/chain");
}

static int op_dissolve_one(struct worker *w)
{
	(void)w;
	return dissolve("/ds/one");
}

/* the same while a path reference still holds the copy's root */
static int dissolve_held(const char *src)
{
	int fd = clone_tree(src), hold;

	if (fd < 0)
		return -1;
	hold = openat(fd, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
	close(fd);
	if (hold < 0)
		return -1;
	close(hold);
	return 0;
}

static int op_dissolve_held(struct worker *w)
{
	(void)w;
	return dissolve_held("/ds/flat");
}

static int op_dissolve_chain_held(struct worker *w)
{
	(void)w;
	return dissolve_held("/ds/chain");
}

static int setup_dir(struct worker *w, const char *base)
{
	snprintf(w->dir, sizeof(w->dir), "%s/w%d", base, w->idx);
	return mkdir(w->dir, 0755) && errno != EEXIST ? -1 : 0;
}

static int setup_mu(struct worker *w)
{
	return setup_dir(w, "/mu");
}

static int setup_lt(struct worker *w)
{
	return setup_dir(w, "/lt");
}

/* mount a tmpfs and umount it again */
static int op_mountumount(struct worker *w)
{
	if (mount("t", w->dir, "tmpfs", 0, NULL))
		return -1;
	return umount2(w->dir, 0);
}

/* a tmpfs with KIDS tmpfs children, then umount2(MNT_DETACH) of the parent */
static int op_lazytree(struct worker *w)
{
	char p[128];

	if (mount("t", w->dir, "tmpfs", 0, NULL))
		return -1;
	for (int j = 0; j < KIDS; j++) {
		snprintf(p, sizeof(p), "%s/c%d", w->dir, j);
		if ((mkdir(p, 0755) && errno != EEXIST) ||
		    mount("t", p, "tmpfs", 0, NULL))
			return -1;
	}
	return umount2(w->dir, MNT_DETACH);
}

/*
 * A child unshares user and mount namespace (every copied mount below the
 * root is MNT_LOCKED), pivots into a fresh tmpfs and detaches the old root:
 * the locked children die while the caller's path reference holds the root.
 */
static int detach_child(void)
{
	if (unshare(CLONE_NEWUSER | CLONE_NEWNS))
		return 10;
	if (map_root())
		return 11;
	if (mount("t", "/new", "tmpfs", 0, NULL))
		return 12;
	if (mkdir("/new/old", 0755))
		return 13;
	if (syscall(SYS_pivot_root, "/new", "/new/old"))
		return 14;
	if (chdir("/"))
		return 15;
	if (umount2("/old", MNT_DETACH))
		return 16;
	return 0;
}

static int op_detachlocked(struct worker *w)
{
	pid_t pid = fork();
	int st;

	(void)w;
	if (pid < 0)
		return -1;
	if (!pid)
		_exit(detach_child());
	if (waitpid(pid, &st, 0) != pid)
		return -1;
	return WIFEXITED(st) && !WEXITSTATUS(st) ? 0 : -1;
}

static const struct mode modes[] = {
	{ "nsdeath", NULL, op_nsdeath,
	  "unshare(CLONE_NEWNS): copy the namespace, the previous copy dies" },
	{ "nsuserns", setup_userns, op_nsdeath,
	  "the same inside a user namespace, every copied child MNT_LOCKED" },
	{ "dissolveflat", NULL, op_dissolve_flat,
	  "clone /ds/flat (tmpfs + 16 children) and close it: dissolve_on_fput()" },
	{ "dissolvechain", NULL, op_dissolve_chain,
	  "the same for /ds/chain (16 mounts nested in each other)" },
	{ "dissolveone", NULL, op_dissolve_one,
	  "the same for /ds/one (a single mount)" },
	{ "dissolveheld", NULL, op_dissolve_held,
	  "dissolve /ds/flat while an O_PATH fd still holds the copy's root" },
	{ "dissolvechainheld", NULL, op_dissolve_chain_held,
	  "the same for /ds/chain" },
	{ "mountumount", setup_mu, op_mountumount,
	  "mount a tmpfs on /mu/wN and umount2() it" },
	{ "lazytree", setup_lt, op_lazytree,
	  "tmpfs on /lt/wN with 16 tmpfs children, umount2(MNT_DETACH)" },
	{ "detachlocked", NULL, op_detachlocked,
	  "child: unshare(NEWUSER|NEWNS), pivot_root, lazy detach of the old root" },
};

static const struct mode *find_mode(const char *name)
{
	for (size_t i = 0; i < sizeof(modes) / sizeof(modes[0]); i++)
		if (!strcmp(modes[i].name, name))
			return &modes[i];
	return NULL;
}

static void list_modes(void)
{
	for (size_t i = 0; i < sizeof(modes) / sizeof(modes[0]); i++)
		printf("%-18s %s\n", modes[i].name, modes[i].desc);
}

static void run_worker(int idx, const struct mode *m)
{
	struct slot *s = &sh->s[idx];
	struct worker w = { .idx = idx };
	uint64_t n = 0;

	if (pin_workers)
		pin(idx % sysconf(_SC_NPROCESSORS_ONLN));
	if (m->setup && m->setup(&w))
		_exit(3);
	while (!atomic_load(&sh->go))
		;
	while (!atomic_load_explicit(&sh->stop, memory_order_relaxed)) {
		if (m->op(&w))
			atomic_fetch_add(&s->errors, 1);
		atomic_store_explicit(&s->count, ++n, memory_order_relaxed);
	}
	_exit(0);
}

static uint64_t total(int workers)
{
	uint64_t t = 0;

	for (int i = 0; i < workers; i++)
		t += atomic_load(&sh->s[i].count);
	return t;
}

static void usage(FILE *out)
{
	fprintf(out, "usage: tdbench -m MODE [-w WORKERS] [-d SECONDS] [-W WARMUP] [-k TAG] [-P]\n"
		     "       tdbench -l\n"
		     "  -w  worker processes, one per CPU (default 1)\n"
		     "  -d  measured window in seconds (default 2)\n"
		     "  -W  warm-up before the window in seconds (default 0.3)\n"
		     "  -k  kernel tag for the record (default $BENCH_TAG)\n"
		     "  -P  do not pin the workers to CPUs\n"
		     "  -l  list the modes\n");
}

int main(int argc, char **argv)
{
	const char *tag = default_tag(), *name = NULL;
	const struct mode *m;
	double secs = 2, warm = 0.3, t0, t1;
	int workers = 1, opt, wexit = 0;
	uint64_t c0, c1, errors = 0;
	pid_t *pids;
	size_t size;

	line_buffered_stdout();
	while ((opt = getopt(argc, argv, "m:w:d:W:k:Plh")) != -1) {
		switch (opt) {
		case 'm': name = optarg; break;
		case 'w': workers = atoi(optarg); break;
		case 'd': secs = atof(optarg); break;
		case 'W': warm = atof(optarg); break;
		case 'k': tag = optarg; break;
		case 'P': pin_workers = 0; break;
		case 'l': list_modes(); return 0;
		case 'h': usage(stdout); return 0;
		default: usage(stderr); return 2;
		}
	}
	if (!name || workers < 1 || workers > MAX_WORKERS || secs <= 0) {
		usage(stderr);
		return 2;
	}
	m = find_mode(name);
	if (!m) {
		fprintf(stderr, "tdbench: unknown mode %s\n", name);
		return 2;
	}

	size = sizeof(*sh) + workers * sizeof(struct slot);
	sh = mmap(NULL, size, PROT_READ | PROT_WRITE,
		  MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (sh == MAP_FAILED) {
		perror("mmap");
		return 1;
	}
	memset(sh, 0, size);
	pids = calloc(workers, sizeof(*pids));
	if (!pids)
		return 1;

	for (int i = 0; i < workers; i++) {
		pids[i] = fork();
		if (pids[i] < 0) {
			perror("fork");
			return 1;
		}
		if (!pids[i])
			run_worker(i, m);
	}
	atomic_store(&sh->go, 1);
	usleep(warm * 1e6);
	c0 = total(workers);
	t0 = now_ms();
	usleep(secs * 1e6);
	c1 = total(workers);
	t1 = now_ms();
	atomic_store(&sh->stop, 1);
	for (int i = 0; i < workers; i++) {
		int st;

		waitpid(pids[i], &st, 0);
		if (!WIFEXITED(st) || WEXITSTATUS(st))
			wexit++;
		errors += atomic_load(&sh->s[i].errors);
	}
	printf("TD k=%s m=%s w=%d ops=%lu secs=%.3f kops=%.3f usop=%.2f allops=%lu errors=%lu wexit=%d\n",
	       tag, m->name, workers, (unsigned long)(c1 - c0), (t1 - t0) / 1e3,
	       (c1 - c0) / (t1 - t0), workers * (t1 - t0) * 1e3 / (double)(c1 - c0),
	       (unsigned long)total(workers), (unsigned long)errors, wexit);
	return wexit ? 1 : 0;
}
