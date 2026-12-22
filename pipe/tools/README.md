# The programs of the kernel test robot

The cases of `group:lkp` and `group:lkp2` in `../cases.toml` run what Intel's
kernel test robot runs when it measures pipes and splice(), with the robot's
command lines, so that we see its regressions before it reports them. Its job
definitions are in lkp-tests, `upstream/master` at
8977f6e0ddcf9818ee607c135d578b020f758cb1 ("Fix: unixbench installation
failure", 2026-12-05).

`../lkp-tools.sh fetch DIR` gets the sources, `../lkp-tools.sh build DIR
OPT` builds them into `OPT/lkp`, and `../programs/lkp.sh` runs one case with
them. The robot always builds the newest commit of each program; these are
the commits that were the newest on 2026-12-17.

## What was built

| program | from | commit | its date |
|---|---|---|---|
| stress-ng | github.com/ColinIanKing/stress-ng | 3cfa5475e40e592da8daa817a728d08afe1ad7a5 | 2026-12-16 |
| netperf | github.com/HewlettPackard/netperf | afc51ff9764741da4ed6702651fba9d9c23f8557 | 2025-07-28 |
| lmbench | github.com/intel/lmbench (lmbench3) | 106eafd753226d10bfe5b542392bce44c06f3adb | 2026-11-20 |
| will-it-scale | github.com/antonblanchard/will-it-scale | 75f66e45697e6f5f49c33dd950c4e6b289198f8f | 2024-01-10 |
| unixbench | github.com/kdlucas/byte-unixbench | 357c27188a54d3963bc4372dc7bf5c545e89e0fd | 2026-11-23 |
| hackbench | Ubuntu 26.04's rt-tests package | 2.9-1ubuntu1 | |
| perf bench | the perf of each machine | | |

Beside them three packages of Ubuntu 26.04 are unpacked, not installed:
libhwloc-dev and libhwloc15 2.13.0-2 for will-it-scale, libtirpc-dev 1.3.7-0.1
for the headers of lmbench. Everything was built once, with gcc (Ubuntu
15.2.0-16ubuntu1) 15.2.0 and glibc 2.43, and the same files went to every
machine: `lkp-BUILD.txt` is the BUILD file of that build.

How they are built, as `lkp-tools.sh` does it:

- stress-ng: `make`.
- netperf: `./autogen.sh` when fetching (the machines have no autoconf),
  then `CFLAGS='-O2 -std=gnu89 -fcommon' ./configure --enable-demo
  --enable-unixdomain --enable-burst` and `make`.
- lmbench: only what PIPE needs, `lat_pipe`, `bw_pipe`, `enough`, `timing_o`
  and `loop_o`, each with the options that its scripts/build finds for Linux:
  `gcc -O -std=gnu89 -w -DRUSAGE -DHAVE_uint=1 -DHAVE_int64_t=1
  -DHAVE_socklen_t=1 -DHAVE_DRAND48=1 -DHAVE_SCHED_SETAFFINITY=1`.
- will-it-scale: `pipe1` and `context_switch1`, as processes and as threads,
  linked to libhwloc.
- unixbench: `pgms/pipe` and `pgms/context1`.
- hackbench: the binary out of the rt-tests package.

## Where the source differs from upstream

- netperf, as the robot does it: `sendfile_tcp_stream()` doesn't assign
  `len`, which it then reports as an error. Both patch
  `src/nettest_bsd.c` with `s/(netperf_sendfile/(len = netperf_sendfile/g`.
- netperf, NOT as the robot does it: `MAXCPUS` in `src/netlib.h` is raised
  from 512 to 4096. Without it netperf ends with "Please alter MAXCPUS in
  netlib.h and recompile" on a machine with 768 CPUs. It only sizes the arrays for
  the CPU utilization. This is the one change of ours.
- unixbench, as the robot does it: without `-march=native` and
  `-mtune=native` (the robot's `programs/unixbench/pkg/unixbench.patch`), so
  that one build runs on every machine.

## Where our runs differ from the robot's

Every case runs the robot's program with the robot's arguments (`RAN` lines in
the raw logs have the command line and the version). What differs is how
long, how often and which of its variants:

| case | the robot | ours | why |
|---|---|---|---|
| stress-ng pipeherd, sendfile, ring-pipe, poll, vm-splice, pipe, splice, tee, fifo, switch | 60 s, `--times --verify --metrics --no-rand-seed`, `sched_autogroup_enabled` 0 | the same | |
| hackbench through pipes | 8 iterations each of processes and threads at 100% and 1600% of the CPUs as groups, `-l 30000*CPUs/N -f 20 -s 100` | 1 iteration each of processes at 50%, 100%, 1600% and threads at 100%, 800%, 1600%, the same loops; the result is the shortest run (50% is commented out in the robot's job, 800% isn't in it) | time; 5 boots per kernel give the spread instead |
| lmbench lat_pipe | lmbench3's script, 11 repetitions, 20% of the CPUs in parallel | the same, 20% | |
| lmbench bw_pipe | 11 repetitions | 1 repetition (`-N 1`) | 11 take 18 minutes with the 153 copies of 768 CPUs. |
| netperf TCP_SENDFILE, 10K per call, 50% and 200% | 300 s | 60 s | time |
| will-it-scale pipe1, context_switch1 | 300 s with warmup | 20 s | time |
| unixbench pipe, context1 | 300 s | 10 s each, 3 times | time |
| perf bench sched pipe | 10000000 loops | the same | |
| perf bench sched messaging, 10 groups, 100 loops | one run | the mean of 100 runs (processes) and 500 runs (threads) | one run takes 5 to 30 ms on a big machine and perf prints whole milliseconds |

The robot's tables would compare 8 or 11 repetitions on one boot; ours have
several boots of each kernel instead, with their noise (see
`../README.md`).
