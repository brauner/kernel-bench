# SPDX-License-Identifier: GPL-2.0
"""wakecost.py DIR: the table from what wakecost.sh left in DIR/KERNEL-N, N is the boot.
"mainline" is what the other kernels are compared with. A wakeup is a
try_to_wake_up() by the reader."""
import glob
import gzip
import os
import re
import statistics
import sys

# Which program reads, which one writes and how many MiB go through the pipe.
CASES = {
    'python-run': ('python3', 'feed', 100e6 / 1048576, 'Python subprocess.run()'),
    'cat-file-pipe-ext4': ('feed', 'cat', 512, 'cat FILE | reader'),
    'cat-file-pipe-tmpfs': ('feed', 'cat', 512, 'cat FILE | reader, tmpfs'),
}
GRAPH = re.compile(r'^\s*\d+\)\s+(\S+)-(\d+)\s+\|\s+([\d.]+) us\s+\|\s+(?:} /\* )?(\w+)')
EVENT = re.compile(r'^\s*(.*)-(\d+)\s+\[(\d+)\]\s+\S+\s+([\d.]+): (\w+): (.*)$')
WAKING = re.compile(r'comm=(.*) pid=(\d+) prio=\d+ target_cpu=(\d+)')
SWITCH = re.compile(r'prev_pid=(\d+) .* ==> next_comm=(.*) next_pid=(\d+) ')


def lines(path):
    with gzip.open(path, 'rt', errors='replace') as f:
        yield from f


def durations(path, reader):
    """How many ns the wakeups by the reader in read() took, and what the tracer adds to
    each: kill_fasync() in a read() without a wakeup, see wakecost.sh. A read()
    calls kill_fasync() right after the wakeup. Python has others, when it puts
    the output together."""
    by = {}
    for line in lines(path):
        m = GRAPH.match(line)
        if m and m.group(1) == reader:
            by.setdefault(m.group(2), []).append((m.group(4), float(m.group(3)) * 1000))
    calls = max(by.values(), key=lambda c: sum(1 for f, _ in c if f == 'kill_fasync'))
    wakes = [ns for (f, ns), (then, _) in zip(calls, calls[1:]) if f == 'try_to_wake_up' and then == 'kill_fasync']
    alone = [ns for (before, _), (f, ns) in zip(calls, calls[1:]) if f == 'kill_fasync' and before != 'try_to_wake_up']
    after = [ns for (before, _), (f, ns) in zip(calls, calls[1:]) if f == 'kill_fasync' and before == 'try_to_wake_up']
    return wakes, alone, after


def wakeups(path, reader, writer):
    """What became of every wakeup of the writer by the reader."""
    out, last, waiting = [], {}, {}
    for line in lines(path):
        m = EVENT.match(line)
        if not m:
            continue
        comm, pid, cpu, t, event, rest = m.groups()
        t = float(t)
        if event == 'sched_waking':
            w = WAKING.match(rest)
            last.pop(pid, None)
            if comm == reader and w.group(1) == writer:
                last[pid] = waiting[w.group(2)] = r = {'t': t, 'cpu': cpu, 'ipi': False, 'polls': False, 'idle': None}
                out.append(r)
        elif event == 'ipi_send_cpu' and pid in last:
            last[pid]['ipi'] = True
        elif event == 'sched_wake_idle_without_ipi' and pid in last:
            last[pid]['polls'] = True
        elif event == 'sched_switch':
            s = SWITCH.search(rest)
            r = waiting.pop(s.group(3), None) if s else None
            if r:
                r['idle'], r['late'], r['other'] = s.group(1) == '0', (t - r['t']) * 1e6, cpu != r['cpu']
    return out


def quantile(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(q * len(v)))]


def percent(v):
    v = list(v)
    return '%.0f%%' % (100 * sum(v) / len(v)) if v else '-'


def main():
    top = sys.argv[1]
    boots = {}
    for d in sorted(glob.glob(os.path.join(top, '*-*[0-9]'))):
        boots.setdefault(os.path.basename(d).rsplit('-', 1)[0], []).append(d)
    labels = sorted(boots, key=lambda l: (l != 'mainline', l))
    for l in labels:
        print('%s: %s, %d boots' % (l, open(os.path.join(boots[l][0], 'kernel')).read().strip(), len(boots[l])))
    print('try_to_wake_up(): the calls by the reader that wake up the writer, in ns, less what the tracer adds.')
    print('IPI: the wakeup sent an interrupt to another CPU. polls: it did not have to, the CPU was idle and polled.')
    print('idle: the CPU had nothing else to run. cost: all these calls per MiB. the case: what it takes without a tracer.')
    print()
    head = '%-25s %-9s %8s  %7s %7s %7s %7s %7s  %5s %5s %5s  %8s  %9s'
    print(head % ('', '', 'wakeups', 'median', 'p90', 'p99', 'mean', 'tracer', 'IPI', 'polls', 'idle', 'cost', 'the case'))
    print(head % ('', '', 'per MiB', 'ns', 'ns', 'ns', 'ns', 'ns', '', '', '', 'us/MiB', 'us/MiB'))
    for case, (reader, writer, mib, name) in CASES.items():
        base = None
        for label in labels:
            def files(what):
                return [p for d in boots[label] for p in sorted(glob.glob(os.path.join(d, '%s-%s%s' % (what, case, '' if what == 'plain' else '-*.gz'))))]
            runs = [durations(p, reader) for p in files('time')]
            if not runs:
                continue
            adds = statistics.median(x for _, alone, after in runs for x in alone or after)
            ns = [max(0, x - adds) for wakes, _, _ in runs for x in wakes]
            events = [wakeups(p, reader, writer) for p in files('events')]
            w = [x for r in events for x in r]
            ran = [x for x in w if x['idle'] is not None]
            plain = statistics.median(float(l.split()[2]) for p in files('plain') for l in open(p) if l.startswith('RESULT'))
            cost = sum(ns) / len(runs) / mib / 1000
            print('%-25s %-9s %8.2f  %7.0f %7.0f %7.0f %7.0f %7.0f  %5s %5s %5s  %8.2f  %9.1f' % (
                name if base is None else '', label, len(ns) / len(runs) / mib, quantile(ns, .5), quantile(ns, .9), quantile(ns, .99), statistics.mean(ns), adds,
                percent(x['ipi'] for x in w), percent(x['polls'] and not x['ipi'] for x in w), percent(x['idle'] for x in ran), cost, plain))
            if ran:
                print('%25s %-9s the writer runs %.1f us after the wakeup (median), on another CPU %s; with events %.2f wakeups per MiB' % (
                    '', '', statistics.median(x['late'] for x in ran), percent(x['other'] for x in ran), len(w) / len(events) / mib))
            if base is None:
                base = (cost, plain)
            else:
                print('%25s %-9s wakeups %+.2f us/MiB, the case %+.1f us/MiB' % ('', '', cost - base[0], plain - base[1]))
    print()
    print('programs/wakecost.py %s' % top)


main()
