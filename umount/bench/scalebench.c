// SPDX-License-Identifier: GPL-2.0
/*
 * scalebench: mount and umount at N mounts, single threaded, every phase
 * timed on its own.
 *
 *   scalebench [-k TAG] MODE N [K]
 *   scalebench [-k TAG] time COMMAND...
 *
 * One record per timed phase:
 *
 *   SB k=TAG mode=MODE N=N K=K phase=PHASE ms=MS
 *
 * and "SB ... FAIL what: strerror" when a mode gives up.
 *
 *   bind N      tmpfs on /sb, N directories (create-mkdir) and N bind mounts
 *               of /src onto them (create-mount), then umount2("/sb",
 *               MNT_DETACH) (lazyumount; the task work that runs before the
 *               syscall returns is part of it)
 *   sbmount N   the same with a fresh tmpfs superblock per mount
 *   nsdeath N   a child unshares its mount namespace and builds /sb with N
 *               binds; the parent times the child's exit (nsexit): the whole
 *               namespace dies at once
 *   held N      /sb with N binds, open_tree(OPEN_TREE_CLONE | AT_RECURSIVE)
 *               of it (treecopy), an O_PATH fd on the copy's root, close the
 *               tree fd (dissolve: N mounts die below a root that is still
 *               held), close the O_PATH fd (release), umount2("/sb",
 *               MNT_DETACH) (lazyumount)
 *   detach N    child A unshares its mount namespace and makes N binds
 *               directly below /; child B unshares user and mount namespace
 *               (nscopy: every copied mount is MNT_LOCKED), pivots into a
 *               fresh tmpfs and umount2(MNT_DETACH)s the old root (detach:
 *               N locked children die while B's path reference holds the
 *               root); then A exits and its namespace dies unheld
 *   propns M K  M mount namespaces, each in a user namespace of its own and
 *               kept alive by an fd on /proc/PID/ns/mnt (namespaces), all
 *               receiving propagation from the shared /pr; a staged tree of
 *               K tmpfs children is moved onto /pr/mp (propmount: M*(K+1)
 *               propagated mounts, the K children locked in every
 *               namespace), umount2("/pr/mp", MNT_DETACH) (propumount), the
 *               namespace fds are closed (nsrelease)
 *   overlap I   the overlapping propagation trees of Andrei Vagin's 2016/17
 *               umount work: a shared tmpfs /mnt/1 with /mnt/1/1 bound onto
 *               itself I times (overlap-binds), /mnt/1 rbound onto /mnt/2
 *               (overlap-rbind: 2^(I+1)+1 mounts in all), umount2("/mnt/1",
 *               MNT_DETACH) (overlap-umount1) and umount2("/mnt/2",
 *               MNT_DETACH) (overlap-umount2); needs a private mount
 *               namespace (unshare -m)
 *   time CMD    run CMD and report its wall time (phase = CMD's argv[0])
 *
 * Every mode leaves the tree it built torn down.  The directories /src /sb
 * /pr /stage /mnt /new must exist (vm/lib.sh creates them).
 */
#include "common.h"

static const char *ktag = "?", *mode = "?";
static long nval, kval;

#define REPORT(phase, ms) \
	printf("SB k=%s mode=%s N=%ld K=%ld phase=%s ms=%.1f\n", \
	       ktag, mode, nval, kval, phase, ms)

static void die(const char *what)
{
	printf("SB k=%s mode=%s N=%ld K=%ld FAIL %s: %s\n",
	       ktag, mode, nval, kval, what, strerror(errno));
	exit(1);
}

/* N directories below @root and a mount on each: a bind of /src or a fresh tmpfs */
static void make_mounts(const char *root, long n, int fresh_sb)
{
	char p[128];
	double t0, t1, t2;

	t0 = now_ms();
	for (long i = 0; i < n; i++) {
		snprintf(p, sizeof(p), "%s/d%07ld", root, i);
		if (mkdir(p, 0755) && errno != EEXIST)
			die("mkdir");
	}
	t1 = now_ms();
	for (long i = 0; i < n; i++) {
		snprintf(p, sizeof(p), "%s/d%07ld", root, i);
		if (fresh_sb ? mount("t", p, "tmpfs", 0, "size=4k")
			     : mount("/src", p, NULL, MS_BIND, NULL))
			die("mount");
	}
	t2 = now_ms();
	REPORT("create-mkdir", t1 - t0);
	REPORT("create-mount", t2 - t1);
}

static void mount_sb(void)
{
	if (mount("t", "/sb", "tmpfs", 0, "size=16g"))
		die("tmpfs /sb");
}

static void mode_bind(long n, int fresh_sb)
{
	double t0;

	mount_sb();
	make_mounts("/sb", n, fresh_sb);
	t0 = now_ms();
	if (umount2("/sb", MNT_DETACH))
		die("umount2 /sb");
	REPORT("lazyumount", now_ms() - t0);
}

static void mode_nsdeath(long n)
{
	int ready[2], go[2], st;
	char c;
	pid_t pid;
	double t0;

	if (pipe(ready) || pipe(go))
		die("pipe");
	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid) {
		if (unshare(CLONE_NEWNS))
			die("unshare");
		mount_sb();
		make_mounts("/sb", n, 0);
		if (write(ready[1], "r", 1) != 1 || read(go[0], &c, 1) != 1)
			die("pipe");
		_exit(0);
	}
	if (read(ready[0], &c, 1) != 1)
		die("ready");
	t0 = now_ms();
	if (write(go[1], "g", 1) != 1)
		die("go");
	if (waitpid(pid, &st, 0) != pid)
		die("waitpid");
	REPORT("nsexit", now_ms() - t0);
	if (!WIFEXITED(st) || WEXITSTATUS(st))
		die("child status");
}

static void detach_locked_root(void)
{
	double t0;

	t0 = now_ms();
	if (unshare(CLONE_NEWUSER | CLONE_NEWNS))
		die("unshare B");
	REPORT("nscopy", now_ms() - t0);
	if (map_root())
		die("uid_map");
	if (mount("t", "/new", "tmpfs", 0, NULL))
		die("tmpfs /new");
	if (mkdir("/new/old", 0755))
		die("mkdir /new/old");
	if (syscall(SYS_pivot_root, "/new", "/new/old"))
		die("pivot_root");
	if (chdir("/"))
		die("chdir");
	t0 = now_ms();
	if (umount2("/old", MNT_DETACH))
		die("umount2 /old");
	REPORT("detach", now_ms() - t0);
}

static void mode_detach(long n)
{
	pid_t a, b;
	int st;

	a = fork();
	if (a < 0)
		die("fork A");
	if (!a) {
		if (unshare(CLONE_NEWNS))
			die("unshare A");
		if (mount("/", "/", NULL, MS_PRIVATE | MS_REC, NULL))
			die("make-rprivate");
		make_mounts("", n, 0);	/* N binds directly below / */
		if (mkdir("/new", 0755) && errno != EEXIST)
			die("mkdir /new");
		b = fork();
		if (b < 0)
			die("fork B");
		if (!b) {
			detach_locked_root();
			_exit(0);
		}
		if (waitpid(b, &st, 0) != b || !WIFEXITED(st) || WEXITSTATUS(st))
			die("B status");
		_exit(0);	/* A's namespace dies: the N binds again, unheld */
	}
	if (waitpid(a, &st, 0) != a || !WIFEXITED(st) || WEXITSTATUS(st))
		die("A status");
}

static void mode_held(long n)
{
	int fd, hold;
	double t0;

	mount_sb();
	make_mounts("/sb", n, 0);
	t0 = now_ms();
	fd = clone_tree("/sb");
	if (fd < 0)
		die("open_tree");
	REPORT("treecopy", now_ms() - t0);
	hold = openat(fd, ".", O_PATH | O_DIRECTORY | O_CLOEXEC);
	if (hold < 0)
		die("openat");
	t0 = now_ms();
	close(fd);
	REPORT("dissolve", now_ms() - t0);
	t0 = now_ms();
	close(hold);
	REPORT("release", now_ms() - t0);
	t0 = now_ms();
	if (umount2("/sb", MNT_DETACH))
		die("umount2 /sb");
	REPORT("lazyumount", now_ms() - t0);
}

/* a mount namespace in a user namespace of its own, kept alive by the returned fd */
static int make_namespace(void)
{
	int ready[2], go[2], st, fd;
	char c, p[64];
	pid_t pid;

	if (pipe(ready) || pipe(go))
		die("pipe");
	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid) {
		if (unshare(CLONE_NEWUSER | CLONE_NEWNS))
			die("unshare ns");
		if (write(ready[1], "r", 1) != 1 || read(go[0], &c, 1) != 1)
			die("pipe");
		_exit(0);
	}
	if (read(ready[0], &c, 1) != 1)
		die("ready");
	snprintf(p, sizeof(p), "/proc/%d/ns/mnt", pid);
	fd = open(p, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		die("open ns");
	if (write(go[1], "g", 1) != 1)
		die("go");
	waitpid(pid, &st, 0);
	close(ready[0]);
	close(ready[1]);
	close(go[0]);
	close(go[1]);
	return fd;
}

static void mode_propns(long m, long k)
{
	int *nsfd, fd;
	char p[128];
	double t0;

	nsfd = calloc(m, sizeof(int));
	if (!nsfd)
		die("calloc");
	if (mount("t", "/pr", "tmpfs", 0, NULL) ||
	    mount(NULL, "/pr", NULL, MS_SHARED, NULL))
		die("shared /pr");
	if (mkdir("/pr/mp", 0755))
		die("mkdir /pr/mp");
	/* the tree to propagate: a tmpfs with K children, staged detached */
	if (mount("t", "/stage", "tmpfs", 0, NULL))
		die("tmpfs /stage");
	for (long i = 0; i < k; i++) {
		snprintf(p, sizeof(p), "/stage/c%ld", i);
		if (mkdir(p, 0755) || mount("t", p, "tmpfs", 0, "size=4k"))
			die("stage child");
	}
	t0 = now_ms();
	for (long i = 0; i < m; i++)
		nsfd[i] = make_namespace();
	REPORT("namespaces", now_ms() - t0);
	fd = clone_tree("/stage");
	if (fd < 0)
		die("open_tree /stage");
	t0 = now_ms();
	if (sys_move_mount(fd, "", AT_FDCWD, "/pr/mp", MOVE_MOUNT_F_EMPTY_PATH))
		die("move_mount");
	REPORT("propmount", now_ms() - t0);
	close(fd);
	t0 = now_ms();
	if (umount2("/pr/mp", MNT_DETACH))
		die("umount2 /pr/mp");
	REPORT("propumount", now_ms() - t0);
	t0 = now_ms();
	for (long i = 0; i < m; i++)
		close(nsfd[i]);
	REPORT("nsrelease", now_ms() - t0);
	umount2("/stage", MNT_DETACH);
	umount2("/pr", MNT_DETACH);
	free(nsfd);
}

static void mode_overlap(long iter)
{
	double t0;

	if (mount("t", "/mnt", "tmpfs", 0, NULL))
		die("tmpfs /mnt");
	if ((mkdir("/mnt/1", 0755) && errno != EEXIST) ||
	    (mkdir("/mnt/2", 0755) && errno != EEXIST))
		die("mkdir");
	if (mount("t", "/mnt/1", "tmpfs", 0, NULL))
		die("tmpfs /mnt/1");
	if (mount(NULL, "/mnt/1", NULL, MS_SHARED, NULL))
		die("make-shared");
	if (mkdir("/mnt/1/1", 0755))
		die("mkdir 1/1");
	kval = (1L << (iter + 1)) + 1;
	t0 = now_ms();
	for (long i = 0; i < iter; i++)
		if (mount("/mnt/1/1", "/mnt/1/1", NULL, MS_BIND, NULL))
			die("bind");
	REPORT("overlap-binds", now_ms() - t0);
	t0 = now_ms();
	if (mount("/mnt/1", "/mnt/2", NULL, MS_BIND | MS_REC, NULL))
		die("rbind");
	REPORT("overlap-rbind", now_ms() - t0);
	t0 = now_ms();
	if (umount2("/mnt/1", MNT_DETACH))
		die("umount2 /mnt/1");
	REPORT("overlap-umount1", now_ms() - t0);
	t0 = now_ms();
	if (umount2("/mnt/2", MNT_DETACH))
		die("umount2 /mnt/2");
	REPORT("overlap-umount2", now_ms() - t0);
	umount2("/mnt", MNT_DETACH);
}

static void mode_time(char **argv)
{
	double t0 = now_ms();
	pid_t pid = fork();
	int st;

	if (pid < 0)
		die("fork");
	if (!pid) {
		execvp(argv[0], argv);
		_exit(127);
	}
	waitpid(pid, &st, 0);
	printf("SB k=%s mode=time N=0 K=0 phase=%s ms=%.1f rc=%d\n",
	       ktag, argv[0], now_ms() - t0, WEXITSTATUS(st));
}

static void usage(FILE *out)
{
	fprintf(out, "usage: scalebench [-k TAG] MODE N [K]\n"
		     "       scalebench [-k TAG] time COMMAND...\n"
		     "modes: bind sbmount nsdeath held detach propns overlap\n");
}

int main(int argc, char **argv)
{
	int opt;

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
	if (argc >= 2 && !strcmp(argv[0], "time")) {
		mode_time(argv + 1);
		return 0;
	}
	if (argc < 2) {
		usage(stderr);
		return 2;
	}
	mode = argv[0];
	nval = atol(argv[1]);
	kval = argc > 2 ? atol(argv[2]) : 0;
	if (!strcmp(mode, "bind"))
		mode_bind(nval, 0);
	else if (!strcmp(mode, "sbmount"))
		mode_bind(nval, 1);
	else if (!strcmp(mode, "nsdeath"))
		mode_nsdeath(nval);
	else if (!strcmp(mode, "detach"))
		mode_detach(nval);
	else if (!strcmp(mode, "held"))
		mode_held(nval);
	else if (!strcmp(mode, "propns"))
		mode_propns(nval, kval);
	else if (!strcmp(mode, "overlap"))
		mode_overlap(nval);
	else {
		usage(stderr);
		return 2;
	}
	return 0;
}
