/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Shared helpers of the umount-bench programs: the new mount API for
 * toolchains whose headers predate it, a millisecond clock and the small
 * things every mode does (write a proc file, become root in a user
 * namespace, find the kernel tag for the records).
 */
#ifndef UMOUNT_BENCH_COMMON_H
#define UMOUNT_BENCH_COMMON_H

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_open_tree
#define __NR_open_tree 428
#endif
#ifndef __NR_move_mount
#define __NR_move_mount 429
#endif
#ifndef __NR_fsopen
#define __NR_fsopen 430
#endif
#ifndef __NR_fsconfig
#define __NR_fsconfig 431
#endif
#ifndef __NR_fsmount
#define __NR_fsmount 432
#endif
#ifndef OPEN_TREE_CLONE
#define OPEN_TREE_CLONE 1
#endif
#ifndef AT_RECURSIVE
#define AT_RECURSIVE 0x8000
#endif
#ifndef MOVE_MOUNT_F_EMPTY_PATH
#define MOVE_MOUNT_F_EMPTY_PATH 4
#endif
#ifndef FSCONFIG_CMD_CREATE
#define FSCONFIG_CMD_CREATE 6
#endif

/* the number of mounts a tree of KIDS children has below its root */
#define KIDS 16

static inline int sys_open_tree(int dfd, const char *path, unsigned int flags)
{
	return syscall(__NR_open_tree, dfd, path, flags);
}

static inline int sys_move_mount(int from_dfd, const char *from,
				 int to_dfd, const char *to, unsigned int flags)
{
	return syscall(__NR_move_mount, from_dfd, from, to_dfd, to, flags);
}

static inline int sys_fsopen(const char *fs, unsigned int flags)
{
	return syscall(__NR_fsopen, fs, flags);
}

static inline int sys_fsconfig(int fd, unsigned int cmd, const char *key,
			       const void *value, int aux)
{
	return syscall(__NR_fsconfig, fd, cmd, key, value, aux);
}

static inline int sys_fsmount(int fd, unsigned int flags, unsigned int attr)
{
	return syscall(__NR_fsmount, fd, flags, attr);
}

/* a detached copy of the tree at @path */
static inline int clone_tree(const char *path)
{
	return sys_open_tree(AT_FDCWD, path,
			     OPEN_TREE_CLONE | AT_RECURSIVE | O_CLOEXEC);
}

/* CLOCK_MONOTONIC in milliseconds */
static inline double now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static inline int write_file(const char *path, const char *s)
{
	ssize_t len = strlen(s);
	int fd, err;

	fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	if (write(fd, s, len) != len) {
		err = errno;
		close(fd);
		errno = err;
		return -1;
	}
	close(fd);
	return 0;
}

/* map the caller to root in the user namespace it just unshared */
static inline int map_root(void)
{
	if (write_file("/proc/self/setgroups", "deny") ||
	    write_file("/proc/self/uid_map", "0 0 1") ||
	    write_file("/proc/self/gid_map", "0 0 1"))
		return -1;
	return 0;
}

/* a fresh tmpfs, mounted at @name below the tree @tfd */
static inline int add_tmpfs_below(int tfd, const char *name)
{
	int fsfd, mfd, ret;

	fsfd = sys_fsopen("tmpfs", 0);
	if (fsfd < 0)
		return -1;
	ret = sys_fsconfig(fsfd, FSCONFIG_CMD_CREATE, NULL, NULL, 0);
	if (ret) {
		close(fsfd);
		return -1;
	}
	mfd = sys_fsmount(fsfd, 0, 0);
	close(fsfd);
	if (mfd < 0)
		return -1;
	ret = sys_move_mount(mfd, "", tfd, name, MOVE_MOUNT_F_EMPTY_PATH);
	close(mfd);
	return ret;
}

/*
 * The kernel under test, the k= field of every record: -k on the command
 * line, else $BENCH_TAG (the VM init exports it from the kernel command line).
 */
static inline const char *default_tag(void)
{
	const char *tag = getenv("BENCH_TAG");

	return tag && *tag ? tag : "?";
}

/* records must not be duplicated by a fork() of a buffered stdout */
static inline void line_buffered_stdout(void)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
}

#endif
