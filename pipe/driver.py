# SPDX-License-Identifier: GPL-2.0
"""The part of pipe-bench that builds the kernels and boots them.

A session file says what to run (kernels as git refs, cases, boots, seconds,
which guest), a host file says where and how on this machine (CPUs, memory
nodes, the reservation, when the machine is quiet enough). Nothing else is
looked at, so the same two files give the same procedure.

One boot of a kernel runs every case of the session once. A round boots every
kernel once, each round starts with the next one. Rules for a boot:

  before   the CPUs of [quiet] have to be less than before_per_mille busy over
           before_seconds. Otherwise wait, wait_seconds at most, then the
           session ends: the machine isn't quiet.
  during   if those CPUs that aren't the guest's were more than
           during_per_mille busy while the guest ran, the boot is done again,
           tries times at most, then it is dropped and the table has one boot
           less for this kernel.
  failure  a guest that doesn't get to its end, or whose virtual CPUs could not
           be pinned, ends the session. Nothing is started again by itself.

A host file with metal = true is a machine of its own that is reached with
ssh (class Metal): every boot of a kernel is a kexec of the machine, the
cases run on it directly and the raw logs come back after every boot.
"""
import fcntl
import hashlib
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import tomllib

AGAIN = 'mainline again'


def cpus(text):
    out = []
    for part in filter(None, text.replace(' ', '').split(',')):
        a, _, b = part.partition('-')
        out += range(int(a), int(b or a) + 1)
    return out


def cpu_list(nums):
    nums, out = sorted(set(nums)), []
    for n in nums:
        if out and n == out[-1][1] + 1:
            out[-1][1] = n
        else:
            out.append([n, n])
    return ','.join('%d' % a if a == b else '%d-%d' % (a, b) for a, b in out)


def slug(label):
    return re.sub(r'[^a-z0-9.]+', '-', label.lower()).strip('-.')


def now():
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())


class Session:
    def __init__(self, top, version, session, session_path, host, host_path):
        self.top, self.version = top, version
        self.s, self.session_path = session, session_path
        self.host, self.host_path = host, host_path
        self.name = os.path.splitext(os.path.basename(session_path))[0]
        self.work = host.get('workdir', top)
        self.raw = os.path.join(self.work, 'raw', self.name)
        self.bin = os.path.join(self.work, 'bin', re.sub(r'\W+', '-', version))
        self.repo = os.path.expanduser(host['kernel_repo'])
        self.config = os.path.join(top, 'configs', session.get('config', 'debian-guest.config'))
        self.records = None
        # The session is over at that time (seconds since 1970), None: whenever.
        self.until = None
        self.boots_done = 0
        self.resume = False
        self.longest = session.get('boot_estimate', 300)
        # Where the scripts that run the cases find the programs and the case list.
        self.remote_bin, self.remote_raw = self.bin, self.raw

    def say(self, text):
        print('%s %s' % (now(), text), flush=True)
        if self.records:
            self.records.write('%s %s\n' % (now(), text))
            self.records.flush()

    # --- kernels -------------------------------------------------------------------
    def git(self, *args):
        return subprocess.run(('git', '-C', self.repo) + args, capture_output=True, text=True, check=True).stdout.strip()

    def built_from(self, ref):
        """What a kernel is built from: the commit that ref names. Or a tree, for a
        kernel with a patch that must not become a commit. The [kernels] of the
        host file and kernels/NAME/commit on a machine name it the same way, and so
        does the directory of a kernel that is built here."""
        for kind in ('commit', 'tree'):
            r = subprocess.run(('git', '-C', self.repo, 'rev-parse', '--verify', '--quiet', '%s^{%s}' % (ref, kind)), capture_output=True, text=True)
            if not r.returncode:
                return r.stdout.strip()
        sys.exit('%s is no commit and no tree in %s' % (ref, self.repo))

    def kernel_dir(self, ref):
        with open(self.config, 'rb') as f:
            key = hashlib.sha256(f.read()).hexdigest()[:8]
        top = self.host.get('kernel_dir', os.path.join(self.work, 'kernels'))
        return os.path.join(top, '%s-%s' % (self.built_from(ref)[:12], key))

    def build(self):
        b = self.host.get('build', {})
        prefix = []
        if b.get('nodes'):
            prefix += ['numactl', '--membind=' + b['nodes']]
        if b.get('cpus'):
            prefix += ['taskset', '-c', b['cpus']]
        jobs = len(cpus(b['cpus'])) if b.get('cpus') else os.cpu_count()
        for k in self.kernels():
            d = self.kernel_dir(k['ref'])
            if os.path.exists(os.path.join(d, 'bzImage')):
                continue
            # A tree, for a kernel with a patch that must not become a commit, see built_from().
            commit = self.built_from(k['ref'])
            tmp = os.path.join(b.get('dir', os.path.join(self.work, 'build')), 'pipe-bench-' + os.path.basename(d))
            lock = None
            if b.get('lock'):
                lock = open(b['lock'], 'a')
                fcntl.flock(lock, fcntl.LOCK_EX)
            while b.get('min_free_gb') and self.free_gb(b.get('nodes')) < b['min_free_gb']:
                time.sleep(30)
            self.say('building %s (%s)' % (k['label'], commit))
            shutil.rmtree(tmp, ignore_errors=True)
            os.makedirs(os.path.join(tmp, 'src'))
            os.makedirs(os.path.join(tmp, 'out'))
            out = os.path.join(tmp, 'out')
            with open(os.path.join(tmp, 'log'), 'w') as log:
                archive = subprocess.Popen(['git', '-C', self.repo, 'archive', commit], stdout=subprocess.PIPE)
                # -m: commit dates in the future confuse make
                subprocess.run(prefix + ['tar', '-x', '-m', '-C', os.path.join(tmp, 'src')], stdin=archive.stdout, check=True)
                if archive.wait():
                    sys.exit('git archive failed')
                shutil.copy(self.config, os.path.join(out, '.config'))
                make = prefix + ['make', '-C', os.path.join(tmp, 'src'), 'O=' + out]
                for target in (['olddefconfig'], ['-s', '-j%d' % jobs, 'bzImage']):
                    if subprocess.run(make + target, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode:
                        sys.exit('%s does not build: %s' % (k['label'], os.path.join(tmp, 'log')))
                    if target == ['olddefconfig']:
                        self.check_required(os.path.join(out, '.config'))
            os.makedirs(d, exist_ok=True)
            for name in ('System.map', '.config'):
                shutil.copy(os.path.join(out, name), d)
            with open(os.path.join(d, 'commit'), 'w') as f:
                f.write(commit + '\n')
            shutil.copy(os.path.join(out, 'arch/x86/boot/bzImage'), os.path.join(d, 'bzImage.new'))
            os.rename(os.path.join(d, 'bzImage.new'), os.path.join(d, 'bzImage'))
            shutil.rmtree(tmp, ignore_errors=True)
            if lock:
                lock.close()
            self.say('built %s: %s' % (k['label'], d))
        self.same_config()

    def check_required(self, path):
        """The options that the config file names with "# require:" are on."""
        with open(self.config) as f:
            need = re.findall(r'^# require: (CONFIG_\S+)$', f.read(), re.M)
        with open(path) as f:
            have = set(f.read().split('\n'))
        missing = [o for o in need if o not in have]
        if missing:
            sys.exit('%s: these options did not take: %s' % (os.path.basename(self.config), ' '.join(missing)))

    def free_gb(self, nodes):
        """Free memory and page cache on these NUMA nodes."""
        kb = 0
        for n in cpus(nodes) if nodes else [int(d[4:]) for d in os.listdir('/sys/devices/system/node') if re.match(r'^node\d+$', d)]:
            with open('/sys/devices/system/node/node%d/meminfo' % n) as f:
                for line in f:
                    m = re.match(r'^Node \d+ (?:MemFree|Active\(file\)|Inactive\(file\)):\s+(\d+) kB', line)
                    if m:
                        kb += int(m.group(1))
        return kb / 1048576

    def same_config(self):
        """The kernels may only differ in options that one of them doesn't know."""
        conf = {}
        for k in self.kernels():
            with open(os.path.join(self.kernel_dir(k['ref']), '.config')) as f:
                c = {}
                for line in f:
                    m = re.match(r'^(CONFIG_\w+)=(.*)$|^# (CONFIG_\w+) is not set$', line.strip())
                    if m:
                        c[m.group(1) or m.group(3)] = m.group(2) or 'n'
            conf[k['label']] = c
        first = self.s['kernel'][0]['label']
        for label, c in conf.items():
            differ = [o for o in c if o in conf[first] and c[o] != conf[first][o]]
            if differ:
                sys.exit('%s and %s are configured differently: %s' % (first, label, ' '.join(differ[:20])))
            only = sorted(set(c) ^ set(conf[first]))
            if only:
                self.say('%s: options only one of the kernels knows: %s' % (label, ' '.join(only)))

    def programs(self):
        if os.path.exists(os.path.join(self.bin, 'ok')):
            return
        os.makedirs(self.bin, exist_ok=True)
        for name in sorted(os.listdir(os.path.join(self.top, 'programs'))):
            src = os.path.join(self.top, 'programs', name)
            if name.endswith('.c'):
                subprocess.run(['gcc', '-O2', '-Wall', '-pthread', '-o', os.path.join(self.bin, name[:-2]), src], check=True)
            elif name.endswith(('.sh', '.bt', '.py')):
                shutil.copy(src, self.bin)
        open(os.path.join(self.bin, 'ok'), 'w').close()

    # --- one boot ---------------------------------------------------------------------
    def left(self):
        return self.until - time.time() if self.until else float('inf')

    def stat(self, which):
        busy = idle = 0
        with open('/proc/stat') as f:
            for line in f:
                t = line.split()
                if re.match(r'^cpu\d+$', t[0]) and int(t[0][3:]) in which:
                    v = [int(x) for x in t[1:9]]
                    busy += v[0] + v[1] + v[2] + v[5] + v[6] + v[7]
                    idle += v[3] + v[4]
        return busy, idle

    def per_mille(self, a, b):
        busy, total = b[0] - a[0], (b[0] - a[0]) + (b[1] - a[1])
        return round(1000 * busy / total) if total else 0

    def wait_quiet(self):
        q = self.host.get('quiet')
        if not q:
            return True
        which, waited = set(cpus(q['cpus'])), 0
        while True:
            a = self.stat(which)
            time.sleep(q['before_seconds'])
            busy = self.per_mille(a, self.stat(which))
            if busy < q['before_per_mille']:
                if waited:
                    self.say('waited %d s for the CPUs to be quiet' % waited)
                return True
            waited += q['before_seconds']
            if waited >= q['wait_seconds'] or self.left() < 0:
                self.say('the CPUs are still %d per mille busy after %d s' % (busy, waited))
                return False

    def root(self, text, path):
        subprocess.run(['sudo', '-n', 'tee', path], input=text, text=True, stdout=subprocess.DEVNULL, check=True)

    def partition(self, on):
        g = self.guest
        if not g.get('partition'):
            return True
        cg = g['partition']
        if on:
            for other in self.host.get('other_partitions', []):
                if os.path.isdir(other):
                    self.say('%s is on, not touching it' % other)
                    return False
            subprocess.run(['sudo', '-n', 'mkdir', '-p', cg], check=True)
            self.root(g['cpus'] + (',' + g['siblings'] if g.get('siblings') else ''), cg + '/cpuset.cpus')
            self.root(g['nodes'], cg + '/cpuset.mems')
            self.root('root', cg + '/cpuset.cpus.partition')
            with open(cg + '/cpuset.cpus.partition') as f:
                return f.read().strip() == 'root'
        if not os.path.isdir(cg):
            return True
        for _ in range(20):
            with open(cg + '/cgroup.procs') as f:
                if not f.read().strip():
                    self.root('member', cg + '/cpuset.cpus.partition')
                    return subprocess.run(['sudo', '-n', 'rmdir', cg]).returncode == 0
            time.sleep(0.5)
        return False

    def children(self, pid):
        out = []
        for p in os.listdir('/proc'):
            if p.isdigit():
                try:
                    with open('/proc/%s/stat' % p) as f:
                        ppid = int(f.read().rsplit(')', 1)[1].split()[1])
                except (OSError, IndexError, ValueError):
                    continue
                if ppid == pid:
                    out += [int(p)] + self.children(int(p))
        return out

    def host_cpu(self, vcpu):
        g = self.guest
        first, second = cpus(g['cpus']), cpus(g.get('siblings', ''))
        if g.get('smt'):
            return (first if vcpu % 2 == 0 else second)[vcpu // 2]
        return first[vcpu]

    def pin(self, pid):
        """Every virtual CPU to a host CPU of its own, once qemu has them all."""
        want = self.guest['vcpus']
        for _ in range(240):
            time.sleep(0.5)
            for p in self.children(pid):
                try:
                    with open('/proc/%d/comm' % p) as f:
                        if not f.read().startswith('qemu-system'):
                            continue
                    threads = {}
                    for t in os.listdir('/proc/%d/task' % p):
                        with open('/proc/%d/task/%s/comm' % (p, t)) as f:
                            m = re.match(r'^CPU (\d+)/KVM$', f.read().strip())
                            if m:
                                threads[int(m.group(1))] = int(t)
                except OSError:
                    continue
                if len(threads) == want:
                    for v, t in threads.items():
                        os.sched_setaffinity(t, {self.host_cpu(v)})
                    return True
        return False

    def vm_command(self, kernel, script, n):
        g, opts = self.guest, []
        threads = 2 if g.get('smt') else 1
        cores = g['vcpus'] // threads
        dies = cores // g['l3_cores']
        opts += ['-smp', '%d,sockets=1,dies=%d,cores=%d,threads=%d' % (g['vcpus'], dies, g['l3_cores'], threads)]
        opts += ['-name', 'virtme-ng,debug-threads=on']
        if g['vcpus'] > 254:
            opts += ['-machine', 'q35,kernel-irqchip=split', '-device', 'intel-iommu,intremap=on,eim=on']
        append = 'panic=-1 oops=panic softlockup_panic=0 hung_task_panic=0 ' + self.s.get('append', self.host.get('append', 'nopvspin'))
        cmd = ['numactl', ('--interleave=' if '-' in g['nodes'] or ',' in g['nodes'] else '--membind=') + g['nodes'],
               'taskset', '-c', g['cpus'] + (',' + g['siblings'] if g.get('smt') else ''),
               'vng', '--force-9p', '--run', os.path.join(kernel, 'bzImage'), '--user', 'root',
               '--cpus', str(g['vcpus']), '--memory', g['memory'], '--rwdir', self.raw]
        script += ' %d' % n
        cmd += ['--qemu-opts=' + o for o in opts]
        cmd += ['--append', append, '--exec', 'bash ' + script]
        if g.get('partition'):
            cmd = ['bash', '-c', 'echo $$ | sudo -n tee %s/cgroup.procs > /dev/null && exec "$@"' % g['partition'], '_'] + cmd
        return cmd

    def boot(self, label, kernel, n):
        """True if the boot is good, False if it has to be done again. Ends the
        session on a failure."""
        log = os.path.join(self.raw, '%s-%d.log' % (slug(label), n))
        script = os.path.join(self.raw, 'guest-%s.sh' % slug(label))
        watch = set(cpus(self.host['quiet']['cpus'])) if self.host.get('quiet') else set()
        watch -= set(cpus(self.guest['cpus'])) | set(cpus(self.guest.get('siblings', '')))
        if not self.partition(True):
            self.partition(False)
            sys.exit('the partition does not come on')
        try:
            before = self.stat(watch)
            with open(log, 'w') as f:
                started = time.time()
                vm = subprocess.Popen(self.vm_command(kernel, script, n), stdin=subprocess.DEVNULL, stdout=f, stderr=subprocess.STDOUT,
                                      cwd=self.raw, start_new_session=True)
                try:
                    pinned = self.pin(vm.pid)
                    limit = max(1, min(self.s.get('boot_timeout', 1800), self.left()))
                    vm.wait(timeout=limit)
                except subprocess.TimeoutExpired:
                    f.write('\npipe-bench: the guest took longer than %d s\n' % limit)
                finally:
                    # Also when the session is told to end: the guest isn't in
                    # its cgroup, nobody else ends it.
                    if vm.poll() is None:
                        os.killpg(vm.pid, signal.SIGKILL)
                        vm.wait()
                self.longest = max(time.time() - started, self.longest if n > 1 or self.boots_done else 0)
                self.boots_done += 1
            busy = self.per_mille(before, self.stat(watch))
        finally:
            if not self.partition(False):
                self.say('the partition does not go off')
        with open(log, errors='replace') as f:
            text = f.read()
        if not pinned or not re.search(r'^DONE$', text, re.M):
            self.say('%s %d: %s' % (label, n, 'the virtual CPUs were not pinned' if not pinned else
                                    'the guest did not get to its end: ' + text.strip().split('\n')[-1][:200]))
            sys.exit(1)
        failed = re.findall(r'^CASEFAIL (\S+)', text, re.M)
        if failed:
            self.say('%s %d: cases without a value: %s' % (label, n, ' '.join(failed)))
        failed = re.findall(r'^SLOWFAIL (\S+)', text, re.M)
        if failed:
            self.say('%s %d: cases without counts: %s' % (label, n, ' '.join(dict.fromkeys(failed))))
        limit = self.host.get('quiet', {}).get('during_per_mille', 1000)
        if watch and busy > limit:
            self.say('%s %d: the rest of the machine was %d per mille busy during the boot' % (label, n, busy))
            return False
        self.say('%s %d: done, the rest of the machine was %d per mille busy' % (label, n, busy))
        return True

    # --- the session ----------------------------------------------------------------
    def write_guest(self, ids_of, cases):
        g = getattr(self, 'guest', None)
        with open(os.path.join(self.raw, 'guest.txt'), 'w') as f:
            f.write(self.host['what'].rstrip() + ' Every case %g s per boot.\n' % self.s.get('seconds', 1) if not g else 'Guest on %s: %d virtual CPUs, each %s, %s, %s. Every case %g s per boot.\n' % (
                self.host['name'], g['vcpus'],
                'on a hardware thread of its own' if g.get('smt') else 'on a core of its own' + (' with the SMT sibling idle' if g.get('siblings') else ''),
                g['what'], g['memory'].replace('G', ' GB'), self.s.get('seconds', 1)))
        with open(os.path.join(self.raw, 'what.txt'), 'w') as f:
            for label, ref in self.labels:
                f.write('%s\t%s, %s\n' % (label, self.git('rev-parse', '--short=12', ref), self.host.get('config', os.path.basename(self.config))))
        for label, ref in self.labels:
            name = slug(label)
            with open(os.path.join(self.raw, 'cases-%s.txt' % name), 'w') as f:
                for i in ids_of[label]:
                    f.write('%s %d %s\n' % (i, cases[i].get('timeout', self.s.get('case_timeout', 60)), self.command(cases[i])))
            with open(os.path.join(self.raw, 'guest-%s.sh' % name), 'w') as f:
                f.write('''#!/bin/bash
# Every case once. All output through stdout.
exec 2>&1
export SECS=%g
cd /tmp
uname -rv
%secho "GUEST cpus $(nproc) memory $(awk '/^MemTotal/ {printf "%%d", $2 / 1048576}' /proc/meminfo) GB l3 $(lscpu | awk -F: '/^L3/ {gsub(/^ +/, "", $2); print $2}')"
echo "NUMA nodes $(ls -d /sys/devices/system/node/node[0-9]* 2> /dev/null | wc -l) balancing $(cat /proc/sys/kernel/numa_balancing 2> /dev/null || echo none)"
i=/sys/devices/system/cpu
echo "IDLE driver $(cat $i/cpuidle/current_driver 2> /dev/null || echo none) governor $(cat $i/cpuidle/current_governor 2> /dev/null || echo none) states $(s=$(cat $i/cpu0/cpuidle/state*/name 2> /dev/null | tr ' \\n' '_,'); s=${s%%,}; echo ${s:-none})"
echo "SPINLOCKS $(dmesg 2> /dev/null | grep -m 1 -o 'PV spinlocks.*' || echo native)"
while read -r id t cmd; do
	[ -n "$id" ] || continue
	out=$(timeout -s KILL $t %s/$cmd 2>&1 < /dev/null)
	v=$(printf '%%s\\n' "$out" | awk '$1 == "RESULT" && !n++ {print $2, $3}')
	printf '%%s\\n' "$out" | awk -v id="$id" '$1 == "ALSO" {print "ALSO", id, $2, $3} $1 == "RAN" {$1 = "RAN " id; print}'
	if [ -n "$v" ]; then echo "CASE $id $v"; else echo "CASEFAIL $id $(printf '%%s' "$out" | grep -v '^RAN ' | tr '\\n' '|' | cut -c1-200)"; fi
done < %s/cases-%s.txt
%s%secho "KSYM _text=$(awk '$3 == "_text" {print $1; exit}' /proc/kallsyms)"
echo "KPHYS $(awk '/Kernel code/ {print $1; exit}' /proc/iomem)"
echo DONE
''' % (self.s.get('seconds', 1), 'echo "PROGRAMS $(%s/real.sh versions %s 2>&1)"\n' % (self.remote_bin, self.host.get('opt', '/nonexistent')) if any(
                    cases[i]['group'] == 'real' for i in ids_of[label]) else '', self.remote_bin, self.remote_raw, name, '' if label == AGAIN else self.slowpaths(cases) + self.cost(cases) + self.claims(cases) + self.wakecost(name), self.profile(cases)))

    def command(self, case):
        """{sources} and {opt}: where the host file says that large inputs and the
        programs that were built for this are."""
        return case['run'].replace('{sources}', self.host.get('sources', '/nonexistent')).replace('{opt}', self.host.get('opt', '/nonexistent'))

    def slowpaths(self, cases):
        """The part of the guest script for the cases in "slowpaths" of the
        session, after all timed ones, in the first slowpaths_boots boots
        (default 1): each of them once more, under slowpaths.sh. Its lines
        "SLOW {...}" become "SLOW id {...}", which pipe-bench slowpaths makes a
        table of. Not in the second mainline."""
        out = []
        for i in self.s.get('slowpaths_of', []):
            t = cases[i].get('timeout', self.s.get('case_timeout', 60))
            out.append('timeout -s KILL %d %s/slowpaths.sh %s 2>&1 < /dev/null | sed "s/^SLOW/SLOW %s/; t; s/^/SLOWFAIL %s /" | head -n 20\n' % (
                2 * t, self.remote_bin, self.command(cases[i]), i, i))
        return ''.join(['if [ "${1:-1}" -le %d ]; then\n' % self.s.get('slowpaths_boots', 1)] + out + ['fi\n']) if out else ''

    def cost(self, cases):
        """The part of the guest script for the cases in "cost" of the session, after
        all timed ones, in the first cost_boots boots (default 1): each of them
        once more with perf stat. Its lines "COST id EVENT VALUE" say how many
        cycles and context switches the tasks of the program had per MiB or per
        operation, which pipe-bench cost makes a table of. Not in the second
        mainline. "cost_events": more events for perf stat."""
        out, more = [], self.s.get('cost_events', [])
        for i in self.s.get('cost_of', []):
            # -D: without the part in which the program gets ready.
            out.append(r"""
rm -f /tmp/cost.stat /tmp/cost.result
SECS=2 timeout -s KILL %(t)d perf stat -D 600 -x, -o /tmp/cost.stat -e duration_time,cycles:u,cycles:k,context-switches%(more)s %(cmd)s 2>&1 < /dev/null | awk '$1 == "RESULT" && !n++ {print $2, $3}' > /tmp/cost.result
read -r unit value < /tmp/cost.result
awk -F, -v unit="$unit" -v value="$value" '$3 == "duration_time" && value > 0 {n = $1 / value; if (unit == "us_per_MiB") n /= 1e3; if (unit == "s_per_run") n /= 1e9} $3 != "duration_time" && $1 ~ /^[0-9.]+$/ && n {printf "COST %(id)s %%s %%.6g\n", $3, $1 / n; m++} END {if (m != %(n)d) print "COSTFAIL %(id)s"}' /tmp/cost.stat
""" % {'more': ''.join(',' + e for e in more), 'n': 3 + len(more), 'cmd': '%s/%s' % (self.remote_bin, self.command(cases[i])), 'id': i, 't': 3 * cases[i].get('timeout', self.s.get('case_timeout', 60))})
        return ''.join(['if [ "${1:-1}" -le %d ]; then\n' % self.s.get('cost_boots', 1)] + out + ['fi\n']) if out else ''

    def claims(self, cases):
        """The part of the guest script for the cases in "claims" of the session, in
        every boot: how often readers slept for a claimed tail and how often an
        unlock woke up the next one, per MiB, see claims.sh. The lines are like
        those of cost(). A kernel without claims has none."""
        return ''.join(r"""
%s/claims.sh %s 2>&1 < /dev/null | awk '$1 == "CLAIMS" && $3 == "pipe_claim_sleep" {print "COST %s", $3, $4; print "COST %s", $5, $6; next} !/not a kernel of the series/ {print "COSTFAIL %s", $0}'
""" % (self.remote_bin, self.command(cases[i]), i, i, i) for i in self.s.get('claims', []))

    def wakecost(self, name):
        """The part of the guest script for "wakecost" of the session: wakecost.sh for
        these cases of real.sh, after everything that is timed. The traces go to
        wakecost/KERNEL-BOOT next to the logs, for wakecost.py. On a machine that
        is reached with ssh they stay there, only the logs are fetched."""
        return ''.join('%s/wakecost.sh %s/wakecost/%s-${1:-1} 10 %s %s\n' % (self.remote_bin, self.remote_raw, name, case, self.host.get('opt', '/nonexistent'))
                       for case in self.s.get('wakecost', []))

    def profile(self, cases):
        """The part of the guest script for the cases in "profile" of the
        session, in the first profile_boots boots (default 1). Lines that start
        with PROF: what the programs say about themselves (STAT), counts and
        functions of the whole guest (COUNT, TOP, CALLERS: who waits for
        locks), and counts and functions of the program alone (TASK, FUNC by
        cycles, INSNS by instructions), which pipe-bench profile makes a table of.
        With "profile_counters" also what the program's tasks did per MiB or per
        operation (PER): where the data came from, TLB misses, wakeups, pages
        allocated. "annotate" of the session: functions to look into
        instruction by instruction (INSN)."""
        out = []
        if self.s.get('profile'):
            out.append('[ "${1:-1}" -gt %d ] && { echo DONE; exit; }\n' % self.s.get('profile_boots', 1))
        for i in self.s.get('profile', []):
            cmd = '%s/%s' % (self.remote_bin, self.command(cases[i]))
            if not self.s.get('profile_tasks_only'):
                out.append(r"""
STATS=1 SECS=2 %(cmd)s 2>&1 | sed 's/^/PROF %(id)s /'
mount -t tracefs none /sys/kernel/tracing 2> /dev/null
SECS=2 perf stat -a -x, -o /tmp/perf.stat -e cycles:k,instructions:k,context-switches,cpu-migrations,sched:sched_wakeup,lock:contention_begin %(cmd)s > /dev/null 2>&1
sed -n 's/,,/,/g; s/^\([0-9][0-9.]*\),\([^,]*\),.*/PROF %(id)s COUNT \2 \1/p' /tmp/perf.stat
SECS=2 perf record -q -a -g -F 499 -e cycles:k -o /tmp/perf.data %(cmd)s > /dev/null 2>&1
perf report -i /tmp/perf.data --stdio --no-children -g none --percent-limit 0.7 2> /dev/null | grep -v '^#\|^$' | head -25 | sed 's/^/PROF %(id)s TOP /'
perf report -i /tmp/perf.data --stdio --no-children -S native_queued_spin_lock_slowpath,osq_lock,__mutex_lock.constprop.0 -g caller,0.5,callee --percent-limit 1 2> /dev/null | grep -v '^#\|^$' | head -45 | sed 's/^/PROF %(id)s CALLERS /'
""" % {'cmd': cmd, 'id': i})
            # -D: without the half second in which the program gets ready.
            out.append(r"""
SECS=3 perf stat -D 500 -x, -o /tmp/perf.stat -e task-clock,cycles:k,instructions:k,cycles:u,instructions:u %(cmd)s 2>&1 | awk '$1 == "RESULT" {print "PROF %(id)s TASK", $2, $3}'
awk -F, '$1 ~ /^[0-9.]+$/ {print "PROF %(id)s TASK", $3, $1}' /tmp/perf.stat
SECS=3 perf record -D 500 -q -F 4999 -e cycles -o /tmp/perf.data %(cmd)s 2>&1 | awk '$1 == "RESULT" {print "PROF %(id)s FUNCTIME", $2, $3}'
perf report -i /tmp/perf.data --stdio --no-children -g none --sort symbol --percent-limit 0.02 2> /dev/null | awk '$1 ~ /%%$/ {print "PROF %(id)s FUNC", $1 + 0, $2, $3}'
SECS=3 perf record -D 500 -q -F 4999 -e instructions:k -o /tmp/perf.insn %(cmd)s > /dev/null 2>&1
perf report -i /tmp/perf.insn --stdio --no-children -g none --sort symbol --percent-limit 0.02 2> /dev/null | awk '$1 ~ /%%$/ {print "PROF %(id)s INSNS", $1 + 0, $2, $3}'
""" % {'cmd': cmd, 'id': i})
            if self.s.get('profile_counters'):
                out.append(r"""
events="cycles:k,cycles:u,instructions:k,instructions:u L1-dcache-load-misses,cache-misses,dTLB-load-misses,iTLB-load-misses"
# Of AMD: where the lines that came into the L1 cache were, PMCx044, Zen 3 to Zen 5.
f() { echo "cpu/event=0x44,umask=$1,name=$2/"; }
if grep -q AuthenticAMD /proc/cpuinfo; then events="$events $(f 0x1 fill_own_L2),$(f 0x2 fill_own_L3),$(f 0x4 fill_other_L3),$(f 0x8 fill_memory) $(f 0x10 fill_other_socket_L3),$(f 0x40 fill_other_socket_memory)"; fi
events="$events context-switches,cpu-migrations,page-faults,sched:sched_wakeup,lock:contention_begin kmem:mm_page_alloc,kmem:mm_page_free,kmem:kmalloc,kmem:kmem_cache_alloc tlb:tlb_flush"
for e in $events; do
	rm -f /tmp/perf.stat /tmp/perf.result
	# Not every machine has all of them.
	perf stat -o /dev/null -e $e true 2> /dev/null || { echo "PROF %(id)s NOPER $e"; continue; }
	SECS=2 perf stat -D 600 -x, -o /tmp/perf.stat -e duration_time,$e %(cmd)s 2>&1 | awk '$1 == "RESULT" {print $2, $3}' > /tmp/perf.result
	read -r unit value < /tmp/perf.result
	awk -F, -v unit="$unit" -v value="$value" '$3 == "duration_time" {n = $1 / value; if (unit == "us_per_MiB") n /= 1000} $3 != "duration_time" && $1 ~ /^[0-9.]+$/ && n {printf "PROF %(id)s PER %%s %%.6g\n", $3, $1 / n} $1 ~ /^</ {print "PROF %(id)s NOPER", $3, $1}' /tmp/perf.stat
done
""" % {'cmd': cmd, 'id': i})
            for f in self.s.get('annotate', []):
                out.append(r"""
perf annotate -i /tmp/perf.data --stdio -s %(f)s 2> /dev/null | grep -v '^ *0.00 \|^ *$' | head -90 | sed 's/^/PROF %(id)s INSN %(f)s /'
""" % {'id': i, 'f': f})
            out.append('rm -f /tmp/perf.data /tmp/perf.insn\n')
        return ''.join(out)

    def set_labels(self, ids_of):
        self.labels = []
        for k in self.s['kernel']:
            self.labels.append((k['label'], k['ref']))
            if k['label'] == 'mainline':
                self.labels.append((AGAIN, self.s.get('shifted', k['ref'])))
                ids_of[AGAIN] = ids_of['mainline']

    def kernels(self):
        """The kernels that the session needs. Its second mainline is the first one
        once more, or with "shifted" a kernel of its own: mainline with its code
        somewhere else, see the README."""
        k = list(self.s['kernel'])
        if self.s.get('shifted'):
            k.append({'label': AGAIN, 'ref': self.s['shifted']})
        return k

    def start_records(self, ids_of, cases):
        if self.resume:
            for ours, theirs in ((self.session_path, 'session.toml'), (self.host_path, 'host.toml')):
                with open(ours) as a, open(os.path.join(self.raw, theirs)) as b:
                    if a.read() != b.read():
                        sys.exit('%s is not the one that this session began with' % ours)
            self.records = open(os.path.join(self.raw, 'runs.log'), 'a')
            self.say('the session goes on, pipe-bench %s' % self.version)
            return
        os.makedirs(self.raw)
        shutil.copy(self.session_path, os.path.join(self.raw, 'session.toml'))
        shutil.copy(self.host_path, os.path.join(self.raw, 'host.toml'))
        with open(os.path.join(self.raw, 'COMMIT'), 'w') as f:
            f.write(self.version + '\n')
        self.records = open(os.path.join(self.raw, 'runs.log'), 'w')
        self.write_guest(ids_of, cases)
        self.say('session %s, pipe-bench %s, %d boots of %s' % (self.name, self.version, self.s['boots'], ', '.join(l for l, _ in self.labels)))

    def have(self, label, n):
        """This boot is there already, from before the session was interrupted."""
        try:
            with open(os.path.join(self.raw, '%s-%d.log' % (slug(label), n)), errors='replace') as f:
                return self.resume and re.search(r'^DONE$', f.read(), re.M) is not None
        except OSError:
            return False

    def run(self, ids_of, cases):
        self.guest = dict(self.host['guest'][self.s['guest']])
        self.set_labels(ids_of)
        self.start_records(ids_of, cases)
        tries = self.host.get('quiet', {}).get('tries', 1)
        for n in range(1, self.s['boots'] + 1):
            for i in range(len(self.labels)):
                label, ref = self.labels[(i + n - 1) % len(self.labels)]
                if self.have(label, n):
                    continue
                for t in range(tries):
                    if not self.wait_quiet():
                        sys.exit(1)
                    if self.left() < 1.2 * self.longest:
                        self.say('the session ends here, there is no time for another boot before %s' %
                                 time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(self.until)))
                        return
                    if self.boot(label, self.kernel_dir(ref), n):
                        break
                else:
                    log = os.path.join(self.raw, '%s-%d.log' % (slug(label), n))
                    os.rename(log, log + '.dropped')
                    self.say('%s %d: dropped after %d tries' % (label, n, tries))
            self.say('round %d of %d is done' % (n, self.s['boots']))
        self.say('the session is complete')


class Metal(Session):
    """A machine that is reached with ssh and boots the kernels with kexec. The
    kernels were built on it (metal-build.sh) and are in REMOTE/kernels/NAME,
    NAME from [kernels] of the host file by commit."""

    # A directory that belongs to who logs in, /opt belongs to root.
    # The connection to a machine may be gone for minutes.
    PATIENCE = 600

    # The interface with the default route and its address.
    ADDRESS = "ip -4 -o route get 192.0.2.1 | sed -n 's/.* dev \\([^ ]*\\) .*src \\([^ ]*\\) .*/\\1 \\2/p'"

    OWN_DIR = 'sudo install -d -o "$(id -un)" %s'

    def __init__(self, *args, address=None):
        super().__init__(*args)
        self.raw = os.path.join(self.top, 'raw', self.name)
        self.ssh_command = [os.path.expanduser(a) if a.startswith('~') else a.replace('=~/', '=' + os.path.expanduser('~/'))
                            for a in self.host['ssh']] + [address or sys.exit('--address: which machine?')]
        self.address = None
        # When the machine answered last, and whether we have said that it doesn't.
        self.last, self.silent = time.time(), False
        self.remote = self.host['remote']
        self.remote_bin = os.path.join(self.remote, 'bin')
        self.remote_raw = os.path.join(self.remote, 'raw', self.name)

    def unreachable(self):
        return 'the machine is unreachable since %s, what it does and which kernel it runs is unknown' % (
            time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(self.last)))

    def heard(self, answered):
        """Whether the machine answered. After boot_wait seconds without an answer
        say so, once. From here it looks the same whether the machine hangs or
        only the way to it is closed, e.g., because our own address changed."""
        t = time.time()
        if answered:
            if self.silent:
                self.say('the machine answers again after %d s' % (t - self.last))
            self.last, self.silent = t, False
        elif not self.silent and t - self.last > self.host.get('boot_wait', 300):
            self.silent = True
            self.say(self.unreachable())

    def ssh(self, command, timeout=120, stdin=None, check=True, again=True):
        """A connection that doesn't come about or breaks (ssh's 255) is tried
        again for PATIENCE seconds, so the command may run twice. A command that
        failed isn't. again=False: only once."""
        deadline = time.time() + self.PATIENCE
        while True:
            r = subprocess.run(self.ssh_command + [command], capture_output=True, text=True, timeout=timeout,
                               **({'input': stdin} if stdin is not None else {'stdin': subprocess.DEVNULL}))
            self.heard(r.returncode != 255)
            if r.returncode != 255 or not check or not again:
                break
            if time.time() > deadline:
                sys.exit(self.unreachable())
            time.sleep(10)
        if check and r.returncode:
            raise subprocess.CalledProcessError(r.returncode, command, r.stdout, r.stderr)
        return r.stdout

    def build(self):
        for k in self.kernels():
            name = self.host['kernels'][self.built_from(k['ref'])]
            got = self.ssh('cat %s/kernels/%s/commit %s/kernels/%s/release' % (self.remote, name, self.remote, name)).split()
            if got[0] != self.built_from(k['ref']):
                sys.exit('%s on the machine was built from %s' % (name, got[0]))
        names = [self.host['kernels'][self.built_from(k['ref'])] for k in self.kernels()]
        sums = {n: self.ssh("grep -v '^#\\|LOCALVERSION' %s/kernels/%s/config | sha256sum" % (self.remote, n)).split()[0] for n in names}
        if len(set(sums.values())) > 1:
            sys.exit('the kernels are configured differently: %s' % ', '.join('%s %s' % (n, s[:8]) for n, s in sums.items()))

    def programs(self):
        tar = subprocess.run(['tar', '-c', '-C', os.path.join(self.top, 'programs'), '.'], capture_output=True, check=True).stdout
        self.upload(tar, self.remote_bin)
        self.ssh('cd %s && for f in *.c; do gcc -O2 -Wall -pthread -o ${f%%.c} $f || exit 1; done; chmod +x *.sh' % self.remote_bin, timeout=300)

    def upload(self, tar, where):
        deadline = time.time() + self.PATIENCE
        # -m: the clock of the machine may be behind.
        command = self.ssh_command + [self.OWN_DIR % where + ' && tar -x -m -C %s' % where]
        while True:
            rc = subprocess.run(command, input=tar).returncode
            self.heard(rc != 255)
            if not rc:
                break
            if time.time() > deadline:
                sys.exit(self.unreachable() if rc == 255 else 'cannot copy to %s' % where)
            time.sleep(10)

    def boot_id(self):
        try:
            return self.ssh('cat /proc/sys/kernel/random/boot_id', timeout=30, again=False).strip()
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            return None

    def kexec(self, name, release):
        """Into this kernel, with the command line of the machine's own, as it
        was at the first time (/proc/cmdline has what was appended since)."""
        before, deadline = self.boot_id(), time.time() + self.PATIENCE
        while not before:
            if time.time() > deadline:
                sys.exit(self.unreachable())
            time.sleep(10)
            before = self.boot_id()
        # If DHCP gives it another one it may not be reachable anymore.
        address = self.ssh(self.ADDRESS).strip()
        if address != self.address:
            self.say('the address of the machine: %s' % address)
            self.address = address
        # Without crashkernel: a kernel that dies is to reboot, not to dump.
        self.ssh('[ -s %s/cmdline ] || tr -s " " < /proc/cmdline | sed "s/ crashkernel=[^ ]*//g" | sudo tee %s/cmdline > /dev/null' % (self.remote, self.remote))
        d = '%s/kernels/%s' % (self.remote, name)
        # kexec itself ends with 255 if it fails.
        self.ssh('sudo kexec -u; sudo kexec %s %s/vmlinuz --initrd=%s/initrd.img --command-line="$(cat %s/cmdline) %s" || exit 1' % (
            self.host.get('kexec', '-l'), d, d, self.remote, self.s.get('append', self.host.get('append', ''))), timeout=120)
        deadline, asked = time.time() + self.host.get('boot_wait', 300), 0
        now_id = before
        while time.time() < deadline:
            # It still runs the old kernel after a minute: that may not have got
            # there. Never twice: not if the machine is on its way down already.
            if now_id == before and time.time() > asked + 60:
                asked = time.time()
                try:
                    self.ssh('[ "$(systemctl is-system-running)" = stopping ] || sudo systemctl kexec', timeout=60, check=False)
                except subprocess.TimeoutExpired:
                    pass
            time.sleep(5)
            now_id = self.boot_id()
            if now_id and now_id != before:
                break
        else:
            if now_id:
                sys.exit('the machine still runs the kernel from before, the kexec into %s did not happen' % release)
            sys.exit('%s. This was the kexec into %s, its address was %s' % (self.unreachable(), release, address))
        got = self.ssh(self.ADDRESS).strip()
        if got != address:
            sys.exit('the address of the machine changed from %s to %s' % (address, got))
        got = self.ssh('uname -r').strip()
        if got != release:
            sys.exit('the machine runs %s, not %s' % (got, release))

    def alone(self):
        """For a machine that others use as well (shared in the host file): only
        we are logged in, i.e. whoever comes from where this connection comes
        from, and nobody works on the console."""
        out = self.ssh('echo "$XDG_SESSION_ID"; for s in $(loginctl list-sessions --no-legend | awk \'{print $1}\'); do '
                       'loginctl show-session $s -p Id -p Class -p RemoteHost -p TTY -p IdleHint 2> /dev/null | tr "\\n" " "; echo; done')
        me, *lines = out.splitlines()
        sessions = [dict(x.split('=', 1) for x in l.split() if '=' in x) for l in lines if l.strip()]
        ours = next((s.get('RemoteHost') for s in sessions if s.get('Id') == me), None)
        if not ours:
            sys.exit('cannot tell who is logged in: ' + out)
        for s in sessions:
            if s.get('Class') != 'user' or s.get('Id') == me:
                continue
            if s.get('RemoteHost') and s['RemoteHost'] != ours:
                sys.exit('somebody else is logged in, from ' + s['RemoteHost'])
            if not s.get('RemoteHost') and s.get('IdleHint') != 'yes':
                sys.exit('somebody works on the console, ' + s.get('TTY', '?'))

    def settle(self):
        """Nothing periodic, and nearly idle for settle_seconds. The timers in
        keep_timers of the host file have to be active in every boot, e.g., the
        one that ends a rented machine: without them nothing is run."""
        keep = self.host.get('keep_timers', [])
        self.ssh('sudo systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service 2> /dev/null; '
                 'systemctl list-units --type=timer --all --no-legend --plain | awk \'{print $1}\' | grep -vxF "%s" | xargs -r sudo systemctl stop; true' % ('\n'.join(keep) or ' '), timeout=90)
        for timer in keep:
            self.ssh('systemctl is-active -q %s || sudo systemctl start %s; true' % (timer, timer))
            if self.ssh('systemctl is-active %s; true' % timer).strip() != 'active':
                sys.exit('%s is not active on the machine' % timer)
        seconds, limit = self.host.get('settle_seconds', 10), self.host.get('settle_per_mille', 5)
        probe = "awk '$1 == \"cpu\" {print $2 + $3 + $4 + $7 + $8 + $9, $5 + $6}' /proc/stat"
        for _ in range(60):
            v = [float(x) for x in self.ssh('%s; sleep %d; %s' % (probe, seconds, probe), timeout=seconds + 60).split()]
            busy = 1000 * (v[2] - v[0]) / max(1, v[2] - v[0] + v[3] - v[1])
            if busy < limit:
                return
        sys.exit('the machine does not get quiet: %.1f per mille busy' % busy)

    def run_cases(self, label, n):
        log = '%s/%s-%d.log' % (self.remote_raw, slug(label), n)
        # With a log it runs already: a connection that broke is tried again.
        self.ssh('rm -f %s' % log)
        self.ssh('[ -e %s ] || { : > %s; sudo setsid nohup bash %s/guest-%s.sh %d > %s 2>&1 < /dev/null & }; sleep 1' % (
            log, log, self.remote_raw, slug(label), n, log))
        deadline = time.time() + self.s.get('boot_timeout', 1800)
        while time.time() < deadline:
            time.sleep(10)
            try:
                if self.ssh('tail -n 1 %s' % log, timeout=60, again=False).strip() == 'DONE':
                    break
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                continue
        if self.silent:
            sys.exit('%s %d: %s' % (label, n, self.unreachable()))
        text = self.ssh('cat %s' % log, timeout=120)
        with open(os.path.join(self.raw, '%s-%d.log' % (slug(label), n)), 'w') as f:
            f.write(text)
        if not re.search(r'^DONE$', text, re.M):
            sys.exit('%s %d did not get to its end' % (label, n))
        failed = re.findall(r'^CASEFAIL (\S+)', text, re.M)
        self.say('%s %d: done%s' % (label, n, ', cases without a value: ' + ' '.join(failed) if failed else ''))

    def run(self, ids_of, cases):
        if self.host.get('shared'):
            self.alone()
        self.set_labels(ids_of)
        self.start_records(ids_of, cases)
        files = ['guest-%s.sh' % slug(l) for l, _ in self.labels] + ['cases-%s.txt' % slug(l) for l, _ in self.labels]
        tar = subprocess.run(['tar', '-c', '-C', self.raw] + files, capture_output=True, check=True).stdout
        self.upload(tar, self.remote_raw)
        for n in range(1, self.s['boots'] + 1):
            for i in range(len(self.labels)):
                label, ref = self.labels[(i + n - 1) % len(self.labels)]
                if self.have(label, n):
                    continue
                name = self.host['kernels'][self.built_from(ref)]
                release = self.ssh('cat %s/kernels/%s/release' % (self.remote, name)).strip()
                if self.host.get('shared'):
                    self.alone()
                self.say('%s %d: kexec into %s' % (label, n, release))
                self.kexec(name, release)
                self.settle()
                self.run_cases(label, n)
            self.say('round %d of %d is done' % (n, self.s['boots']))
        self.say('the session is complete')


def end_on_signal():
    """Told to end: leave through the exceptions, so that the guest ends and
    the partition goes off."""
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, lambda number, _: sys.exit(128 + number))


def reserve(host, session, argv):
    """Run this command again inside of the host's reservation."""
    cmd = [a.format(name='pipe-bench-' + session['name'], why=session.get('why', session['title']), eta=session.get('eta', '1h')) for a in host['reserve']]
    os.execvp(cmd[0], cmd + argv)


def load_host(path):
    with open(path, 'rb') as f:
        return tomllib.load(f)
