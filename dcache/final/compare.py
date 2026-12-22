#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0
# compare.py [--logs-a DIR] [--logs-b DIR] ... [SESSION...]: final
# sessions side by side, machine A, B, C ... in the order given, by default
# EPYC 9754's (sessions/2026-12-20-epyc-9754-dentry-final.toml), the Xeon's
# (sessions/2026-12-21-xeon-6975p-c-dentry-final.toml) and the Graviton4's
# (sessions/2026-12-21-graviton4-dentry-final.toml), each from its own logs with
# table.py's load(). A session whose logs aren't there (yet) is left out,
# and the output says so; one whose file says not_run is listed as not run.
# For every case of A, in A's order:
#   - the tip and the `d_time` kernel against mainline over the four
#     placements, in % of mainline, mean +- standard error of the
#     difference with Welch p, for every machine;
#   - where many tasks meet on one dentry (the cases whose id has "same",
#     "walk" or "chdir"): mainline and the tip themselves and how many times
#     as fast the tip is (mainline / tip), per machine;
#   - the same factors alone, a column per machine: the list for the cover;
#   - with --mainline: mainline's own time per case and machine (mean +- SE
#     over the placements), e.g. for two sessions of one machine side by
#     side (with and without AppArmor).
# A case that runs one task per CPU (the largest of a session's counts: 256,
# 192, 64) is put next to its counterpart on the other machines; the row
# names theirs where they differ. With 64 CPUs the "64 processes" case of
# the others is that machine's one-per-CPU case, so it shows in both rows.
# Every number comes from the logs, through table.py.
# Standard library only; run with python3 -I.
import importlib.util, os, sys, tomllib

HERE = os.path.dirname(os.path.abspath(__file__))
TOP = os.path.abspath(os.path.join(HERE, '..'))
spec = importlib.util.spec_from_file_location('table', os.path.join(HERE, 'table.py'))
table = importlib.util.module_from_spec(spec)
spec.loader.exec_module(table)
DEFAULT = ['2026-12-20-epyc-9754-dentry-final', '2026-12-21-xeon-6975p-c-dentry-final', '2026-12-21-graviton4-dentry-final']
LETTERS = 'ABCDEFGH'


def counterpart(cid, a, b):
    """B's id of A's case CID: "-NA" for A's largest count becomes "-NB"."""
    na, nb = max(a.s.get('counts', [0])), max(b.s.get('counts', [0]))
    suffix = '-%d' % na
    if na != nb and cid.endswith(suffix):
        return cid[:-len(suffix)] + '-%d' % nb
    return cid


def has_logs(path, logs):
    """'' if the session has logs of its boots, else why it is left out."""
    with open(path, 'rb') as f:
        s = tomllib.load(f)
    if 'not_run' in s and not logs:
        return 'not run (%s)' % s['not_run']
    d = logs or os.path.join(HERE, s.get('logs', 'logs'))
    if os.path.isdir(d) and any(n.endswith('.log') and not n.startswith('trial-') for n in os.listdir(d)):
        return ''
    return 'no logs yet'


def ratio(x, c):
    """mainline / tip of case C, its SE, and both means with their SEs."""
    m, sm, nm = table.mse(x.images(c, 'ml'))
    t, st, nt = table.mse(x.images(c, 'tp'))
    r = m / t
    return r, r * ((sm / m) ** 2 + (st / t) ** 2) ** 0.5, (m, sm, nm), (t, st, nt)


def main():
    paths = [x for x in sys.argv[1:] if x.endswith('.toml')] or [os.path.join(TOP, 'sessions', n + '.toml') for n in DEFAULT]
    opt = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
    # --logs-a, --logs-b, ...: by the place of the session in the list
    # (the default one: a EPYC 9754, b the Xeon, c the
    # Graviton4); A, B, C ... of the output are the machines shown.
    m, left = [], []
    for pos, p in enumerate(paths):
        logs = opt('--logs-%s' % LETTERS[pos].lower())
        why = has_logs(p, logs)
        if why:
            left.append((os.path.basename(p)[:-5], why))
            continue
        s, h, x, _, q, _ = table.load(p, logs)
        m.append(dict(path=p, s=s, h=h, x=x, q=q, L=LETTERS[len(m)]))
    a = m[0]['x']
    words = {2: 'two', 3: 'three', 4: 'four'}
    print('# The final session on %s machines\n' % words.get(len(m), str(len(m))))
    print(' '.join('%s: %s, session `%s`, %d of %d boots.' % (i['L'], i['h']['name'], os.path.basename(i['path'])[:-5], len(i['x'].boots),
                                                            len(i['q'])) for i in m)
          + ' %s: mainline, the `d_time` kernel and the tip ' % ('Both' if len(m) == 2 else 'All') +
          'in four code placements each, every number over the four placements (n = 4 images a side, each the mean of its '
          'boots), in percent of that machine\'s mainline: mean +- standard error of the difference, Welch p. Lower is better: '
          'a minus is faster. A row with one task per CPU names %s.' % ('both counts' if len(m) == 2 else 'the other machines\' counts')
          + ''.join(' %s has %d CPUs: its "%d processes" case is also its case with one task per CPU, so it shows in both rows.' % (
              i['L'], max(i['s']['counts']), max(i['s']['counts'])) for i in m[1:] if len(i['s']['counts']) == 1) + '\n')
    if left:
        print('Left out: %s.\n' % '; '.join('`%s`, %s' % (n, why) for n, why in left))

    def ids(cid):
        return [(i, counterpart(cid, a, i['x'])) for i in m]

    def label(cid):
        other = ['%s: %s' % (i['L'], i['x'].name(c)) for i, c in ids(cid)[1:] if c != cid and c in i['x'].ids]
        return a.name(cid) + (' (%s)' % '; '.join(other) if other else '')

    head = ['Case'] + [h for fam in ('tip', '`d_time` removed') for i in m for h in ('%s, %s' % (fam, i['L']), 'p')]
    rows = []
    for cid in a.ids:
        pairs = ids(cid)
        if not all(c in i['x'].ids for i, c in pairs[1:]):
            continue
        r = [label(cid)]
        for fam in ('tp', 'dt'):
            for i, c in pairs:
                x = i['x']
                ml, k = x.images(c, 'ml'), x.images(c, fam)
                if len(ml) > 1 and len(k) > 1:
                    d, s, pp, ps, w = table.diff(k, ml)
                    r += [table.pct(pp, ps), table.pv(w)]
                else:
                    r += ['-', '-']
        rows.append(r)
    print(table.table(head, rows))
    print()
    for i in m[1:]:
        missing = [c for c in a.ids if counterpart(c, a, i['x']) not in i['x'].ids]
        if missing:
            print('Cases of A without a counterpart in %s: %s.\n' % (i['L'], ', '.join(missing)))

    # Where many tasks meet on one dentry: the time per operation itself and
    # how many times as fast the tip is.
    many = [cid for cid in a.ids if any(w in cid for w in ('same', 'walk', 'chdir'))]
    print('## Many tasks on one dentry: how many times as fast\n')
    print('The cases in which many tasks take and drop references to the same dentries. Per machine mainline and the tip '
          'over the four placements (mean +- SE, n = 4 images, all boots), and mainline / tip: how many times as fast the tip '
          'is, its standard error from the two relative standard errors (r * sqrt((SE_m/m)^2 + (SE_t/t)^2)).\n')
    head = ['Case'] + [h % i['L'] for i in m for h in ('mainline, %s', 'tip, %s', 'mainline / tip, %s')]
    rows = []
    for cid in many:
        r = [label(cid)]
        for i, c in ids(cid):
            if c not in i['x'].ids:
                r += ['-', '-', '-']
                continue
            f, sf, (mm, sm, nm), (t, st, nt) = ratio(i['x'], c)
            sc = table.scale_of(mm)
            r += [table.pm(mm, sm, nm, sc), table.pm(t, st, nt, sc), '%.2f +- %.2f' % (f, sf)]
        rows.append(r)
    print(table.table(head, rows))
    print()

    # The same factors alone, for the cover.
    print('### For the cover: mainline / tip, a column per machine\n')
    print('How many times as fast as mainline the tip is, the factors of the table above (mean +- SE), a column per machine: %s.\n'
          % '; '.join('%s %s' % (i['L'], i['h']['name']) for i in m))
    head = ['Case'] + [i['L'] for i in m]
    rows = []
    for cid in many:
        r = [label(cid)]
        for i, c in ids(cid):
            if c not in i['x'].ids:
                r.append('-')
                continue
            f, sf, _, _ = ratio(i['x'], c)
            r.append('%.2f +- %.2f' % (f, sf))
        rows.append(r)
    print(table.table(head, rows))
    print()

    if '--mainline' in sys.argv:
        print('## Mainline itself\n')
        print('Mainline\'s time per operation (or per run) over the four placements, mean +- SE (n = 4 images), per machine.\n')
        head = ['Case'] + ['mainline, %s' % i['L'] for i in m]
        rows = []
        for cid in a.ids:
            r = [label(cid)]
            for i, c in ids(cid):
                if c not in i['x'].ids:
                    r.append('-')
                    continue
                mm, sm, nm = table.mse(i['x'].images(c, 'ml'))
                r.append(table.pm(mm, sm, nm, table.scale_of(mm)))
            rows.append(r)
        print(table.table(head, rows))
        print()


main()
