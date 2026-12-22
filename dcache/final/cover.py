#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0
# cover.py SESSION...: the tables of the cover letter from the logs of the
# boots of each session, with the functions of table.py.
#
# The first number of a row is the time of one operation with mainline, the
# second the change with d_time removed and the third the change with the
# whole series, in percent of mainline, with the standard error of the
# difference. Each kernel is the mean of its four images (one image per
# code placement, each the mean of its boots), as in "In short" of
# table.py. Where a kernel has boots that took more than twice the median
# of its boots, every kernel of that row is taken over its boots without
# such boots instead (as "Boots more than twice as slow" of table.py).
#
# A change is "level" when it is smaller than two standard errors. In the
# column of the whole series a slowdown of less than 2.5% is "level" too. A
# speedup of the whole series that is shown is marked "(better)".
#
# At the end, how many times as fast the whole series is where all
# processes meet on one dentry: 100 / (100 + change).
# Standard library only; run it with python3 -I.
import importlib.util, math, os, re, statistics, sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('table', os.path.join(HERE, 'table.py'))
T = importlib.util.module_from_spec(spec)
spec.loader.exec_module(T)

LEVEL = 2.0     # standard errors
MINOR = 2.5     # percent, a slowdown of the whole series below this is "level"

# (heading, [(label, case)]); {n} is one process per CPU
ROWS = [
    ('a single process:', [
        ('stat()', 'dc-stat'), ('stat(), 36 character name', 'dc-stat36'),
        ('open(), close()', 'dc-open'), ('open(O_PATH), close()', 'dc-opath'),
        ('open(/proc/self/fd/N)', 'dc-reopen'), ('create, close(), unlink()', 'dc-create'),
        ('pipe(), close()', 'dc-pipe'), ('lmbench stat', 'lm-stat-1'), ('lmbench open', 'lm-open-1'),
        ('will-it-scale open1', 'wis-open1-p-1'), ('will-it-scale unlink1', 'wis-unlink1-p-1'),
        ('stress-ng link', 'ng-link-1')]),
    ('{n} processes on the same file or directory:', [
        ('stat()', 'dc-stat-same-{n}'), ('open(O_PATH), close()', 'dc-opath-same-{n}'),
        ('open(), close()', 'dc-open-same-{n}'), ('stress-ng chdir', 'ng-chdir')]),
    ('64 processes on the same file:', [
        ('stat()', 'dc-stat-same-64'), ('open(), close()', 'dc-open-same-64')]),
    ('{n} processes, half of them stat() a file and the other half create and unlink files next to it:', [
        ('stat()', 'dc-walk-{n}')]),
    ('{n} processes, each on a file of its own:', [
        ('stat()', 'dc-stat-own-{n}'), ('open(), close()', 'dc-open-own-{n}'),
        ('will-it-scale open1', 'wis-open1-p-100p'), ('will-it-scale unlink1', 'wis-unlink1-p-100p'),
        ('stress-ng link', 'ng-link'), ('unixbench spawn', 'ub-spawn-100p')]),
    ('64 processes, each on a file of its own:', [
        ('stat()', 'dc-stat-own-64'), ('open(), close()', 'dc-open-own-64')]),
    ('a kernel tree, in seconds:', [
        ('tar xf', 'tree-untar'), ('rm -rf', 'tree-rm'), ('du -s', 'tree-du-1'),
        ('du -s, {n} at once', 'tree-du-100p'), ('read 1 byte of every file', 'tree-open-1'),
        ('make -j{n}', 'kernel-build')]),
]
FAST = [('stat()', 'dc-stat-same-{n}'), ('open(O_PATH), close()', 'dc-opath-same-{n}'),
        ('open(), close()', 'dc-open-same-{n}'), ('stat() next to create+unlink', 'dc-walk-{n}'),
        ('stress-ng chdir', 'ng-chdir')]


def base4(tok):
    """A mean as table.py prints it ("1668.9", "5354k", "100.00M") with four
    digits."""
    m = re.fullmatch(r'([0-9.]+)([kM]?)', tok)
    v = float(m.group(1)) * {'': 1, 'k': 1e3, 'M': 1e6}[m.group(2)]
    if v >= 1e6:
        return ('%.4g' % (v / 1e6)) + 'M'
    if v >= 1000:
        return '%d' % round(v)
    for limit, dec in ((100, 1), (10, 2), (1, 3)):
        if v >= limit:
            return '%.*f' % (dec, v)
    return '%.4f' % v


def row(x, c):
    """(base, (change, SE) with d_time removed, (change, SE) with the
    series), the changes in percent of mainline."""
    ml = x.bv(c, 'ml')
    part = {}
    for fam in T.FAMS:
        b = x.bv(c, fam)
        m = statistics.median(b)
        part[fam] = ([v for v in b if v > 2 * m], [v for v in b if v <= 2 * m])
    if any(part[f][0] for f in T.FAMS):
        sc = T.scale_of(statistics.median(ml))
        base = T.pm(*T.mse(part['ml'][1]), sc).split()[0]
        dt, tp = (T.diff(part[f][1], part['ml'][1]) for f in ('dt', 'tp'))
    else:
        mlp = x.images(c, 'ml')
        sc = T.scale_of(statistics.fmean(ml))
        base = T.pm(*T.mse(mlp), sc).split()[0]
        dt, tp = (T.diff(x.images(c, f), mlp) for f in ('dt', 'tp'))
    return base4(base), (dt[2], dt[3]), (tp[2], tp[3])


def cell(v, se, series):
    if abs(v) < LEVEL * se or (series and 0 < v < MINOR):
        return 'level'
    return '%+.2f%% +- %.2f%s' % (v, se, ' (better)' if series and v < 0 else '')


def main():
    for path in sys.argv[1:]:
        s, host, x, dropped, queue, logs = T.load(path)
        n = max(s['counts'])
        name = lambda t: t.replace('{n}', str(n))
        boots = len(x.boots) // len(T.FAMS)
        print('%s with %d CPUs, each kernel tested %d times after a fresh boot:\n' % (host['name'], n, boots))
        print('    %-30s%10s    %-26s%s' % ('', 'base', 'd_time', 'this series'))
        data = {}
        for head, rows in ROWS:
            print('\n  %s' % name(head))
            for label, c in rows:
                b, d, t = data[c] = row(x, name(c))
                print('    %-30s%10s    %-26s%s' % (name(label), b, cell(*d, False), cell(*t, True)))
        print('\nHow many times as fast with the series:')
        for label, c in FAST:
            v = data[c][2][0]
            print('    %-30s%.1fx' % (label, 100.0 / (100.0 + v)))
        if dropped:
            print('\nBoots left out: %s' % '; '.join('%s (%s)' % d for d in dropped))
        print()


if __name__ == '__main__':
    main()
