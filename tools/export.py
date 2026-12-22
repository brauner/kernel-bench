#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0
#
# export.py ALLOWLIST RULES OUT: copy the files that ALLOWLIST names from the
# git repositories it names, at the commits it names, into OUT, and apply
# RULES to them on the way. Nothing that ALLOWLIST doesn't name is copied.
#
# ALLOWLIST, one entry per line, "#" starts a comment:
#   source NAME GITDIR COMMIT      a repository and the commit to read
#   NAME PATH DEST [FILTER...]     the file PATH of NAME at its commit goes
#                                  to OUT/DEST, through the FILTERs first
# FILTERs:
#   toml-keys=A,B,...    keep only the top-level lines "A = ..." of a TOML
#                        file, nothing else
#   toml-ids=FILE        keep only the tables ([[case]], [[many]] and
#                        [group.X]) of a TOML file whose id (or X) is a line
#                        of FILE, and the comment at the top of the file
#
# RULES, one per line, fields separated by tabs, "#" starts a comment:
#   ID  GLOB  REGEX  REPLACEMENT  WHY
# Every rule is applied with re.sub() (multiline) to every copied file whose
# DEST matches GLOB, in the order of the file. REPLACEMENT may use \1 and
# \n. A rule that changes nothing is reported.
#
# Prints every file, every rule with the number of places it changed, and
# writes the same to OUT.counts next to OUT. Standard library only; run it
# with python3 -I.
import collections, fnmatch, os, re, shutil, subprocess, sys


def read_rules(path):
    rules = []
    for n, line in enumerate(open(path), 1):
        if not line.strip() or line.startswith('#'):
            continue
        f = line.rstrip('\n').split('\t')
        if len(f) != 5:
            sys.exit('%s:%d: %d fields, not 5' % (path, n, len(f)))
        rid, glob, rx, rep, why = f
        rep = rep.replace('\\n', '\n').replace('\\t', '\t')
        rules.append((rid, glob, re.compile(rx, re.M), rep, why))
    return rules


def toml_keys(text, keys):
    out = []
    for line in text.split('\n'):
        m = re.match(r'^(\w+)\s*=', line)
        if line.startswith('['):
            break
        if m and m.group(1) in keys:
            out.append(line)
    return '\n'.join(out) + '\n'


def toml_ids(text, ids):
    lines = text.split('\n')
    head, blocks, cur = [], [], None
    for line in lines:
        if line.startswith('[[') or line.startswith('[group.'):
            cur = [line]
            blocks.append(cur)
        elif cur is None:
            head.append(line)
        else:
            cur.append(line)
    out = list(head)
    kept = dropped = 0
    for b in blocks:
        if b[0].startswith('[group.'):
            key = b[0][len('[group.'):].rstrip(']')
        else:
            key = next((re.match(r'id = "(.*)"', l).group(1) for l in b if l.startswith('id = ')), None)
        if key in ids:
            out += b
            kept += 1
        else:
            dropped += 1
    return '\n'.join(out), kept, dropped


def main():
    allow, rulesf, out = sys.argv[1:4]
    rules = read_rules(rulesf)
    sources, entries = {}, []
    for n, line in enumerate(open(allow), 1):
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        f = line.split()
        if f[0] == 'source':
            sources[f[1]] = (f[2], f[3])
        else:
            entries.append((n, f[0], f[1], f[2], f[3:]))
    if os.path.exists(out):
        shutil.rmtree(out)
    counts = collections.Counter()
    filt = collections.Counter()
    log = []
    for n, src, path, dest, filters in entries:
        repo, commit = sources[src]
        data = subprocess.run(['git', '-C', repo, 'show', '%s:%s' % (commit, path)], capture_output=True, check=True).stdout
        mode = subprocess.run(['git', '-C', repo, 'ls-tree', commit, '--', path], capture_output=True, text=True, check=True).stdout.split()[0]
        text = data.decode('utf-8')
        for fl in filters:
            k, v = fl.split('=', 1)
            if k == 'toml-keys':
                before = text.count('\n')
                text = toml_keys(text, set(v.split(',')))
                filt['toml-keys (lines dropped)'] += before - text.count('\n')
            elif k == 'toml-ids':
                ids = {l.strip() for l in open(os.path.join(os.path.dirname(allow), v)) if l.strip() and not l.startswith('#')}
                text, kept, dropped = toml_ids(text, ids)
                filt['toml-ids (tables kept)'] += kept
                filt['toml-ids (tables dropped)'] += dropped
            else:
                sys.exit('%s:%d: no filter %s' % (allow, n, k))
        for rid, glob, rx, rep, why in rules:
            if fnmatch.fnmatchcase(dest, glob):
                text, k = rx.subn(rep, text)
                counts[rid] += k
        p = os.path.join(out, dest)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, 'w') as fh:
            fh.write(text)
        os.chmod(p, 0o755 if mode == '100755' else 0o644)
        log.append('file %s:%s -> %s%s' % (src, path, dest, ' [%s]' % ' '.join(filters) if filters else ''))
    for k, v in sorted(filt.items()):
        log.append('filter %s: %d' % (k, v))
    for rid, glob, rx, rep, why in rules:
        log.append('rule %s: %d places%s  (%s)' % (rid, counts[rid], '  !! UNUSED' if not counts[rid] else '', why))
    log.append('%d files' % len(entries))
    print('\n'.join(log))
    with open(out.rstrip('/') + '.counts', 'w') as fh:
        fh.write('\n'.join(log) + '\n')


if __name__ == '__main__':
    main()
