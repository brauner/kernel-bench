// SPDX-License-Identifier: GPL-2.0
/*
 * pinbench: what a held root keeps pinned.
 *
 *   pinbench [-k TAG] clone N [SRC]         N detached copies of the tree at
 *                                           SRC (default /ds/flat), each root
 *                                           held by an O_PATH fd after its
 *                                           tree fd is closed
 *   pinbench [-k TAG] fresh N [KIDS] [SRC]  N detached copies of the single
 *                                           mount at SRC (default /ds/one)
 *                                           with KIDS (default 16) freshly
 *                                           created tmpfs mounts moved below
 *                                           each root before it is held
 *
 * Reports the slab and memory counters before, while the roots are held and
 * after they were released, and the microseconds per tree for both steps:
 *
 *   PIN k=TAG mode=MODE N=N phase=before|held|after mnt_cache=... shmem_inode=...
 *       dentry=... slab_kb=... sunreclaim_kb=... percpu_kb=... memfree_kb=...
 *   PIN k=TAG mode=MODE N=N phase=hold usop=U errors=E
 *   PIN k=TAG mode=MODE N=N phase=release usop=U
 *
 * A tree copy shares its superblocks with the original, so "clone" shows what
 * the mount objects alone pin; "fresh" adds a superblock and an inode per
 * child, which is what a container's private tmpfs mounts look like.
 */
#include "common.h"

#include <sys/resource.h>

static const char *ktag = "?", *mode = "?";
static long nval;

static long slab_objects(const char *name)
{
	FILE *f = fopen("/proc/slabinfo", "r");
	char line[512], nm[64];
	long active, n = -1;

	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f))
		if (sscanf(line, "%63s %ld", nm, &active) == 2 && !strcmp(nm, name)) {
			n = active;
			break;
		}
	fclose(f);
	return n;
}

static long meminfo_kb(const char *key)
{
	FILE *f = fopen("/proc/meminfo", "r");
	char line[256], k[64];
	size_t len = strlen(key);
	long x, v = -1;

	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f))
		if (sscanf(line, "%63s %ld", k, &x) == 2 &&
		    !strncmp(k, key, len) && k[len] == ':') {
			v = x;
			break;
		}
	fclose(f);
	return v;
}

static void report(const char *phase)
{
	printf("PIN k=%s mode=%s N=%ld phase=%s mnt_cache=%ld shmem_inode=%ld dentry=%ld "
	       "slab_kb=%ld sunreclaim_kb=%ld percpu_kb=%ld memfree_kb=%ld\n",
	       ktag, mode, nval, phase, slab_objects("mnt_cache"),
	       slab_objects("shmem_inode_cache"), slab_objects("dentry"),
	       meminfo_kb("Slab"), meminfo_kb("SUnreclaim"), meminfo_kb("Percpu"),
	       meminfo_kb("MemFree"));
}

/* a detached copy of @src with @kids fresh tmpfs mounts below it; returns the held root */
static int hold_tree(const char *src, int kids, int *errors)
{
	int fd, hold;
	char name[16];

	fd = clone_tree(src);
	if (fd < 0) {
		(*errors)++;
		return -1;
	}
	for (int j = 0; j < kids; j++) {
		snprintf(name, sizeof(name), "c%d", j);
		/* the copy shares its superblock with @src: the directory persists */
		if ((mkdirat(fd, name, 0755) && errno != EEXIST) ||
		    add_tmpfs_below(fd, name))
			(*errors)++;
	}
	hold = openat(fd, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
	if (hold < 0)
		(*errors)++;
	close(fd);	/* dissolve: the tree dies below the held root */
	return hold;
}

static void usage(FILE *out)
{
	fprintf(out, "usage: pinbench [-k TAG] clone N [SRC]\n"
		     "       pinbench [-k TAG] fresh N [KIDS] [SRC]\n");
}

int main(int argc, char **argv)
{
	struct rlimit rl = { 1 << 20, 1 << 20 };
	const char *src;
	int kids = 0, errors = 0, opt, *hold;
	double t0;

	line_buffered_stdout();
	ktag = default_tag();
	while ((opt = getopt(argc, argv, "+k:h")) != -1) {
		switch (opt) {
		case 'k': ktag = optarg; break;
		case 'h': usage(stdout); return 0;
		default: usage(stderr); return 2;
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 2) {
		usage(stderr);
		return 2;
	}
	mode = argv[0];
	nval = atol(argv[1]);
	if (!strcmp(mode, "clone")) {
		src = argc > 2 ? argv[2] : "/ds/flat";
	} else if (!strcmp(mode, "fresh")) {
		kids = argc > 2 ? atoi(argv[2]) : KIDS;
		src = argc > 3 ? argv[3] : "/ds/one";
	} else {
		usage(stderr);
		return 2;
	}
	if (nval < 1)
		return 2;
	hold = calloc(nval, sizeof(int));
	if (!hold)
		return 1;
	setrlimit(RLIMIT_NOFILE, &rl);

	report("before");
	t0 = now_ms();
	for (long i = 0; i < nval; i++)
		hold[i] = hold_tree(src, kids, &errors);
	printf("PIN k=%s mode=%s N=%ld phase=hold usop=%.2f errors=%d\n",
	       ktag, mode, nval, (now_ms() - t0) * 1e3 / nval, errors);
	sleep(3);	/* let the RCU callbacks and task work settle */
	report("held");
	t0 = now_ms();
	for (long i = 0; i < nval; i++)
		if (hold[i] >= 0)
			close(hold[i]);
	printf("PIN k=%s mode=%s N=%ld phase=release usop=%.2f\n",
	       ktag, mode, nval, (now_ms() - t0) * 1e3 / nval);
	sleep(3);
	report("after");
	free(hold);
	return 0;
}
