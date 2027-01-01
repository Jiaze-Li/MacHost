"""Local metadata only. No file contents, link traversal or network mounts."""
import collections
import fcntl
import gzip
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import time

HOME = Path.home()
STATE = HOME / 'Library/Application Support/MacHost'
POLICY = HOME / 'dotfiles/machost/files.json'
SKIP = {'Library/CloudStorage', 'Library/Mobile Documents', 'Library/Keychains',
        '.ssh', '.gnupg', '.aws', '.Trash', 'Library/Mail', 'Library/Messages',
        'Library/Application Support/com.apple.LaunchServicesTemplateApp.dv'}
SOURCE = {'.sh', '.zsh', '.py', '.swift', '.rb', '.js', '.ts', '.go', '.rs', '.pl', '.c', '.cpp'}
_S_ISDIR = stat.S_ISDIR
_S_ISREG = stat.S_ISREG
_S_ISLNK = stat.S_ISLNK
_OPEN_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_HAS_FLAGS = hasattr(os.stat_result, 'st_flags')


def write(path, value):
    data = json.dumps(value, separators=(',', ':')).encode()
    if path.suffix == '.gz':
        data = gzip.compress(data, compresslevel=1)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        try:
            out.write(data)
            out.close()
            os.replace(out.name, path)
        finally:
            Path(out.name).unlink(missing_ok=True)


class Inventory:
    def __init__(self, home, policy):
        self.home, self.policy = home, policy
        self.counts, self.issues, self.skipped = {}, [], set()
        self.sizes = {}
        self.exclude = None
        self.left = 5_000_000
        self.apps = set(policy.get('appFolders', []))
        self.device = home.stat().st_dev
        self.roots = {}
        for key in ('code', 'config', 'output', 'backup'):
            location = policy[key]
            if not location.startswith('~/') or '..' in Path(location).parts:
                raise ValueError(key)
            self.roots[key] = (home / location[2:]).resolve(strict=True)
        config = self.roots['config']
        self.agents = {p.name for pattern in ('*/*.plist', '*/launchd/*.plist')
                       for p in config.glob(pattern) if p.is_file()}

    def issue(self, rel, dest):
        self.issues.append((rel, self.policy[dest]))

    def grouped(self):
        groups = collections.defaultdict(list)
        for rel, dest in self.issues:
            parts = rel.split('/')
            group = '/'.join(parts[:2]) if parts[0] in ('Desktop', 'Downloads', 'Documents') else rel
            groups[group, dest].append(rel)
        rows = []
        for (group, dest), paths in sorted(groups.items()):
            label = paths[0] if len(paths) == 1 else f'{group} 下 {len(paths)} 项'
            rows.append(f'~/{label}  →  {dest}')
        return rows

    def check(self, path, rel, directory, link):
        name = path.name
        parent = rel.rpartition('/')[0]
        dest = None
        if rel in self.apps:
            return
        if (rel in self.policy['shell'] or
                parent in ('bin', '.local/bin') and name in self.policy['commands'] or
                parent == 'Library/LaunchAgents' and name.endswith('.plist') and
                name.startswith(tuple(self.policy['agents']))):
            # Deployed LaunchAgents are copies, not links. Match their source by name.
            if not link and parent == 'Library/LaunchAgents' and name in self.agents:
                return
            dest = 'config'
        elif link or name.startswith('.'):
            return
        elif parent == 'Library/Scripts' or (parent in ('bin', '.local/bin') and path.suffix in SOURCE):
            dest = 'config'
        elif parent and parent.split('/')[0] not in ('Desktop', 'Downloads', 'Documents'):
            return
        elif (re.match(r'^20\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])_[^_]+_.+', name) and directory) or name == 'AI产出':
            dest = 'output'
        elif re.search(r'备份|(?:^|[-_. ])backups?(?:$|[-_. ])|\.bak$', name, re.I):
            dest = 'backup'
        elif not directory and path.suffix in SOURCE:
            dest = 'code'
        if dest:
            target = self.roots[dest]
            try:
                actual = path.resolve(strict=True) if link else path
            except (FileNotFoundError, RuntimeError):
                self.issue(rel, dest)
                return
            if actual != target and target not in actual.parents:
                self.issue(rel, dest)

    def walk(self, root, rel='', depth=0, inspect=True, parent_fd=None):
        total = size = 0
        fd = None
        try:
            fd = os.open(root, _OPEN_DIR, dir_fd=parent_fd)
            if os.fstat(fd).st_dev != self.device:
                return 0
            with os.scandir(fd) as entries:
                for entry in entries:
                    self.left -= 1
                    if self.left < 0:
                        raise OverflowError('entry limit')
                    key = rel + '/' + entry.name if rel else entry.name
                    if key == self.exclude or key in SKIP or entry.name.endswith('.icloud'):
                        continue
                    try:
                        info = entry.stat(follow_symlinks=False)
                        if info.st_dev != self.device or ((info.st_flags if _HAS_FLAGS else 0) & 0x40000000):
                            continue
                        mode = info.st_mode
                        directory = _S_ISDIR(mode)
                        if inspect:
                            self.check(self.home / key, key, directory, _S_ISLNK(mode))
                        if directory:
                            if depth >= 64:
                                self.skipped.add(key)
                                continue
                            child = inspect and (depth == 0 and key in ('Desktop', 'Downloads', 'Documents', 'Library', '.local', 'bin')
                                                 or depth < 3 and key.startswith(('Desktop/', 'Downloads/', 'Documents/'))
                                                 or key in ('Library/LaunchAgents', 'Library/Scripts', '.local/bin'))
                            if child and (key in self.apps or self.home / key in self.roots.values() or
                                          entry.name.endswith(('.app', '.bundle', '.framework', '.pkg', '.photoslibrary')) or
                                          entry.name in ('node_modules', 'venv', '__pycache__', 'site-packages') or
                                          '已封存' in entry.name or
                                          entry.name.startswith('.') and depth > 0):
                                child = False
                            if child and entry.name not in ('Downloads', 'Desktop', 'Documents', 'Library', '.local') and (
                                    os.path.lexists(self.home / key / '.git')):
                                self.issue(key, 'code')
                                child = False
                            total += self.walk(entry.name, key, depth + 1, child, fd)
                            size += self.sizes.get(key, 0)
                        elif _S_ISREG(mode):
                            total += 1
                            size += info.st_blocks * 512
                    except (OSError, RuntimeError):
                        self.skipped.add(key)
        except OSError:
            self.skipped.add(rel)
        finally:
            if fd is not None:
                os.close(fd)
        if total:
            self.counts[rel] = total
            self.sizes[rel] = size
        return total

    def growth(self, base, missed=(), sizes=None):
        threshold = self.policy['growth']
        if type(threshold) != int or threshold < 1:
            raise ValueError('growth')
        sizes = sizes or {}
        # Compare only paths visible on both passes. Exclude their ancestors
        # too, so restored access cannot appear as new usage.
        missed = self.skipped.union(missed)
        blocked = {''} if missed else set()
        for key in missed:
            while key:
                blocked.add(key)
                key = key.rpartition('/')[0]
        rows, claimed = [], {}
        for key, count in self.counts.items():  # walk is post-order
            if key in blocked:
                continue
            used, files = claimed.pop(key, (0, 0))
            change = self.sizes.get(key, 0) - sizes.get(key, 0)
            delta = count - base.get(key, 0)
            extra, added = change - used, delta - files
            show = extra > 0 or added >= threshold
            if key:
                parent = key.rpartition('/')[0]
                u, n = claimed.get(parent, (0, 0))
                claimed[parent] = (u + (change if show else used), n + (delta if show else files))
            if not show or (missed and any(str(p) in missed for p in Path(key).parents)):
                continue
            tool = next((v for k, v in self.policy['tools'].items()
                         if key == k or key.startswith(k + '/')), '')
            for folder, name in [('node_modules', 'npm'), ('.git', 'Git'), ('.venv', 'Python')]:
                if folder in key.split('/'):
                    tool = name
                    break
            label = (tool + '  ·  ' if tool else '') + '~/' + key
            if used or files:
                label += '（其余）'
            rows.append((extra, added, label))
        return [f'{space(size)}  {n:+,} 个文件    {label}'
                for size, n, label in sorted(rows, reverse=True)[:100]]


def space(size):
    for scale, unit in [(10**9, 'GB'), (10**6, 'MB'), (1000, 'KB')]:
        if abs(size) >= scale:
            return f'{size / scale:+.2f} {unit}'
    return f'{size:+} B'


def available(home):
    volume = os.statvfs(home)
    return volume.f_bavail * volume.f_frsize


def scan(state, inventory, reset):
    state.mkdir(parents=True, exist_ok=True)
    with (state / 'files.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if inventory.home in state.parents:
            inventory.exclude = str(state.relative_to(inventory.home))
        inventory.walk(inventory.home)
        critical = {'', 'Library', 'Downloads', 'Desktop', 'Documents'}
        for root in inventory.roots.values():
            if inventory.home in root.parents:
                critical.add(str(root.relative_to(inventory.home)))
        if not inventory.counts or critical.intersection(inventory.skipped):
            raise RuntimeError('incomplete scan')
        now = time.time()
        baseline = state / 'files-base.gz'
        free = available(inventory.home)
        base = None
        if baseline.exists():
            with gzip.open(baseline) as src:
                base = json.load(src)
        # A larger visible tree after a permission grant isn't disk growth.
        # A temporary loss of access must not displace a more complete baseline.
        initialize = reset or base is None or 'free' not in base
        same_scope = not initialize and inventory.skipped == set(base['skipped'])
        replace = (initialize or (not same_scope and not inventory.skipped)
                   or (same_scope and free > base['free']))
        if replace:
            previous = base
            base = dict(time=now, free=free, sizes=inventory.sizes,
                        counts=inventory.counts, skipped=sorted(inventory.skipped))
        growth = inventory.growth(base['counts'], base['skipped'], base['sizes'])
        if replace:
            if previous is not None:
                write(state / 'files-previous.gz', previous)
            write(baseline, base)
        residual = None
        if replace or same_scope:
            net = inventory.sizes[''] - base['sizes']['']
            residual = base['free'] - free - net
        write(state / 'files.json', dict(time=now, start=base['time'], growth=growth,
              free=free, best=base['free'], unattributed=residual,
              issues=inventory.grouped()[:100], skipped=len(inventory.skipped),
              threshold=inventory.policy['growth'], count=inventory.counts['']))


if __name__ == '__main__':
    import sys
    scan(STATE, Inventory(HOME, json.loads(POLICY.read_text())), sys.argv[1] == 'reset')
