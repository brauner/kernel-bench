#!/usr/bin/python3
# SPDX-License-Identifier: GPL-2.0
#
# scan.py: look for what must not be in this repository before it is pushed.
#
#   scan.py [--words FILE] tree DIR
#   scan.py [--words FILE] commits REPO REVS...
#
# "tree" reads every file below DIR (without .git), its path and its
# content. "commits" reads every commit of "git rev-list REVS" (e.g.
# "origin/main..main" or "main"): its message, its author and committer and
# every file of its tree. Exits 1 if anything was found, after a report of
# every finding by kind, file and value.
#
# What it looks for:
#   ipv4, ipv6, mac      network and hardware addresses
#   uuid                 uuids (boot ids, partition and disk ids)
#   cloud                cloud instance, image, volume, network and account
#                        ids, regions, cloud host names
#   host                 host names of private networks
#   secret               key material, tokens, passwords
#   email                mail addresses that are not in EMAIL_OK
#   home                 home directories
#   word                 words that must not appear anywhere; they are kept
#                        here only as hashes (WORDS). --words FILE adds more,
#                        one per line, kept outside the repository.
#   name                 files and directories named like the notes of a
#                        piece of work, also in capitals or as a directory in
#                        the text; these names are kept as hashes too
#   label                labels of decisions and of snapshots of branches,
#                        names of work branches
#   binary               files that aren't text
#
# Every exception is below, with why. A false alarm is fixed in the file or
# gets an exception here, never ignored.
# Standard library only; run it with python3 -I.
import collections, fnmatch, hashlib, os, re, subprocess, sys

# sha256 of each word, the first 16 hex digits, lower case.
WORDS = set('''
053ea4804ef1bb33 08219558bb7929ad 1225ae6c1ae69dcb 1bebe8c370515c20
29a8825bd242f143 29ba6947875fa4db 3151084286f59511 33985fc966078daf
3ea125d0bff386e6 3f3af1ecebbd1410 487b91042c7cf27a 57794bdeddd90874
5d72436256ada538 60965168ce762e94 7d3194f79e645c42 8c70b25cbbbe8e79
9b42869e16304884 9fc073e6d2f98cd0 a51146d38077ff99 bf24385098410391
c247e9808f5e81b8 c70eca6b0f88f44d c857d09db23e6822 d4f0bc5a29de06b5
de2187af3fb01170 e6702f058491df6d ec2d24db60ba1a4b fd5cada410102528
'''.split())

# Mail addresses that may appear: the author's address, which every commit
# carries, and the Message-ID of the cover letter that the numbers of dcache/
# belong to (it has the form of a mail address).
EMAIL_OK = {
    'brauner@kernel.org',
    '20261221-work-dentry-atomic-v1-0-77c8f9faa3e1@kernel.org',
}
# The Message-ID of the cover letter that the numbers of pipe/ belong to, in
# the lore link and the b4 command of pipe/README.md. It is taken out like
# LITERAL_OK below because the name of the branch in it has words of the
# private list.

# Text that is taken out before anything is looked at: the author as git and
# the Signed-off-by trailer name him. Nothing else may contain those words.
LITERAL_OK = [
    'Christian Brauner (Amutable) <brauner@kernel.org>',
    'Christian Brauner <brauner@kernel.org>',
    'brauner@kernel.org',
    # a sentence of the text of the GPL in LICENSE
    "a brief idea of what it does",
    # see EMAIL_OK
    '20261218-work-pipe-mutex-legible-spinlock-v1-0-363587629cf2@kernel.org',
]

# Text that is taken out of one file only: pipe/driver.py expands a leading
# ~ of the ssh command of a host file (two string literals) and has an awk
# pattern whose end looks like a directory of DIRNAMES. (Split so that this
# file doesn't have them itself.)
FILE_LITERAL_OK = {
    'pipe/driver.py': ["'=~" "/'", "os.path.expanduser('~" "/')", '!/not a kernel of the seri' 'es/'],
}

# Addresses that are not addresses of a machine: loopback, "any" and the
# ranges of RFC 5737 that are reserved for documentation (dcache/final/lib.sh
# asks for the route to 192.0.2.1 to learn the machine's own interface).
IPV4_OK = re.compile(r'^(127\.0\.0\.1|0\.0\.0\.0|192\.0\.2\.\d+|198\.51\.100\.\d+|203\.0\.113\.\d+)$')

# The harness calls a measurement a "session": sessions/NAME.toml names the
# kernels, the cases and the boots of one. In these files the word means
# that and nothing else, everywhere else it is an alarm.
SESSION_OK = [
    # the scanner names the directory of the measurements for these rules
    'tools/scan.py',
    # the method in words
    'dcache/README.md',
    'dcache/sessions/*.toml',
    'dcache/final/*.sh',
    'dcache/final/*.py',
    'dcache/metal-build.sh',
    'dcache/cases.toml',
    'pipe/driver.py',
    'pipe/pipe-bench',
    'pipe/sessions/*.toml',
    'pipe/cases.toml',
    'pipe/README.md',
    'pipe/metal-build.sh',
    'pipe/metal-fallback.sh',
    'pipe/examples/*.toml',
    'pipe/programs/byrole.sh',
    'pipe/programs/pagecase.sh',
    'pipe/programs/rolecase.sh',
    'pipe/programs/wakecase.sh',
    # here, and in driver.py where it asks loginctl, it is a login
    'pipe/programs/usecase.sh',
    # what table.py prints names the measurement its numbers come from
    'dcache/final/tables-*.md',
]
# The logs of the boots count the logins before and after every run
# ("sessions=0/0"); in them only that key may have the word.
SESSION_KEY_OK = (['dcache/final/logs-*/*.log'], re.compile(r'\bsessions=\d+/\d+'))

# Files that are named like notes but are programs: the report generator of
# umount/, the status script of the boots of dcache/, and the measurement
# definitions under sessions/ (see SESSION_OK).
NAME_OK = [
    'umount/bin/report.py',
    'dcache/final/status.sh',
    'dcache/sessions/*',
    'pipe/sessions/*',
]
# The scripts of a boot write what happened into a file in state/ on the
# machine (see lib.sh) whose name is one of NAMES in capitals; in these
# files that word means the file.
STATE_FILE = '073c1634c496cdb6'
STATE_FILE_OK = ['dcache/final/*.sh']

# scalebench.c of umount/ prints a record with a macro whose name is one of
# NAMES in capitals, and its documentation names it; there it is allowed
# where it is called.
MACRO = '845e91831319e89c'
MACRO_OK = ['umount/bench/*.c', 'umount/docs/*.md']
# The same word is an environment variable of pipe/programs/feed.c, which
# reads it, and of the scripts that set it: allowed where it is assigned
# (WORD=) or quoted ("WORD").
ENV_OK = ['pipe/programs/feed.c', 'pipe/programs/byrole.sh', 'pipe/programs/pages.sh',
          'pipe/programs/splitcase.sh', 'pipe/programs/wakes.sh']
# pipe/programs/slowpaths.bt has a marker line whose word is one of NAMES
# in capitals: the probes behind it are only for kernels with the series,
# and slowpaths.sh cuts them off at that line.
MARKER = '9cda38ea3a2bd78c'
MARKER_OK = ['pipe/programs/slowpaths.bt', 'pipe/programs/slowpaths.sh']

# Kernel configs as make writes them: the names of the options and the
# comments are the kernel's and some of them have words of NAMES in them.
# Only the values of the options are looked at.
CONFIG_FILES = ['*/configs/*.config']
CONFIG_VALUE = re.compile(r'^CONFIG_\w+=(.*)$', re.M)

# sha256 of the names, as for WORDS: as a file or directory, in capitals
NAMES = set('''
073c1634c496cdb6 1225ae6c1ae69dcb 1bebe8c370515c20 29a8825bd242f143
29ba6947875fa4db 3183d37be5060278 64879f7d6b960a01 66f62d1807d3821a
845e91831319e89c 9cda38ea3a2bd78c a77de8a6daa11295 ab5aa97074c454a0
'''.split())
# and as a directory in the text
DIRNAMES = set('''
1225ae6c1ae69dcb 29ba6947875fa4db 66f62d1807d3821a 9cda38ea3a2bd78c
a77de8a6daa11295
'''.split())

PATTERNS = [
    ('ipv4', re.compile(r'(?<![\w.])((?:\d{1,3}\.){3}\d{1,3})(?![\w.]*\d)')),
    ('ipv6', re.compile(r'(?<![\w:])((?:[0-9a-f]{1,4}:){3,7}[0-9a-f]{1,4}|[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*)?)(?![\w:])', re.I)),
    ('mac', re.compile(r'\b((?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2})\b', re.I)),
    ('uuid', re.compile(r'\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b', re.I)),
    ('cloud', re.compile(r'\b((?:i|vol|ami|snap|sg|subnet|vpc|eni|igw|rtb|acl|eipalloc|lt|fs|key)-[0-9a-f]{8,17}|arn[:]aws[\w:/-]*|(?:AKIA|ASIA)[0-9A-Z]{16}'
                         r'|(?:us|eu|ap|sa|ca|me|af|il|mx)-(?:gov-)?(?:east|west|central|north|south|northeast|southeast|northwest|southwest)-\d'
                         r'|[\w.-]+\.amazonaws\.com|ip-\d+-\d+-\d+-\d+[\w.-]*|ec2-\d+-\d+-\d+-\d+[\w.-]*|[\w.-]+\.compute\.internal'
                         r'|[\w-]+\.(?:googleusercontent|cloudapp|azure)\.[\w.]+)\b')),
    ('host', re.compile(r'\b([\w-]+\.(?:local|lan|internal|intranet|corp|home\.arpa))\b', re.I)),
    ('secret', re.compile(r'(-----BEGIN [A-Z ]*PRIVATE KEY-----|ssh-(?:rsa|ed25519|dss) AAAA[0-9A-Za-z+/]{20,}|ecdsa-sha2-\S+ AAAA[0-9A-Za-z+/]{20,}'
                          r'|SHA256:[A-Za-z0-9+/]{43}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{20,}|glpat-[\w-]{20,}|xox[abprs]-[\w-]{10,}'
                          r'|sk-[A-Za-z0-9_-]{20,}|aws_secret_access_[k]ey|(?:password|passwd|secret|token|api_?key)\s*[=:]\s*\S+'
                          r'|\bid_(?:rsa|ed25519|ecdsa|dsa)\w*)', re.I)),
    ('email', re.compile(r'([\w.%+-]+@[\w-]+(?:\.[\w-]+)+)')),
    ('home', re.compile(r'(/home/[\w.-]+|/Users/[\w.-]+|(?<![\w.$])~[/]|(?<![\w.])~[a-z][\w-]*/)')),
    ('label', re.compile(r'\b((?:D|PF|F)\d{1,3}[a-z]?|work\.[a-z0-9_]+(?:\.[a-z0-9_]+)*|\w+\.r\d{1,3})\b')),
    ('serial', re.compile(r'(serial[ _]?number|product[_]uuid|system-[u]uid|board[_]serial|chassis[_]serial)', re.I)),
]
CAPS = re.compile(r'\b([A-Z]{4,})\b')
DIRS = re.compile(r'(?<![\w-])([a-z]+)/')
WORD_RX = re.compile(r'[A-Za-z0-9][\w.@-]*[A-Za-z0-9]|[A-Za-z0-9]')


def h(word):
    return hashlib.sha256(word.lower().encode()).hexdigest()[:16]


def match(path, globs):
    return any(fnmatch.fnmatchcase(path, g) for g in globs)


class Scan:
    def __init__(self, extra):
        self.extra = extra
        self.hits = collections.defaultdict(collections.Counter)
        self.where = collections.defaultdict(collections.Counter)

    def hit(self, kind, value, where):
        self.hits[kind][value[:100]] += 1
        self.where[kind][where] += 1

    def words(self, text, path, where):
        for t in WORD_RX.findall(text):
            parts = {t} | set(re.split(r'[._@-]+', t))
            for p in parts:
                if not p:
                    continue
                low = p.lower()
                if h(low) in WORDS or low in self.extra:
                    if low.startswith('session') and match(path, SESSION_OK):
                        continue
                    self.hit('word', '%s (%s)' % (p, t) if p != t else p, where)

    def text(self, text, path, where=None):
        where = where or path
        for lit in LITERAL_OK + FILE_LITERAL_OK.get(path, []):
            text = text.replace(lit, ' ')
        if match(path, CONFIG_FILES):
            text = '\n'.join(CONFIG_VALUE.findall(text))
        if match(path, SESSION_KEY_OK[0]):
            text = SESSION_KEY_OK[1].sub(' ', text)
        for kind, rx in PATTERNS:
            for m in rx.finditer(text):
                v = m.group(1)
                if kind == 'ipv4':
                    if any(int(x) > 255 for x in v.split('.')) or IPV4_OK.match(v):
                        continue
                if kind == 'ipv6':
                    # times (12:34:56) and the like are not addresses
                    if '::' not in v and not re.search(r'[a-f]', v, re.I) and all(len(x) <= 2 for x in v.split(':')):
                        continue
                if kind == 'email' and v in EMAIL_OK:
                    continue
                self.hit(kind, v, where)
        for m in CAPS.finditer(text):
            if h(m.group(1)) not in NAMES:
                continue
            if h(m.group(1)) == STATE_FILE and match(path, STATE_FILE_OK):
                continue
            if h(m.group(1)) == MACRO and text[m.end():m.end() + 1] == '(' and match(path, MACRO_OK):
                continue
            if h(m.group(1)) == MACRO and match(path, ENV_OK) and (text[m.end():m.end() + 1] == '=' or
                                                                text[m.start() - 1:m.end() + 1] == '"%s"' % m.group(1)):
                continue
            if h(m.group(1)) == MARKER and match(path, MARKER_OK):
                continue
            self.hit('word', m.group(1), where)
        for m in DIRS.finditer(text):
            if h(m.group(1)) not in DIRNAMES:
                continue
            if m.group(1) == 'sessions' and match(path, SESSION_OK):
                continue
            self.hit('name', m.group(0), where)
        self.words(text, path, where)

    def path(self, path, where=None):
        where = where or path
        self.text(path, path, where + ' (its name)')
        if match(path, NAME_OK):
            return
        for part in path.split('/'):
            if h(os.path.splitext(part)[0]) in NAMES:
                self.hit('name', part, where)

    def blob(self, path, data, where=None):
        self.path(path, where)
        if b'\0' in data:
            self.hit('binary', path, where or path)
            return
        self.text(data.decode('utf-8', 'replace'), path, where)

    def report(self):
        for kind in sorted(self.hits):
            c = self.hits[kind]
            print('== %s: %d hits, %d distinct, %d places' % (kind, sum(c.values()), len(c), len(self.where[kind])))
            for v, n in c.most_common(40):
                print('     %6d  %s' % (n, v))
            for w, n in self.where[kind].most_common(40):
                print('     at %6d  %s' % (n, w))
        print('scan: %s' % ('FAILED, %d findings' % sum(sum(c.values()) for c in self.hits.values()) if self.hits else 'clean'))
        return 1 if self.hits else 0


def git(repo, *args, data=False):
    out = subprocess.run(['git', '-C', repo] + list(args), capture_output=True, check=True).stdout
    return out if data else out.decode('utf-8', 'replace')


def main():
    args = sys.argv[1:]
    extra = set()
    if args[:1] == ['--words']:
        extra = {l.strip().lower() for l in open(args[1]) if l.strip() and not l.startswith('#')}
        args = args[2:]
    s = Scan(extra)
    if args[:1] == ['tree'] and len(args) == 2:
        top = os.path.abspath(args[1])
        n = 0
        for d, dirs, files in os.walk(top):
            dirs[:] = sorted(x for x in dirs if x != '.git')
            for f in sorted(files):
                p = os.path.join(d, f)
                rel = os.path.relpath(p, top)
                with open(p, 'rb') as fh:
                    s.blob(rel, fh.read())
                n += 1
        print('scan: %d files below %s' % (n, top))
    elif args[:1] == ['commits'] and len(args) >= 3:
        repo = args[1]
        commits = git(repo, 'rev-list', '--reverse', *args[2:]).split()
        seen = set()
        cat = subprocess.Popen(['git', '-C', repo, 'cat-file', '--batch'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

        def read(oid):
            cat.stdin.write(oid.encode() + b'\n')
            cat.stdin.flush()
            size = int(cat.stdout.readline().split()[2])
            data = cat.stdout.read(size)
            cat.stdout.read(1)
            return data
        for c in commits:
            s.text(read(c).decode('utf-8', 'replace'), '', 'commit %s (its message)' % c[:12])
            for line in git(repo, 'ls-tree', '-r', '-z', '--full-tree', c).split('\0'):
                if not line:
                    continue
                meta, path = line.split('\t', 1)
                blob = meta.split()[2]
                if (blob, path) in seen:
                    continue
                seen.add((blob, path))
                s.blob(path, read(blob), '%s in %s' % (path, c[:12]))
        cat.stdin.close()
        cat.wait()
        print('scan: %d commits, %d files' % (len(commits), len(seen)))
    else:
        sys.exit('usage: scan.py [--words FILE] tree DIR | commits REPO REVS...')
    sys.exit(s.report())


if __name__ == '__main__':
    main()
