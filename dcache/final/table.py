#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0
# table.py [--logs DIR] [--gen DIR] [SESSION]: the tables of a final session,
# in markdown, from the logs of its boots (default: "logs" of the session
# file next to this file, as fetch.sh writes them), its "gen" directory
# (images.txt, queue.txt) and the session file (default
# sessions/2026-12-20-epyc-9754-dentry-final.toml, EPYC 9754's; the names of the
# cases come from cases.toml, the machine's config from the host file).
# Nothing is typed in: every number below comes from the logs. load() is
# what compare.py uses.
#
# Units of n: a run (one value of a program), a boot (the mean of the runs
# of a case in one boot), an image (one kernel in one code placement: the
# mean of its boots) and a placement. "Over placements" is the mean of the
# four images of a kernel, its standard error the standard deviation of the
# four divided by 2: the kernel wherever its code lies. "Over boots" is the
# mean of all boots of a kernel. A difference has the standard error of the
# difference, the root of the sum of the two squared standard errors, and
# Welch's t test (two-sided p) on the same values. "%" is in percent of
# mainline's mean. Lower is better in every row.
#
# Which boots count (the rules, in this code): a boot whose log doesn't end
# in DONE is left out; so is a boot that wasn't quiet before its cases
# (QUIET NOTQUIET). Both are listed. Runs during which somebody logged in
# (the sessions before and after differ or aren't 0) are kept and listed.
# Standard library only; run with python3 -I.
import math, os, re, statistics, sys, tomllib

HERE = os.path.dirname(os.path.abspath(__file__))
TOP = os.path.abspath(os.path.join(HERE, '..'))
NAN = float('nan')
FAMS = ['ml', 'dt', 'tp']


# --- statistics ---------------------------------------------------------------
def mse(v):
    v = list(v)
    n = len(v)
    if not n:
        return NAN, NAN, 0
    m = statistics.fmean(v)
    return m, (statistics.stdev(v) / math.sqrt(n) if n > 1 else NAN), n


def _betacf(a, b, x):
    qab, qap, qam = a + b, a + 1, a - 1
    c, d = 1.0, 1 - qab * x / qap
    d = 1 / (d if abs(d) > 1e-300 else 1e-300)
    h = d
    for m in range(1, 300):
        m2 = 2 * m
        aa = m * (b - m) * x / ((qam + m2) * (a + m2))
        d = 1 + aa * d
        d = 1 / (d if abs(d) > 1e-300 else 1e-300)
        c = 1 + aa / c
        c = c if abs(c) > 1e-300 else 1e-300
        h *= d * c
        aa = -(a + m) * (qab + m) * x / ((a + m2) * (qap + m2))
        d = 1 + aa * d
        d = 1 / (d if abs(d) > 1e-300 else 1e-300)
        c = 1 + aa / c
        c = c if abs(c) > 1e-300 else 1e-300
        de = d * c
        h *= de
        if abs(de - 1) < 1e-12:
            break
    return h


def betai(a, b, x):
    if x <= 0:
        return 0.0
    if x >= 1:
        return 1.0
    bt = math.exp(math.lgamma(a + b) - math.lgamma(a) - math.lgamma(b) + a * math.log(x) + b * math.log(1 - x))
    if x < (a + 1) / (a + b + 2):
        return bt * _betacf(a, b, x) / a
    return 1 - bt * _betacf(b, a, 1 - x) / b


def welch(a, b):
    """(t, degrees of freedom, two-sided p) of Welch's test of mean(a) = mean(b)"""
    if len(a) < 2 or len(b) < 2:
        return NAN, NAN, NAN
    va, vb = statistics.variance(a) / len(a), statistics.variance(b) / len(b)
    if va + vb == 0:
        return NAN, NAN, NAN
    t = (statistics.fmean(a) - statistics.fmean(b)) / math.sqrt(va + vb)
    df = (va + vb) ** 2 / ((va * va / (len(a) - 1) if va else 0) + (vb * vb / (len(b) - 1) if vb else 0))
    return t, df, betai(df / 2, 0.5, df / (df + t * t))


def diff(a, b):
    """mean(a) - mean(b), its standard error, both in % of mean(b), Welch's p"""
    ma, sa, _ = mse(a)
    mb, sb, _ = mse(b)
    d = ma - mb
    s = math.sqrt(sa * sa + sb * sb) if not (math.isnan(sa) or math.isnan(sb)) else NAN
    return d, s, 100 * d / mb, 100 * s / mb, welch(a, b)[2]


# --- formatting -----------------------------------------------------------------
def decimals_for(se, value=None):
    if se is None or math.isnan(se) or se <= 0:
        if value is None or math.isnan(value) or value == 0:
            return 0
        return max(0, 3 - int(math.floor(math.log10(abs(value)))))
    return max(0, 1 - int(math.floor(math.log10(se))))


def scale_of(value):
    a = abs(value) if not math.isnan(value) else 0
    if a >= 1e7:
        return 1e6, 'M'
    if a >= 1e5:
        return 1e3, 'k'
    return 1, ''


def cap(dec, value, digits=5):
    if value is None or math.isnan(value) or value == 0:
        return dec
    return min(dec, max(0, digits - 1 - int(math.floor(math.log10(abs(value))))))


def pm(m, se, n, scale):
    if math.isnan(m):
        return '-'
    div, suf = scale
    m2, se2 = m / div, se / div
    dec = cap(decimals_for(se2, m2), m2)
    if math.isnan(se2):
        return '%.*f%s (%d)' % (dec, m2, suf, n)
    return '%.*f%s +- %.*f%s (%d)' % (dec, m2, suf, dec, se2, suf, n)


def pmd(d, s, scale):
    if math.isnan(d):
        return '-'
    div, suf = scale
    d2, s2 = d / div, s / div
    dec = decimals_for(s2, d2 if d2 else 1)
    if math.isnan(s2):
        return '%+.*f%s +- ?' % (dec, d2, suf)
    return '%+.*f%s +- %.*f%s' % (dec, d2, suf, dec, s2, suf)


def pct(p, s):
    if math.isnan(p):
        return '-'
    dec = min(decimals_for(s, p if p else 1), 3)
    if math.isnan(s):
        return '%+.*f%% +- ?' % (dec, p)
    return '%+.*f +- %.*f%%' % (dec, p, dec, s)


def pv(p):
    if math.isnan(p):
        return '-'
    return '<0.001' if p < 0.001 else '%.3f' % p


def vals(v, scale):
    v = sorted(v)
    if not v:
        return ''
    div, suf = scale
    top = max(abs(x) for x in v) / div
    dec = max(0, 3 - int(math.floor(math.log10(top)))) if top > 0 else 0
    return ' '.join('%.*f%s' % (dec, x / div, suf) for x in v)


def table(head, rows):
    out = ['| ' + ' | '.join(head) + ' |', '|' + '---|' * len(head)]
    out += ['| ' + ' | '.join(str(c) for c in r) + ' |' for r in rows]
    return '\n'.join(out)


def split(v):
    """Where V splits into two levels, or None: at its widest gap, if that is
    wider than 2% of the median and has 2 values or more on each side (the
    first two conditions of split() in docs/METHODOLOGY.md, without the third,
    "more than twice the range of the wider group": the two speeds of
    will-it-scale unlink1 on EPYC 9754 on 2026-12-18 were 5% apart and each spread
    by 3%)."""
    v = sorted(v)
    if len(v) < 4:
        return None
    g, i = max((v[k + 1] - v[k], k) for k in range(len(v) - 1))
    if i + 1 < 2 or len(v) - i - 1 < 2 or g <= 0.02 * statistics.median(v):
        return None
    return (v[i] + v[i + 1]) / 2


# --- input ------------------------------------------------------------------------
def load_cases(counts):
    with open(os.path.join(TOP, 'cases.toml'), 'rb') as f:
        d = tomllib.load(f)
    cases = {c['id']: c for c in d['case']}
    for m in d['many']:
        for n in [n for n in counts if n > 1 or 1 in m['counts']] if counts else m['counts']:
            c = dict(m, id='%s-%d' % (m['id'], n))
            c['name'] = m['name'].replace('{n}', str(n))
            cases[c['id']] = c
    return cases


def read_boots(logs, queue, images, text_base=0xffffffff81000000):
    boots, out = [], []
    for pos, (tag, name) in enumerate(queue, 1):
        p = os.path.join(logs, tag + '.log')
        if not os.path.exists(p):
            out.append((tag, 'no log'))
            continue
        text = open(p, errors='replace').read()
        b = dict(tag=tag, name=name, pos=pos, fam=images[name][0], pl=images[name][1],
                 round=int(tag[1:tag.index('-')]), values={}, runs={}, units={}, info={}, perf={}, dmesg=[])
        if text.rstrip('\n').split('\n')[-1] != 'DONE':
            out.append((tag, 'the log does not end in DONE'))
            continue
        m = re.search(r'^BEGIN (\S+)', text, re.M)
        b['begin'] = m.group(1) if m else '?'
        m = re.search(r'^KSYM _text=([0-9a-f]+)', text, re.M)
        b['slot'] = (int(m.group(1), 16) - text_base) >> 21 if m and m.group(1) else None
        b['x'] = ((b['slot'] ^ (b['slot'] >> 1)) & 1) if b['slot'] is not None else None
        m = re.search(r'^KPHYS (\S+)', text, re.M)
        b['kphys'] = m.group(1).split('-')[0] if m else '?'
        m = re.search(r'^QUIET (.*)$', text, re.M)
        b['quiet'] = m.group(1) if m else '?'
        for c, k, u, v in re.findall(r'^CASE (\S+) (\d+) (\S+) (\S+)$', text, re.M):
            b['runs'].setdefault(c, []).append(float(v))
            b['units'][c] = u
        for c, k, rest in re.findall(r'^RUN (\S+) (\d+) (.*)$', text, re.M):
            b['info'][(c, int(k))] = dict(x.split('=', 1) for x in rest.split() if '=' in x)
        for c, u, v, rest in re.findall(r'^PERFSTAT (\S+) (\S+) (\S+) (.*)$', text, re.M):
            if u != 'FAIL':
                b['perf'][c] = dict([('value', float(v))] + [(x.split('=', 1)[0], float(x.split('=', 1)[1])) for x in rest.split() if '=' in x])
        b['dmesg'] = re.findall(r'^DMESG (.*)$', text, re.M)
        b['fails'] = re.findall(r'^CASEFAIL (\S+) (\d+)', text, re.M)
        b['values'] = {c: statistics.fmean(v) for c, v in b['runs'].items()}
        if b['quiet'].startswith('NOTQUIET'):
            out.append((tag, 'not quiet before its cases: %s' % b['quiet']))
            continue
        boots.append(b)
    return boots, out


# --- the tables -------------------------------------------------------------------
class Session:
    def __init__(self, s, cases, boots, labels, steps):
        self.s, self.cases, self.boots = s, cases, boots
        self.labels = {f: l.replace('d_time', '`d_time`') for f, l in labels.items()}
        self.ids = list(dict.fromkeys(steps))
        self.pls = [p['name'] for p in s['placement']]

    def name(self, c):
        u = {'s_per_run': ' (s)'}.get(self.unit(c), '')
        return self.cases[c]['name'] + u

    def unit(self, c):
        return next((b['units'][c] for b in self.boots if c in b['units']), '?')

    def bv(self, c, fam, **kw):
        return [b['values'][c] for b in self.boots if b['fam'] == fam and c in b['values'] and all(b[k] == v for k, v in kw.items())]

    def images(self, c, fam):
        """the image values of FAM: the mean of the boots of each placement"""
        out = []
        for p in self.pls:
            v = self.bv(c, fam, pl=p)
            if v:
                out.append(statistics.fmean(v))
        return out

    def main(self):
        print('## The rows: tip and `d_time` removed against mainline\n')
        print('Unit of n: "over placements" an image (a kernel in one code placement, the mean of its boots), '
              '"over boots" a boot (the mean of the runs of the case in that boot). The boots of every kernel are listed '
              'in the last column, sorted.\n')
        rows = []
        for c in self.ids:
            mlp, mlb = self.images(c, 'ml'), self.bv(c, 'ml')
            if not mlb:
                continue
            sc = scale_of(statistics.fmean(mlb))
            for fam in FAMS:
                p, b = self.images(c, fam), self.bv(c, fam)
                if not b:
                    continue
                r = [self.name(c) if fam == 'ml' else '', self.labels[fam], pm(*mse(p), sc), pm(*mse(b), sc)]
                if fam == 'ml':
                    r += ['', '', '', '', '', '']
                else:
                    d, s, pp, ps, w = diff(p, mlp)
                    db, sb, ppb, psb, wb = diff(b, mlb)
                    r += [pmd(d, s, sc), pct(pp, ps), pv(w), pmd(db, sb, sc), pct(ppb, psb), pv(wb)]
                rows.append(r + [vals(b, sc)])
            p, dp = self.images(c, 'tp'), self.images(c, 'dt')
            if p and dp:
                d, s, pp, ps, w = diff(p, dp)
                db, sb, ppb, psb, wb = diff(self.bv(c, 'tp'), self.bv(c, 'dt'))
                rows.append(['', 'tip - `d_time` removed', '', '', pmd(d, s, sc), pct(100 * d / statistics.fmean(mlp), 100 * s / statistics.fmean(mlp)), pv(w),
                             pmd(db, sb, sc), pct(100 * db / statistics.fmean(mlb), 100 * sb / statistics.fmean(mlb)), pv(wb), ''])
        print(table(['Case', 'Kernel', 'over placements: mean +- SE (n)', 'over boots: mean +- SE (n)',
                     'minus mainline, placements', '%', 'Welch p', 'minus mainline, boots', '%', 'Welch p', 'the boots, sorted'], rows))
        print()

    def summary(self):
        print('## In short: against mainline over the code placements\n')
        print('Each kernel over its four placements (n = 4 images a side, each the mean of its boots); '
              'in percent of mainline, mean +- SE of the difference, and Welch p. Lower is better: a minus is faster.\n')
        rows = []
        for c in self.ids:
            mlp = self.images(c, 'ml')
            if len(mlp) < 2:
                continue
            r = [self.name(c)]
            for fam in ('tp', 'dt'):
                d, s, pp, ps, w = diff(self.images(c, fam), mlp)
                r += [pct(pp, ps), pv(w)]
            rows.append(r)
        print(table(['Case', 'tip', 'p', '`d_time` removed', 'p'], rows))
        print()

    def nulls(self):
        print('## How far a kernel is from itself\n')
        print('"Other boots": the boots of round 2 against those of round 1 of the same kernel; both rounds boot every image '
              'once, so it is the same four images on both sides. Unit of n: a boot. "namei.c pad": placements 2 and 3 '
              '(a pad of 32 bytes in front of the code of fs/namei.c) against 0 and 1; "dcache.c pad": placements 1 and 3 '
              '(the same in fs/dcache.c) against 0 and 2; what each pad moved is in layout.py\'s output. Unit of n: an '
              'image. A difference of a '
              'kernel against mainline that is not clearly bigger than these is not a finding.\n')
        rows, ps = [], []
        for c in self.ids:
            first = True
            for fam in FAMS:
                b1, b2 = self.bv(c, fam, round=1), self.bv(c, fam, round=2)
                if len(b1) < 2 or len(b2) < 2:
                    continue
                sc = scale_of(statistics.fmean(b1))
                d, s, pp, pse, w = diff(b2, b1)
                img = {p: statistics.fmean(self.bv(c, fam, pl=p)) for p in self.pls if self.bv(c, fam, pl=p)}
                r = [self.name(c) if first else '', self.labels[fam], pmd(d, s, sc), pct(pp, pse), pv(w)]
                ps.append(w)
                for a, bb in ((('2', '3'), ('0', '1')), (('1', '3'), ('0', '2'))):
                    if all(p in img for p in a + bb):
                        d, s, pp, pse, w = diff([img[p] for p in a], [img[p] for p in bb])
                        r += [pct(pp, pse), pv(w)]
                    else:
                        r += ['-', '-']
                rows.append(r)
                first = False
        print(table(['Case', 'Kernel', 'other boots: round 2 - round 1', '%', 'Welch p', 'namei.c pad', 'Welch p',
                     'dcache.c pad', 'Welch p'], rows))
        ok = [p for p in ps if not math.isnan(p)]
        print('\nOf %d rows "other boots", %d have p < 0.05 (%.1f expected by chance) and %d have p < 0.01 (%.1f expected). '
              'The rows share boots, so they are not independent of each other.\n' % (
                  len(ok), sum(p < 0.05 for p in ok), 0.05 * len(ok), sum(p < 0.01 for p in ok), 0.01 * len(ok)))

    def slow(self):
        print('## Boots more than twice as slow as the median of their kernel\'s boots\n')
        print('A selection after the fact, as tables.md of 2026-12-19 had it: such boots (the pile-ups of many tasks on one '
              'dentry, five to seven times the usual time) dominate the means above, so here each kernel\'s boots without '
              'them, and the difference to mainline without its own. The rows above, with every boot, are the measurement. '
              'Unit of n: a boot.\n')
        rows = []
        for c in self.ids:
            ml = self.bv(c, 'ml')
            if not ml:
                continue
            part = {}
            for fam in FAMS:
                b = self.bv(c, fam)
                m = statistics.median(b) if b else NAN
                part[fam] = ([x for x in b if x > 2 * m], [x for x in b if x <= 2 * m])
            if not any(part[f][0] for f in FAMS):
                continue
            sc = scale_of(statistics.median(ml))
            for fam in FAMS:
                gone, kept = part[fam]
                r = [self.name(c) if fam == 'ml' else '', self.labels[fam], vals(gone, sc) or '-', pm(*mse(kept), sc)]
                if fam == 'ml':
                    r += ['', '', '']
                else:
                    d, se, pp, pse, w = diff(kept, part['ml'][1])
                    r += [pmd(d, se, sc), pct(pp, pse), pv(w)]
                rows.append(r)
        if rows:
            print(table(['Case', 'Kernel', 'the slow boots', 'without them: mean +- SE (n boots)',
                         'minus mainline without its slow boots', '%', 'Welch p'], rows))
        else:
            print('No such boot.')
        print()

    def placements(self):
        print('## Every image\n')
        print('The mean of the boots of each image, the boots in brackets in the order they ran. Placement 0: as built; '
              '1: a pad of 32 bytes in front of the code of fs/dcache.c; 2: the same in fs/namei.c; 3: both (what moved: '
              'layout.py).\n')
        head = ['Case'] + ['%s %s' % (self.labels[f], p) for f in FAMS for p in self.pls]
        rows = []
        for c in self.ids:
            b = self.bv(c, 'ml')
            if not b:
                continue
            sc = scale_of(statistics.fmean(b))
            r = [self.name(c)]
            for f in FAMS:
                for p in self.pls:
                    v = [x['values'][c] for x in sorted(self.boots, key=lambda x: x['pos']) if x['fam'] == f and x['pl'] == p and c in x['values']]
                    r.append('%s [%s]' % (vals([statistics.fmean(v)], sc), ' '.join(vals([x], sc) for x in v)) if v else '-')
            rows.append(r)
        print(table(head, rows))
        print()

    def kaslr(self):
        print('## The load address\n')
        print('x is bit 21 xor bit 22 of the kernel\'s virtual load address (KASLR picks it at every boot; on one machine it '
              'split one image into two speeds). Per kernel the boots with x = 1 against those with x = 0, in % of that '
              'kernel\'s mean; "pooled" weighs the kernels by 1/SE^2, |t| above 3 is marked. "tip - mainline, both x '
              'alike": each side the mean of its x = 0 and its x = 1 boots, so that a different number of boots at each x '
              'doesn\'t move the difference. Unit of n: a boot.\n')
        rows = []
        for c in self.ids:
            r, num, den = [self.name(c)], 0, 0
            for fam in FAMS:
                a, b = self.bv(c, fam, x=1), self.bv(c, fam, x=0)
                if len(a) < 2 or len(b) < 2:
                    r.append('%d/%d boots' % (len(a), len(b)))
                    continue
                d, s, pp, pse, w = diff(a, b)
                r.append('%s (%d/%d)' % (pct(pp, pse), len(a), len(b)))
                if pse > 0:
                    num += pp / pse ** 2
                    den += 1 / pse ** 2
            if den:
                d, s = num / den, math.sqrt(1 / den)
                r.append('%s, t %+.1f%s' % (pct(d, s), d / s, ' !!' if abs(d / s) > 3 else ''))
            else:
                r.append('-')
            side = {}
            for fam in ('ml', 'tp'):
                g = [mse(self.bv(c, fam, x=x)) for x in (0, 1)]
                side[fam] = ((g[0][0] + g[1][0]) / 2, 0.5 * math.sqrt(g[0][1] ** 2 + g[1][1] ** 2)) if all(n > 1 for _, _, n in g) else None
            if side['ml'] and side['tp']:
                d = side['tp'][0] - side['ml'][0]
                s = math.sqrt(side['tp'][1] ** 2 + side['ml'][1] ** 2)
                r.append(pct(100 * d / side['ml'][0], 100 * s / side['ml'][0]))
            else:
                r.append('-')
            rows.append(r)
        print(table(['Case'] + ['%s: x=1 - x=0' % self.labels[f] for f in FAMS] + ['pooled', 'tip - mainline, both x alike'], rows))
        print()

    def levels(self):
        print('## Rows with two levels\n')
        print('The boots of each kernel, sorted, split at their widest gap if it is wider than 2% of their median and has '
              'at least 2 boots on each side (split() in this program says why that is less than the rule of '
              'docs/METHODOLOGY.md). A kernel without such a gap takes the mean of the other kernels\' cuts if its values lie '
              'on both sides of it, at least 2 on each ("borrowed"), else it has one level. Then each level on its own, with how many boots '
              'of each kernel are there. For the cases with several runs per boot on mounts of their own the same on the '
              'runs (unit of n: a run). Rows without such a gap are not listed.\n')
        rows = []
        for c in self.ids:
            for unit, get in (('boot', lambda fam: self.bv(c, fam)),
                              ('run', lambda fam: [v for b in self.boots if b['fam'] == fam for v in b['runs'].get(c, [])])):
                if unit == 'run' and max((len(b['runs'].get(c, [])) for b in self.boots), default=0) < 2:
                    continue
                # Each kernel by its own gap. A kernel without one takes the
                # mean of the other kernels' cuts if its values lie on both
                # sides of it, 2 or more on each ("borrowed"); else it has
                # one level, all its values in the column "one level".
                cuts = {f: split(get(f)) for f in FAMS}
                if not any(cuts.values()):
                    continue
                borrowed = set()
                mine = [x for x in cuts.values() if x]
                for f in FAMS:
                    if cuts[f] is None:
                        cut = statistics.fmean(mine)
                        v = get(f)
                        if sum(x < cut for x in v) >= 2 and sum(x >= cut for x in v) >= 2:
                            cuts[f] = cut
                            borrowed.add(f)
                sc = scale_of(statistics.median([v for f in FAMS for v in get(f)]))
                lv = {f: ({'low': [v for v in get(f) if v < cuts[f]], 'high': [v for v in get(f) if v >= cuts[f]]} if cuts[f] else None) for f in FAMS}
                for lvl in ('low', 'high'):
                    r = [self.name(c), unit, lvl, ', '.join('%s %s%s' % (self.labels[f], vals([cuts[f]], sc) if cuts[f] else 'none',
                                                                         ' (borrowed)' if f in borrowed else '') for f in FAMS)]
                    for fam in FAMS:
                        v = lv[fam][lvl] if lv[fam] else get(fam)
                        r.append((pm(*mse(v), sc) if v else '0') + ('' if lv[fam] else ', one level'))
                    ml = lv['ml'][lvl] if lv['ml'] else []
                    for fam in ('tp', 'dt'):
                        v = lv[fam][lvl] if lv[fam] else []
                        if len(v) > 1 and len(ml) > 1:
                            d, se, pp, pse, w = diff(v, ml)
                            r.append('%s, p %s' % (pct(pp, pse), pv(w)))
                        else:
                            r.append('-')
                    rows.append(r)
        if rows:
            print(table(['Case', 'unit', 'level', 'split at', 'mainline', '`d_time` removed', 'tip', 'tip - mainline', '`d_time` - mainline'], rows))
        else:
            print('No row has two levels by this rule.')
        print()

    def perfstat(self):
        rnd = self.s.get('perfstat_round')
        have = [c for c, _ in self.s.get('perfstat', []) if any(c in b['perf'] for b in self.boots)]
        print('## What the machine did: perf stat -a, round %s, untimed\n' % rnd)
        if not have:
            print('No perf stat values in the logs.\n')
            return
        print('One more run of each case after the timed ones in every boot of round %s (one boot per image, so n = 4 '
              'images a kernel), under perf stat -a counting from 0.6 s after its start: kernel instructions and cycles '
              'of all CPUs per operation (operations in the counted time = its duration / the run\'s ns per operation, '
              'which is per operation of all tasks together for will-it-scale and stress-ng), context switches and CPU '
              'migrations per second. Differences against mainline in %% of mainline.\n' % rnd)
        rows = []
        for c in have:
            for fam in FAMS:
                per = {k: [] for k in ('ns', 'instructions:k', 'cycles:k', 'context-switches', 'cpu-migrations')}
                for b in self.boots:
                    p = b['perf'].get(c)
                    if b['fam'] != fam or not p or not p.get('duration_time'):
                        continue
                    ops = p['duration_time'] / p['value']
                    per['ns'].append(p['value'])
                    for k in ('instructions:k', 'cycles:k'):
                        if k in p:
                            per[k].append(p[k] / ops)
                    for k in ('context-switches', 'cpu-migrations'):
                        if k in p:
                            per[k].append(p[k] / (p['duration_time'] / 1e9))
                if fam == 'ml':
                    ml = per
                r = [self.name(c) if fam == 'ml' else '', self.labels[fam]]
                for k, v in per.items():
                    if not v:
                        r.append('-')
                        continue
                    m = pm(*mse(v), scale_of(statistics.fmean(v)))
                    if fam != 'ml' and ml.get(k):
                        d, s, pp, pse, w = diff(v, ml[k])
                        m += ', %s' % pct(pp, pse)
                    r.append(m)
                rows.append(r)
        print(table(['Case', 'Kernel', 'ns per op (this run)', 'kernel instructions per op', 'kernel cycles per op',
                     'context switches per s', 'CPU migrations per s'], rows))
        print()

    def appendix(self, dropped):
        print('## Every boot\n')
        print('In the order in which they ran; begin by ' + self.s.get('clock_note', 'the machine\'s clock') + '; slot: KASLR slot of 2 MiB '
              '((_text - ' + self.s.get('text_base', '0xffffffff81000000') + ') / 2 MiB); x: bit 21 xor bit 22 of _text; KPHYS: where the kernel\'s code is in '
              'memory; quiet: how busy the machine was before the cases. Then some rows, every run of the boot.\n')
        key = [c for c in ('dc-stat', 'dc-open', 'dc-open-own-256', 'wis-unlink1-p-1', 'wis-unlink1-p-100p', 'ng-link-1', 'kernel-build') if c in self.ids]
        rows = []
        for b in sorted(self.boots, key=lambda b: b['pos']):
            r = [b['tag'], '%s %s' % (self.labels[b['fam']], b['pl']), b['begin'], str(b['slot']), str(b['x']), b['kphys'][-9:], b['quiet'].split(' per mille')[0]]
            for c in key:
                v = b['runs'].get(c, [])
                r.append(vals(v, scale_of(statistics.fmean(v))) if v else '-')
            rows.append(r)
        print(table(['boot', 'image', 'begin', 'slot', 'x', 'KPHYS', 'quiet (per mille)'] + key, rows))
        print()
        if dropped:
            print('Boots left out: %s.\n' % '; '.join('%s (%s)' % d for d in dropped))
        fails = ['%s %s run %s' % (b['tag'], c, k) for b in self.boots for c, k in b['fails']]
        if fails:
            print('Runs without a value (CASEFAIL): %s.\n' % ', '.join(fails))
        logins = ['%s %s run %d (%s)' % (b['tag'], c, k, i.get('sessions')) for b in self.boots for (c, k), i in sorted(b['info'].items())
                  if i.get('sessions', '0/0') != '0/0']
        print('Runs with a login before, during or after them (sessions before/after): %s.\n' % (', '.join(logins) if logins else 'none'))
        dm = ['%s: %s' % (b['tag'], l) for b in self.boots for l in b['dmesg']]
        print('What the kernels said (DMESG): %s\n' % ('\n\n    ' + '\n    '.join(dm) if dm else 'nothing.'))


def load(path, logs=None, gen=None):
    """The session of PATH with its boots: (session file, host file, Session,
    the boots left out, the queue)."""
    with open(path, 'rb') as f:
        s = tomllib.load(f)
    with open(os.path.join(TOP, s['host']), 'rb') as f:
        host = tomllib.load(f)
    logs = logs or os.path.join(HERE, s.get('logs', 'logs'))
    gen = gen or os.path.join(HERE, s.get('gen', 'gen'))
    images = {}
    for l in open(os.path.join(gen, 'images.txt')):
        name, fam, pl, label = l.rstrip('\n').split(' ', 3)
        images[name] = (fam, pl, label)
    labels = {fam: label for fam, pl, label in images.values()}
    queue = [tuple(l.split()) for l in open(os.path.join(gen, 'queue.txt')) if l.strip()]
    cases = load_cases(s.get('counts'))
    boots, dropped = read_boots(logs, queue, images, int(s.get('text_base', '0xffffffff81000000'), 16))
    return s, host, Session(s, cases, boots, labels, [st[0] for st in s['steps']]), dropped, queue, logs


def main():
    args = sys.argv[1:]
    logs = args[args.index('--logs') + 1] if '--logs' in args else None
    gen = args[args.index('--gen') + 1] if '--gen' in args else None
    path = next((a for a in args if a.endswith('.toml')), os.path.join(TOP, 'sessions', '2026-12-20-epyc-9754-dentry-final.toml'))
    s, host, x, dropped, queue, logs = load(path, logs, gen)
    boots = x.boots
    first = min((b['begin'] for b in boots), default='?')
    last = max((b['begin'] for b in boots), default='?')
    print('# %s\n' % s['title'])
    print('Session `%s`, %d of %d boots in the tables, the first began %s and the last %s by %s. Kernels: %s. '
          'Placements: %s. Every image %d boots (%d rounds). Built on the machine with metal-build.sh and its config.common '
          '(%s). From the logs in `%s` by '
          '`table.py`.\n' % (
              os.path.splitext(os.path.basename(path))[0], len(boots), len(queue), first, last, s.get('clock', 'the machine\'s clock'),
              '; '.join('%s %s' % (k['label'], k['ref'][:12]) for k in s['kernel']),
              '; '.join('%s: %s' % (p['name'], p['what']) for p in s['placement']), s['rounds'], s['rounds'], host['config'],
              os.path.relpath(logs, TOP) if logs.startswith(TOP) else logs))
    print('How a row is computed: a run gives one value; a boot\'s value is the mean of its runs of that case; an image (one '
          'kernel in one code placement) is the mean of its boots; the main number of a kernel is the mean of its four '
          'images ("over placements", n = 4 images), its standard error the standard deviation of the four divided by '
          'the square root of 4. A difference between two kernels is the difference of those means, its standard error '
          'the root of the sum of the two squared standard errors, in % of mainline\'s mean. "Over boots" next to it '
          'takes the 8 boots of a kernel as the unit instead.\n')
    x.summary()
    x.main()
    x.nulls()
    x.kaslr()
    x.levels()
    x.slow()
    x.placements()
    x.perfstat()
    x.appendix(dropped)


if __name__ == '__main__':
    main()
