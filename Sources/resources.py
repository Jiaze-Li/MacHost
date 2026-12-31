"""Skill inventory, missing-link repair, live trace search and confirmed retirement."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time


def read_file(path, limit=1024 * 1024):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError('not a regular file')
        data = stream.read(limit + 1)
        if len(data) > limit:
            raise ValueError('file too large')
        return data


def digest(data):
    return hashlib.sha256(data).hexdigest()


def absolute(value):
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise ValueError('expected absolute path')
    return path


def skill_name(text, fallback):
    # Only simple scalar names in front matter. Never evaluate YAML.
    lines = text.splitlines()
    if lines[:1] == ['---']:
        for line in lines[1:]:
            if line == '---':
                break
            if line.startswith('name:'):
                return line[5:].strip().strip('"\'') or fallback
    return fallback


def stamp(path):
    info = path.stat()
    return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]


class Audit:
    def __init__(self, policy, previous=None):
        self.before = previous or {}
        self.directories = {}
        self.files = {}
        self.assets = {}
        self.reads = self.listings = 0
        self.policy = policy
        self.records = {}
        self.errors = []
        self.alerts = set()
        self.names = {}
        self.roots = {}
        self.sources = {name: absolute(path).resolve(strict=True)
                        for name, path in policy.get('sources', {}).items()}
        self.left = 4096
        self.bytes_left = 32 * 1024 * 1024

    def children(self, path, hidden=False):
        key = str(path)
        current = stamp(path)
        cached = self.before.get('directories', {}).get(key, {})
        if cached.get('stamp') == current:
            names = cached['names']
        else:
            self.listings += 1
            names = []
            with os.scandir(path) as entries:
                for entry in entries:
                    if len(names) >= self.left:
                        raise ValueError('directory budget exhausted')
                    names.append(entry.name)
        self.left -= len(names)
        if self.left < 0:
            raise ValueError('directory budget exhausted')
        self.directories[key] = dict(stamp=current, names=names)
        for name in names:
            if not name or '/' in name or name in ('.', '..') or (not hidden and name.startswith('.')):
                continue
            yield path / name

    def attachments(self, folder, depth=0):
        if depth > 32:
            raise ValueError('attachment nesting exceeded')
        for path in sorted(self.children(folder, hidden=True)):
            if depth == 0 and path.name == 'SKILL.md':
                continue
            if path.is_symlink():
                yield path, 'link', os.readlink(path)
            elif path.is_dir():
                yield path, 'dir', None
                yield from self.attachments(path, depth + 1)
            else:
                yield path, 'file', stamp(path)

    def tree(self, folder, entries):
        items = []
        for path, kind, value in entries:
            if kind == 'file':
                key, current = str(path), value
                old = self.before.get('assets', {}).get(key, {})
                if old.get('stamp') == current:
                    value = old['sha']
                else:
                    value = digest(read_file(path, current[2]))
                    self.reads += 1
                if current != stamp(path):
                    raise ValueError('attachment changed during comparison')
                self.assets[key] = dict(stamp=current, sha=value)
            items.append((str(path.relative_to(folder)), kind, value))
        return digest(json.dumps(items).encode())

    def compare(self, definitions):
        # Reserve the whole group before reading any attachments. Small groups
        # still get checked even if a large package sorts first by name.
        groups = {}
        for path, item in definitions.items():
            groups.setdefault(item['sha256'], []).append(path)
        plans, trees, unchecked = [], {}, set()
        for body, paths in groups.items():
            if len(paths) < 2:
                continue
            try:
                entries = {p: list(self.attachments(Path(p).parent)) for p in paths}
                size = sum(v[2] for items in entries.values() for _, k, v in items if k == 'file')
                plans.append((size, body, entries))
            except (OSError, ValueError, RuntimeError):
                unchecked.update(paths)
        for size, body, entries in sorted(plans):
            if size > self.bytes_left:
                unchecked.update(entries)
                continue
            self.bytes_left -= size
            try:
                trees.update({p: (body, self.tree(Path(p).parent, files))
                              for p, files in entries.items()})
            except (OSError, ValueError, RuntimeError):
                unchecked.update(entries)
        return trees, unchecked

    def record(self, key, path, skill=False):
        if key in self.records:
            raise ValueError('duplicate resource ' + key)
        target = path.resolve(strict=True)
        item = dict(path=str(path), target=str(target))
        if target.is_dir() and not skill:
            item['kind'] = 'directory'
        else:
            fingerprint = stamp(target)
            self.files[key] = fingerprint
            old = self.before.get('records', {}).get(key, {})
            if (old.get('target') == str(target)
                    and self.before.get('files', {}).get(key) == fingerprint):
                item.update(kind='file', sha256=old['sha256'])
                if skill:
                    name = old['name']
            else:
                data = read_file(target, min(1024 * 1024, self.bytes_left))
                self.reads += 1
                if stamp(target) != fingerprint:
                    raise ValueError('changed during inventory')
                item.update(kind='file', sha256=digest(data))
                if skill:
                    name = skill_name(data.decode('utf-8-sig'), path.parent.name)
            self.bytes_left -= fingerprint[2]
            if self.bytes_left < 0:
                raise ValueError('file budget exhausted')
            if skill:
                item['source'] = next((name for name, base in self.sources.items()
                                       if base in target.parents), 'unknown')
                item['name'] = name
                self.names.setdefault(name, set()).add(item['sha256'])
        self.records[key] = item

    def skills(self, label, root, cache=False):
        self.roots[label] = str(root.resolve(strict=True))
        for entry in self.children(root):
            path = entry
            key = label + '/' + entry.name
            if key in self.policy.get('containers', []):
                continue
            try:
                if not entry.is_symlink() and not entry.is_dir():
                    continue
                if entry.is_symlink():
                    try:
                        path.stat()
                    except FileNotFoundError:
                        self.records[key] = dict(kind='dangling', path=str(path),
                                                 target=os.readlink(path))
                        self.alerts.add('dangling ' + key)
                        continue
                file = path / 'SKILL.md'
                if cache:
                    # Package versions are separate namespaces, not active clients.
                    self.record(key, file)
                else:
                    self.record(key, file, skill=True)
            except (OSError, ValueError, RuntimeError) as exc:
                self.errors.append(f'{key}: {exc}')

    def packages(self, label, root, depth):
        for entry in self.children(root):
            if entry.is_symlink() or not entry.is_dir():
                continue
            path = entry
            key = label + '/' + entry.name
            if depth > 1:
                self.packages(key, path, depth - 1)
            elif depth == 1:
                try:
                    (path / 'skills').stat()
                except FileNotFoundError:
                    continue
                self.skills(key, path / 'skills', cache=True)
            else:
                self.skills(key, path)

    def links(self, apply):
        pending, seen = {}, set()
        for spec, clients in self.policy.get('links', {}).items():
            source, name = spec.split('/')
            if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', name) or not isinstance(clients, list):
                raise ValueError('invalid link declaration')
            target = self.sources[source] / name
            if target.is_symlink() or not (target / 'SKILL.md').is_file():
                raise ValueError('invalid skill source ' + spec)
            for client in clients:
                root = absolute(self.policy['roots'][client])
                key = client + '/' + name
                if key in seen or root != root.resolve(strict=True) or not root.is_dir():
                    raise ValueError('unsafe or repeated destination ' + key)
                seen.add(key)
                dest = root / name
                if dest.is_symlink() and dest.resolve() == target:
                    continue
                if dest.exists() or dest.is_symlink():
                    if apply:
                        raise ValueError('refusing to replace ' + key)
                    self.alerts.add('wrong link ' + key)
                else:
                    self.alerts.add('missing link ' + key)
                    pending[key] = (dest, target)
        if apply:
            for dest, target in pending.values():
                dest.symlink_to(target, target_is_directory=True)
        return sorted(pending)

    def run(self, apply=False):
        # Earlier policies may still hold tools, keep and absent. They no longer have any effect.
        unknown = set(self.policy) - {'roots', 'retired', 'containers', 'plugins', 'synced', 'lock', 'sources',
                                      'packages', 'clients', 'links', 'tools', 'keep', 'absent'}
        if unknown:
            raise ValueError('unknown policy keys ' + str(sorted(unknown)))
        if apply:
            return dict(created=self.links(True), errors=[])
        self.links(False)
        containers = self.policy.get('containers', [])
        if not isinstance(containers, list) or not all(isinstance(s, str) for s in containers):
            raise ValueError('expected container list')
        depths = {'synced': 0, 'plugins': 3, 'packages': 1}
        for group in ('roots', *depths):
            for label, value in self.policy.get(group, {}).items():
                if '/' in label or ':' in label or not label or label in self.roots:
                    raise ValueError('invalid or repeated scope ' + label)
                try:
                    root = absolute(value)
                    if group == 'roots':
                        self.skills(label, root)
                    else:
                        self.roots[label] = str(root.resolve(strict=True))
                        self.packages(label, root, depths[group])
                except (OSError, ValueError, RuntimeError) as exc:
                    self.errors.append(f'{label}: {exc}')
        for name, hashes in self.names.items():
            if len(hashes) > 1:
                self.alerts.add('conflict ' + name)
        if 'lock' in self.policy:
            lock = json.loads(read_file(absolute(self.policy['lock'])))
            for name, entry in lock['skills'].items():
                if name not in self.names:
                    self.alerts.add('unmatched lock ' + name)
                for item in self.records.values():
                    if item.get('name') == name:
                        item['lock_hint'] = entry.get('source')
        return dict(roots=self.roots, records=self.records, errors=self.errors,
                    alerts=sorted(self.alerts))


def codex_list():
    """Explicit local inventory only. Never start a model turn."""
    home = str(Path.home())
    env = dict(HOME=home, PATH='/opt/homebrew/bin:/usr/bin:/bin')
    proc = subprocess.Popen(['/opt/homebrew/bin/codex', 'app-server'], cwd=home, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True, start_new_session=True)

    def rpc(method, params, number=None):
        req = dict(method=method, params=params)
        if number:
            req['id'] = number
        print(json.dumps(req), file=proc.stdin, flush=True)
        if number:
            for line in proc.stdout:
                message = json.loads(line)
                if message.get('id') == number:
                    return message['result']
            raise ValueError('no Codex reply')

    def expired(*_):
        raise TimeoutError('Codex timeout')

    try:
        signal.signal(signal.SIGALRM, expired)
        signal.alarm(8)
        rpc('initialize', {'clientInfo': {'name': 'machost', 'version': '1.0'}}, 1)
        rpc('initialized', {})
        return rpc('skills/list', {'cwds': [home]}, 2)
    finally:
        signal.alarm(0)
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


def disabled(client, key, name, settings, policy):
    parts = key.split('/')
    if client == 'gemini':
        if parts[0] not in policy.get('packages', {}) or len(parts) != 3:
            return False
        return settings.get('plugins', {}).get(parts[1], {}).get('enabled') is False
    if client == 'claude':
        if parts[0] in policy.get('plugins', {}) and len(parts) == 5:
            plugin = parts[2] + '@' + parts[1]
            return settings.get('enabledPlugins', {}).get(plugin) is False
        if parts[0] not in policy.get('roots', {}) and parts[0] not in policy.get('synced', {}):
            return False
        return settings.get('skillOverrides', {}).get(name) == 'off'
    raise ValueError('unknown client')


def catalog(result, policy, audit, evidence=None):
    settings = {}
    inactive = set()
    clients = policy.get('clients', {})
    for client in clients.values():
        path = client['settings']
        if path not in settings:
            settings[path] = json.loads(read_file(absolute(path).resolve(strict=True)))
    watch = {str(absolute(path)) for group in ('roots','synced','plugins','packages')
             for path in policy.get(group, {}).values()}
    for path in list(settings) + ([policy['lock']] if 'lock' in policy else []):
        watch.add(str(absolute(path)))
        watch.add(str(absolute(path).resolve()))
    grouped = {}
    for key, item in sorted(result['records'].items()):
        path = item['target'] if item['kind'] != 'dangling' else item['path']
        if item['kind'] == 'file' and path != item['path']:
            watch.add(str(Path(path).parent))
        row = grouped.setdefault(path, dict(target=path, entries=[], package=package(Path(path)), name=item.get('name', key.split('/')[-1]),
                                            source=item.get('source', 'unknown'), status='unknown'))
        row['entries'].append(key)
        client = clients.get(key.split('/')[0])
        if client and disabled(client['kind'], key, item.get('name', key.split('/')[-1]),
                               settings[client['settings']], policy):
            inactive.add(key)
        if item['kind'] == 'dangling':
            row['status'] = 'dangling'
    definitions = {path: result['records'][row['entries'][0]] for path, row in grouped.items()
                   if row['status'] != 'dangling'}
    names = Counter(row['name'] for path, row in grouped.items() if path in definitions)
    trees, unchecked = audit.compare(definitions)
    for path in sorted(unchecked):
        result['alerts'].append('comparison incomplete ' + grouped[path]['entries'][0])
    result['unchecked'] = len(unchecked)
    counts = Counter(trees.values())
    result['copies'] = sum(n > 1 for n in counts.values())
    for path, row in grouped.items():
        row['duplicate'] = ('unchecked' if path in unchecked else
                            'copy' if path in trees and counts[trees[path]] > 1 else
                            'variant' if path in definitions and names[row['name']] > 1 else 'none')
    enabled = set()
    collisions = set()
    affected = set()
    if evidence is not None:
        if not evidence['data']:
            raise ValueError('empty client response')
        for scope in evidence['data']:
            if scope['errors']:
                result['errors'].append('Codex incomplete')
            bindings = {}
            for item in scope['skills']:
                if item['enabled'] is not True:
                    continue
                path = str(absolute(item['path']).resolve())
                enabled.add((path, item['name']))
                bindings.setdefault(item['name'], set()).add(path)
                if path in grouped:
                    grouped[path].update(status='active', name=item['name'])
                else:
                    grouped[path] = dict(target=path, entries=[], name=item['name'], package=package(Path(path)),
                                         source='Codex', status='unmapped')
            for name, paths in bindings.items():
                if len(paths) > 1:
                    collisions.add(name)
                    affected.update(paths)
    result['collisions'] = sorted(collisions) if evidence is not None else None
    for row in grouped.values():
        row['disabled'] = sorted(inactive.intersection(row['entries']))
        if row['status'] == 'unknown' and set(row['entries']) <= inactive:
            row['status'] = 'disabled'
        row.setdefault('duplicate', 'none')
        row['collision'] = row['target'] in affected
        row['conflict'] = 'conflict ' + row['name'] in result['alerts']
    result.update(enabled=len(enabled) if evidence is not None else None)
    skills = list(grouped.values())
    result.update(skills=skills, complete=False, watch=sorted(watch),
                  definitions=sum(len(row['entries']) for row in skills if row['status'] != 'dangling'))


# Live search. Nothing is registered by hand: every run walks the home folder.
SKIP = {'node_modules', 'site-packages', '.build', '.trash', '__pycache__', 'deriveddata', '.git'}
MEDIA = {'Library', 'Pictures', 'Movies', 'Music'}
COPIES = {'archive', '_work', '.tmp', '.cache', 'tmp', 'cache', 'state'}
LOGS = {'sessions', 'archived_sessions', 'brain', 'jobs', 'file-history', 'paste-cache', 'shell-snapshots',
        'debug', 'log', 'logs', 'history', 'projects'}
PACKAGES = {'plugins', 'marketplaces', 'vendor_imports', '.system', 'builtin', 'synced', 'extensions'}
GUIDES = {'memory', 'memories', 'hooks', 'rules', 'commands', 'agents', 'prompts', 'workspace', 'bin'}
RULES = {'CLAUDE.md', 'CLAUDE.local.md', 'AGENTS.md', 'AGENTS.override.md', 'GEMINI.md', 'copilot-instructions.md'}
SETTINGS = {'settings.json', 'settings.local.json', 'config.toml', 'config.json', 'hooks.json', 'mcp_config.json',
            'opencode.json', 'openclaw.json', '.skill-lock.json'}
CODE = {'.sh', '.py', '.js', '.mjs', '.ts', '.yml', '.yaml', '.toml', '.json', '.swift', ''}


def package(path):
    """The plugin or system bundle that owns a path below a hidden client folder."""
    try:
        parts = path.relative_to(Path.home().resolve()).parts
    except ValueError:
        return None
    at = next((i for i, part in enumerate(parts) if part in PACKAGES), None)
    if at is None or not parts[0].startswith('.'):
        return None
    if parts[at] != 'plugins':
        return parts[0] + '/' + parts[at]
    rest = [p for p in parts[at + 1:] if p not in ('cache', 'marketplaces')]
    return '/'.join(rest[:2 if 'cache' in parts else 1]) or parts[0]


class Mentions:
    """Tell a call of a skill from ordinary prose and from markers that only share its name."""
    def __init__(self, name):
        if not re.fullmatch(r'\w[\w.:-]*', name):
            raise ValueError('invalid name')
        self.name = name
        word, end = re.escape(name), r'(?![\w-]|:\w)'
        token = r'(?<![\w-])' + word + end
        self.word = re.compile(token, re.I)
        self.marker = re.compile(r'(?<![\w-])' + word + r':[\w.-]+|(?<=<!-- )[\w-]*' + word + r'[\w-]*:[\w.-]+', re.I)
        if not name.isalnum():
            self.call = self.word
            return
        calls = [r'`' + word + end, r'(?<![\w-])' + word + '`', r'(?<![\w./-])[/$@]' + word + r'(?![\w/-]|:\w)',
                 r'skills/' + word + end, '"' + word + '"', "'" + word + "'", r'["\'`][\w.-]+/' + word + r'(?=["\'`])',
                 r'\b(?:skill|invok\w+)\s+' + word + end, r'(?:技能|调用|交给|使用)\s*' + word + end,
                 token + r'\s*(?:skill\b|技能)']
        # A capital inside a sentence makes a common word a name.
        capital = r'|[\w,] ' + re.escape(name.capitalize()) + end if name.islower() else ''
        self.call = re.compile('(?i:' + '|'.join(calls) + ')' + capital)

    def owns(self, value):
        return isinstance(value, str) and bool(
            value == self.name or re.fullmatch(r'[^/]+/' + re.escape(self.name), value)
            or re.fullmatch(r'Skill\(' + re.escape(self.name) + r'(:.*)?\)', value))

    @staticmethod
    def inventory(data):
        # In our own policy scopes may share a name and the retirement list has to hold it. Only links call a skill.
        return isinstance(data, dict) and 'roots' in data and ('links' in data or 'retired' in data)

    def prune(self, data, gone):
        if isinstance(data, dict):
            if self.inventory(data):
                return dict(data, links=self.prune(data.get('links', {}), gone))
            gone.extend(k for k in data if self.owns(k))
            return {k: self.prune(v, gone) for k, v in data.items() if not self.owns(k)}
        if isinstance(data, list):
            gone.extend(v for v in data if self.owns(v))
            return [self.prune(v, gone) for v in data if not self.owns(v)]
        return data

    def find(self, path, text):
        """Return (line, automatic) calls and other lines with the same word."""
        if path.suffix == '.json':
            try:
                data = json.loads(text)
            except ValueError:
                pass
            else:
                gone = []
                data = self.prune(data, gone)
                data = data['links'] if self.inventory(data) else data
                # Name whole strings, never lines: layout differs between settings files.
                words = [s for s in dict.fromkeys(self.strings(data)) if self.word.search(s)]
                calls = [s for s in words if self.call.search(json.dumps(s, ensure_ascii=False))]
                return ([('移除 ' + '、'.join(gone), True)] if gone else []) + [(s, False) for s in calls], [
                    s for s in words if s not in calls]
        lines = [line for line in text.splitlines() if self.word.search(line)]
        return [(line, False) for line in lines if self.call.search(line)], [
            line for line in lines if not self.call.search(line)]

    def strings(self, data):
        if isinstance(data, str):
            yield data
        elif isinstance(data, (dict, list)):
            for item in data:
                yield from self.strings(item)
            for item in data.values() if isinstance(data, dict) else ():
                yield from self.strings(item)

    def swap(self, data, edits):
        """Replace confirmed strings in JSON. An empty replacement removes the entry."""
        if isinstance(data, str):
            return edits.get(data, data)
        if isinstance(data, list):
            return [self.swap(v, edits) for v in data if not (isinstance(v, str) and edits.get(v) == '')]
        if isinstance(data, dict):
            return {edits.get(k, k): self.swap(v, edits) for k, v in data.items()
                    if edits.get(k) != '' and not (isinstance(v, str) and edits.get(v) == '')}
        return data


def placeholder(path):
    # Never download a cloud file just to look inside it.
    try:
        return bool(getattr(path.lstat(), 'st_flags', 0) & 0x40000000)
    except OSError:
        return False


def read_text(path, limit=1024 * 1024):
    try:
        if path.lstat().st_size > limit or placeholder(path):
            return ''
        return read_file(path, limit).decode('utf-8', 'replace')
    except (OSError, ValueError):
        return ''


def tool(folder, *args, check=True, timeout=60):
    env = dict(os.environ, HOME=str(Path.home()), GIT_TERMINAL_PROMPT='0', GH_PROMPT_DISABLED='1',
               PATH=os.environ.get('PATH', '/usr/bin:/bin') + ':/opt/homebrew/bin:/usr/local/bin')
    done = subprocess.run([shutil.which(args[0], path=env['PATH']) or args[0], *map(str, args[1:])], cwd=folder,
                          env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    if check and done.returncode:
        raise ValueError(' '.join(map(str, args[:3])) + ': ' + done.stderr.decode('utf-8', 'replace').strip()[-300:])
    return done.stdout.decode('utf-8', 'replace') if check or not done.returncode else ''


def git(repo, *args, **options):
    return tool(repo, 'git', '-c', 'core.fsmonitor=false', '--literal-pathspecs', *args, **options)


def default_branch(repo):
    head = git(repo, 'symbolic-ref', '-q', '--short', 'refs/remotes/origin/HEAD', check=False).strip()
    for name in filter(None, [head.partition('/')[2], 'main', 'master']):
        if git(repo, 'rev-parse', '-q', '--verify', 'refs/remotes/origin/' + name, check=False):
            return name
    return None


class Traces:
    def __init__(self, policy):
        self.home = Path.home().resolve()
        self.policy = policy.resolve()
        self.skills, self.links, self.texts, self.commands, self.vendor = [], [], [], [], []
        self.repos, self.history, self.unreadable = [], [], []
        self.walk()

    def walk(self):
        """Visit the home folder once. Plugins and system bundles are entered too, marked as bundled."""
        stack = [(self.home, False, None, None, False)]
        while stack:
            folder, bundled, repo, owner, guide = stack.pop()
            try:
                with os.scandir(folder) as found:
                    entries = sorted(found, key=lambda e: e.name)
            except OSError:
                self.unreadable.append(str(folder))
                continue
            names = {e.name for e in entries}
            if names & {'conda-meta', 'pyvenv.cfg'}:
                continue
            parts = folder.relative_to(self.home).parts
            hidden = any(p.startswith('.') for p in parts)
            client = bool(parts) and parts[0].startswith('.')
            if '.git' in names and not bundled:
                repo = folder
                self.repos.append(repo)
            if 'SKILL.md' in names:
                owner = dict(path=folder, repo=repo, bundled=bundled,
                             name=skill_name(read_text(folder / 'SKILL.md'), folder.name))
                self.skills.append(owner)
            for entry in entries:
                path, low = folder / entry.name, entry.name.lower()
                if entry.is_symlink():
                    if not bundled:
                        self.links.append((path, Path(os.path.realpath(path)), repo))
                elif entry.is_dir(follow_symlinks=False):
                    if low == '.trash' and parts or 'backup' in low or low in ('archive', '_work'):
                        self.history.append(('copies', path))
                    elif low in SKIP or not parts and entry.name in MEDIA or low.endswith('.photoslibrary'):
                        continue
                    elif not bundled and (client and low in PACKAGES or low == '.system'):
                        stack.append((path, True, repo, None, False))
                    elif not bundled and (client and low in COPIES or not parts and low == '.cache'):
                        self.history.append(('copies', path))
                    elif not bundled and client and low in LOGS:
                        self.history.append(('logs', path))
                        if entry.name == 'projects':
                            stack.extend((m, False, None, None, True) for m in path.glob('*/memory'))
                    else:
                        stack.append((path, bundled, repo, owner, guide or
                                      low in GUIDES and (hidden or not parts)))
                elif not bundled:
                    if client and entry.name.endswith('.jsonl') or entry.name == '.claude.json':
                        self.history.append(('logs', path))
                    elif (entry.name in RULES or guide or owner and low.endswith('.md')
                          or folder == repo and entry.name == 'README.md' or hidden and entry.name in SETTINGS
                          or (folder.name, entry.name) == (self.policy.parent.name, self.policy.name)):
                        self.texts.append((path, owner, repo))
                    if hidden and folder.name in ('commands', 'agents', 'prompts') and low.endswith('.md'):
                        self.commands.append((path, repo))
                elif owner and low.endswith('.md') and not {'marketplaces', 'vendor_imports'} & set(parts):
                    self.vendor.append(path)

    def bodies(self, name):
        own = [s for s in self.skills if name in (s['path'].name, s['name'])]
        roots = [s['path'] for s in own if not s['bundled']]
        rows = [dict(path=s['path'], kind='folder', repo=s['repo']) for s in own if not s['bundled']
                and not any(r in s['path'].parents for r in roots)]
        for path, real, repo in self.links:
            if any(r in path.parents for r in roots):
                continue
            if any(r == real or r in real.parents for r in roots) or path.name == name and path.parent.name == 'skills':
                rows.append(dict(path=path, kind='link', repo=repo, target=str(real)))
        rows += [dict(path=p, kind='file', repo=r) for p, r in self.commands if p.stem == name]
        # A marketplace is only a list of what could be installed.
        return rows, [s['path'] for s in own if s['bundled']
                      and not {'marketplaces', 'vendor_imports'} & set(s['path'].parts)], roots

    def references(self, names):
        """Calls and unclear lines for many names while reading every file once."""
        search = {name: (Mentions(name), self.bodies(name)[2]) for name in names}
        calls, unclear = [], []
        for path, owner, repo in self.texts:
            if placeholder(path):
                self.unreadable.append(str(path) + '（未下载到本机）')
                continue
            text = read_text(path)
            low = text.lower()
            for name, (mentions, roots) in search.items():
                if name.lower() not in low or any(r in path.parents for r in roots):
                    continue
                found, other = mentions.find(path, text)
                row = dict(name=name, path=path, repo=repo, skill=owner and owner['name'])
                calls += [dict(row, text=line, auto=auto) for line, auto in found]
                unclear += [dict(row, text=line) for line in other]
        return calls, unclear

    def supplied(self, name, bundled):
        """Files of installed plugins that call the skill. Shown only: an edit there is lost with the next update."""
        mentions = Mentions(name)
        return [p for p in self.vendor if not any(b in p.parents for b in bundled)
                and mentions.find(p, read_text(p))[0]]

    def tracked(self, name, roots):
        """Installers and markers in tracked code, plus a count of documents."""
        mentions = Mentions(name)
        seen = {path for path, _, _ in self.texts}
        installers, markers, documents = [], {}, set()

        def search(repo):
            try:
                files = git(repo, 'ls-files', '-z', check=False, timeout=20).split('\0')
                if any(placeholder(repo / f) for f in ['.git/index', *files]):
                    self.unreadable.append(str(repo) + '（有文件未下载到本机）')
                    return repo, ''
                return repo, git(repo, 'grep', '-zInFi', '-e', name, check=False, timeout=30)
            except subprocess.TimeoutExpired:
                self.unreadable.append(str(repo))
                return repo, ''

        with ThreadPoolExecutor(6) as pool:
            results = list(pool.map(search, self.repos))
        for repo, output in results:
            for line in output.split('\n'):
                file, _, rest = line.partition('\0')
                path, text = repo / file, rest.partition('\0')[2]
                if any(r in path.parents for r in roots):
                    continue
                for match in mentions.marker.findall(text):
                    markers.setdefault(match, set()).add(str(path))
                if path in seen or not mentions.call.search(text):
                    continue
                parts = {p.lower() for p in Path(file).parts}
                if (path.suffix in CODE and re.search('skills/' + re.escape(name) + r'(?![\w-])', text)
                        and not parts & {'test', 'tests', 'archive'}):
                    installers.append(dict(name=name, path=path, repo=repo, skill=None, text=text, auto=False))
                else:
                    documents.add(path)
        return installers, [dict(marker=m, files=sorted(f)) for m, f in sorted(markers.items())], documents

    def records(self, name):
        """Count history only. It is never part of what has to reach zero."""
        mentions = Mentions(name)
        quick = [v.encode() for v in {name, name.lower(), name.capitalize()}]

        def files(base):
            if base.is_file():
                yield base
            for folder, dirs, names in os.walk(base):
                dirs[:] = [d for d in dirs if d.lower() not in SKIP and d != 'memory']
                yield from (Path(folder) / n for n in names)

        def mentioned(path):
            try:
                if not path.is_file() or path.is_symlink() or placeholder(path):
                    return False
                data = path.read_bytes()
            except OSError:
                return False
            # Look only around each hit: one log can hold hundreds of megabytes.
            for word in quick:
                at = data.find(word)
                while at >= 0:
                    if mentions.call.search(data[max(0, at - 60):at + len(word) + 20].decode('utf-8', 'replace')):
                        return True
                    at = data.find(word, at + 1)
            return False

        logs = [f for kind, base in self.history if kind == 'logs' for f in files(base)
                if f.suffix in ('.jsonl', '.json', '.log', '.txt', '.md')]
        copies = [f for kind, base in self.history if kind == 'copies' for f in files(base)
                  if f.name == 'SKILL.md' or f.name in RULES]
        with ThreadPoolExecutor(4) as pool:
            return dict(logs=sum(pool.map(mentioned, logs)),
                        copies=sum(f.name == 'SKILL.md' and f.parent.name == name or mentioned(f) for f in copies))


def handling(row):
    """How one item may be changed. Unsaved work is listed, never touched."""
    path, repo = row['path'], row['repo']
    link = row.get('kind') == 'link'
    plain = 'unlink' if link else 'move' if 'kind' in row else 'edit'
    if repo is None:
        return plain, ''
    if git(repo, 'status', '--porcelain', '--untracked-files=all', '--', path.relative_to(repo)):
        if link and not git(repo, 'ls-files', '--', path.relative_to(repo)):
            return plain, ''
        return 'held', '有未提交改动'
    if path == repo:
        if not (repo / '.git').is_dir() or git(repo, 'log', '--oneline', '-1', '--branches', '--not', '--remotes'):
            return 'held', '整个仓库还有未推送的提交，或是 worktree'
        return plain, ''
    if not git(repo, 'ls-files', '--', path.relative_to(repo)):
        return plain, ''
    branch = git(repo, 'symbolic-ref', '-q', '--short', 'HEAD', check=False).strip()
    if not branch:
        return 'held', '临时检出，没有分支'
    return ('pr' if branch == default_branch(repo) else 'commit'), ''


def saved_folder(name):
    return Path.home() / 'Library/Application Support/MacHost/retired' / name


def trace(policy, name, count=True):
    found = Traces(policy)
    bodies, bundled, roots = found.bodies(name)
    calls, unclear = found.references([name])
    installers, markers, documents = found.tracked(name, roots)
    for row in bodies + calls + installers:
        row['action'], row['reason'] = handling(row)
    listed = json.loads(read_file(policy)).get('retired', [])
    return dict(name=name, listed=name in listed, bodies=bodies, references=calls + installers, unclear=unclear,
                markers=markers, plugins=[dict(plugin=package(p), path=p) for p in bundled],
                supplied=found.supplied(name, bundled), needed_by=sorted({r['skill'] for r in calls if r['skill']}),
                records=dict(found.records(name), documents=len(documents)) if count else None,
                confirmed=(saved_folder(name) / 'confirm.json').is_file(), unreadable=found.unreadable, errors=[])


class Retirement:
    """Confirmed once: change references, then remove bodies, then search again."""
    def __init__(self, policy, name, confirm=None):
        self.policy, self.name, self.mentions = policy.resolve(), name, Mentions(name)
        self.folder = saved_folder(name)
        self.saved = self.folder / time.strftime('%Y%m%d-%H%M%S')
        self.notes = []
        self.kept = 0
        # One confirmation is stored so that work can continue after a merge.
        self.choice = json.loads(read_file(confirm or self.folder / 'confirm.json', 8 * 1024 * 1024))
        self.edits = {(r['path'], r['text']): r['new'] for r in self.choice['references']}
        self.fresh = confirm is not None

    def run(self):
        report = trace(self.policy, self.name, count=False)
        new = [str(r['path']) for r in report['bodies'] if str(r['path']) not in self.choice['bodies']]
        new += [str(r['path']) for r in report['references'] if (str(r['path']), r['text']) not in self.edits]
        if not self.fresh:
            # Unsaved work had no wording to confirm. Once it is saved, ask for one.
            new += [str(r['path']) for r in report['references'] if not r['auto'] and r['action'] != 'held'
                    and self.edits.get((str(r['path']), r['text']), '') is None]
        if new:
            return dict(report, state='changed', new=new, notes=[])
        for row in report['references']:
            text = self.edits[str(row['path']), row['text']]
            if not row['auto'] and row['action'] != 'held' and (text is None or self.mentions.call.search(text)):
                raise ValueError(f"{row['path']} 的引用还没有改好")
        if self.fresh:
            self.folder.mkdir(parents=True, exist_ok=True)
            (self.folder / 'confirm.json').write_text(json.dumps(self.choice, ensure_ascii=False, indent=2))
        rows = report['references']
        if not report['listed']:
            repo = next((r for r in self.policy.parents if (r / '.git').exists()), None)
            row = dict(path=self.policy, repo=repo)
            row['action'], row['reason'] = handling(row)
            rows = rows + [row]
        if rows:
            self.apply(rows, '改掉引用', 'refs')
            report = trace(self.policy, self.name, count=False)
        if report['bodies'] and report['listed'] and not report['references']:
            self.apply(report['bodies'], '删除本体', 'body')
            report = trace(self.policy, self.name, count=False)
        self.notes += [f"插件 {p['plugin']} 仍自带这个技能，请停用整个插件" for p in report['plugins']]
        done = report['listed'] and not (report['references'] or report['bodies'] or report['plugins'])
        state = 'waiting' if not done else 'unchecked' if report['unreadable'] else 'retired'
        return dict(report, state=state, new=[], notes=self.notes)

    def apply(self, rows, title, step):
        shared = {}
        for row in rows:
            path = row['path']
            if row['action'] == 'held':
                self.notes.append(f"{path}：{row['reason']}，没有动")
            elif row['action'] in ('pr', 'commit'):
                shared.setdefault((row['repo'], row['action']), set()).add(path)
            elif not os.path.lexists(path):
                continue
            elif row['action'] == 'unlink':
                self.keep(path, link=True)
                path.unlink()
            elif row['action'] == 'move':
                os.rename(path, self.keep(path))
            else:
                self.write(path, path)
        for (repo, action), paths in shared.items():
            files = sorted(p.relative_to(repo) for p in paths)
            try:
                if action == 'pr':
                    self.request(repo, files, title, step)
                else:
                    self.commit(repo, repo, files, title, step)
            except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
                self.notes.append(f'{repo}：{exc}')

    def keep(self, path, link=False):
        self.saved.mkdir(parents=True, exist_ok=True)
        self.kept += 1
        place = self.saved / f'{self.kept}-{path.name}'
        with (self.saved / '原位置.txt').open('a') as stream:
            print(place.name, path, '-> ' + os.readlink(path) if link else '', file=stream)
        return place

    def write(self, path, original):
        """Rewrite one file. `original` is the path that the confirmation names."""
        text = path.read_bytes().decode('utf-8')
        edits = {line: new for (name, line), new in self.edits.items() if name == str(original) and new is not None}
        result = text
        if path.suffix != '.json':
            lines = []
            for line in text.splitlines(keepends=True):
                body = line.rstrip('\r\n')
                new = edits.get(body)
                lines.append(line if new is None else new + line[len(body):] if new else '')
            result = ''.join(lines)
        else:
            data = json.loads(text)
            gone = []
            pruned = self.mentions.swap(self.mentions.prune(data, gone), edits)
            listing = original == self.policy and self.name not in data.get('retired', [])
            if listing:
                pruned['retired'] = sorted(data.get('retired', []) + [self.name])
            if gone or listing or pruned != data:
                result = json.dumps(pruned, ensure_ascii=False, indent=2) + '\n'
        if self.mentions.find(path, result)[0]:
            raise ValueError(f'{original} 与确认时的内容不同，请先更新这个仓库')
        if result == text:
            return False
        if path == original and not self.inside(path):
            shutil.copy2(path, self.keep(path))
        part = path.with_name(path.name + '.machost')
        try:
            part.write_bytes(result.encode())
            shutil.copymode(path, part)
            os.replace(part, path)
        finally:
            part.unlink(missing_ok=True)
        return True

    @staticmethod
    def inside(path):
        return any((p / '.git').exists() for p in path.parents)

    def commit(self, tree, repo, files, title, step):
        """Commit only these paths in one checkout. Return whether anything changed."""
        present = [f for f in files if os.path.lexists(tree / f)]
        try:
            if step == 'body':
                if present:
                    git(tree, 'rm', '-rq', '--', *present)
                changed = bool(present)
            else:
                changed = any([self.write(tree / f, repo / f) for f in present])
            if changed:
                git(tree, 'commit', '-qm', f'退役技能 {self.name}：{title}', '--', *present)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            # These paths were clean before, so HEAD holds exactly what was there.
            git(tree, 'checkout', '-q', 'HEAD', '--', *present, check=False)
            raise
        return changed

    def request(self, repo, files, title, step):
        base = default_branch(repo)
        git(repo, 'fetch', '-q', 'origin', base)
        # Name our own repository. For a fork, gh would otherwise pick the upstream owner's.
        url = git(repo, 'config', 'remote.origin.url').strip()
        slug = re.search(r'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?$', url)
        if not slug:
            raise ValueError('origin 不是 GitHub 仓库，请手动处理')
        prefix = f"retire/{re.sub(r'[^A-Za-z0-9.-]+', '-', self.name)}-{step}"
        branch = prefix + time.strftime('-%Y%m%d%H%M%S')
        with tempfile.TemporaryDirectory() as temp:
            tree = Path(temp) / 'tree'
            git(repo, 'worktree', 'add', '-q', '-b', branch, tree, 'origin/' + base)
            try:
                if not self.commit(tree, repo, files, title, step):
                    # Already merged. Only this checkout is behind.
                    git(repo, 'merge', '-q', '--ff-only', 'origin/' + base)
                    return
                rows = json.loads(tool(repo, 'gh', 'pr', 'list', '-R', slug[1], '--state', 'open', '--limit', '200',
                                       '--json', 'headRefName,url'))
                url = next((r['url'] for r in rows if r['headRefName'].startswith(prefix + '-')), None)
                if url is None:
                    git(tree, 'push', '-q', 'origin', branch)
                    url = tool(tree, 'gh', 'pr', 'create', '-R', slug[1], '--head', branch, '--base', base, '--title',
                               f'退役技能 {self.name}：{title}', '--body',
                               '由 MacHost 资源管理按已确认的清单生成。合并后在 MacHost 里点“继续”。').strip()
                self.notes.append('等待合并 ' + url)
            finally:
                git(repo, 'worktree', 'remove', '--force', tree, check=False)
                git(repo, 'branch', '-qD', branch, check=False)


def live(result, policy, path, before=None):
    """Add owners, callers and the retirement list to the catalog."""
    keys = ('references', 'places', 'retired', 'unreadable')
    if path is None:
        result.update({k: (before or {}).get(k) for k in keys})
        result['alerts'] += [a for a in (before or {}).get('alerts', []) if a.startswith('retired ')]
        return
    retired = policy.get('retired', [])
    if not isinstance(retired, list) or not all(isinstance(n, str) and re.fullmatch(r'\w[\w.:-]*', n) for n in retired):
        raise ValueError('invalid retired names')
    found = Traces(path)
    # Retired names are searched everywhere, inside plugins and system bundles too. Other names that
    # exist only in a bundle are left out: they are managed as a plugin and have no callers to show.
    names = {s['name'] for s in found.skills if not s['bundled']} | set(retired)
    names = {n for n in names if re.fullmatch(r'\w[\w.:-]*', n)}
    calls, _ = found.references(sorted(names))
    places = {name: sorted(str(b['path']) for b in found.bodies(name)[0]) for name in sorted(names)}
    state = {}
    for name in retired:
        rows = sorted({str(r['path']) for r in calls if r['name'] == name})
        bundled = found.bodies(name)[1]
        bundles = sorted({package(p) for p in bundled})
        state[name] = dict(bodies=len(places[name]) + len(bundles), references=len(rows))
        result['alerts'] += [f'retired entry {name} 插件 {p}' for p in bundles]
        result['alerts'] += [f'retired entry {name} 本体 {p}' for p in places[name]]
        result['alerts'] += [f'retired entry {name} 引用 {p}' for p in rows]
        # Not an entry: nobody can edit these files, so a false match must not fail the daily check for good.
        result['alerts'] += [f'retired mention {name} 插件 {p}' for p in found.supplied(name, bundled)]
    result.update(places=places, retired=state, unreadable=found.unreadable, references=[
        dict(name=r['name'], path=r['path'], text=r['text'][:200], skill=r['skill']) for r in calls])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('policy', type=Path)
    parser.add_argument('previous', type=Path, nargs='?')
    parser.add_argument('--catalog', action='store_true')
    native = parser.add_mutually_exclusive_group()
    native.add_argument('--apply-links', action='store_true')
    native.add_argument('--codex-list', type=Path)
    native.add_argument('--codex', action='store_true')
    native.add_argument('--trace', metavar='NAME', help='search for every trace of one skill')
    native.add_argument('--retire', metavar='NAME', help='start with --confirm, or continue')
    parser.add_argument('--confirm', type=Path)
    parser.add_argument('--traces', action='store_true', help='refresh owners and callers in the catalog')
    args = parser.parse_intermixed_args()
    try:
        if args.trace or args.retire:
            result = (trace(args.policy, args.trace) if args.trace else
                      Retirement(args.policy, args.retire, args.confirm).run())
            print(json.dumps(result, ensure_ascii=False, indent=2, default=str))
            return 0
        policy = json.loads(read_file(args.policy))
        if not isinstance(policy, dict) or not any(policy.get(k) for k in
                ('roots', 'plugins', 'synced', 'packages')):
            raise ValueError('no inventory scope')
        identity = digest(json.dumps(policy, sort_keys=True).encode())
        before = None
        if args.previous:
            before = json.loads(read_file(args.previous, 16 * 1024 * 1024))
            if before.get('policy') != identity or before['errors']:
                raise ValueError('baseline incomplete or policy changed')
        audit = Audit(policy, before if args.catalog else None)
        if args.apply_links and (args.catalog or args.previous):
            raise ValueError('use link repair separately')
        result = audit.run(args.apply_links)
        result['policy'] = identity
        if before is not None:
            old, new = before['records'], result['records']
            if not result['errors']:
                result.update(added=sorted(new.keys() - old.keys()),
                              removed=sorted(old.keys() - new.keys()),
                              changed=sorted(k for k in old.keys() & new.keys() if old[k] != new[k]))
        if args.catalog:
            result.update(directories=audit.directories, files=audit.files,
                          reads=audit.reads, listings=audit.listings)
            evidence = None
            if args.codex_list:
                evidence = json.loads(read_file(args.codex_list, 8 * 1024 * 1024))
            elif args.codex:
                evidence = codex_list()
            catalog(result, policy, audit, evidence)
            try:
                live(result, policy, args.policy if args.traces else None, before)
            except (OSError, ValueError, TypeError, AttributeError, RuntimeError, KeyError) as exc:
                # The inventory is complete by now. Say what failed and keep it.
                result['errors'].append('references incomplete ' + str(exc))
            result.update(assets=audit.assets, reads=audit.reads, listings=audit.listings)
    except (OSError, ValueError, TypeError, AttributeError, RuntimeError, KeyError,
            subprocess.TimeoutExpired) as exc:
        result = dict(errors=[str(exc)])
    print(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True, default=str))
    return 2 if result['errors'] else 0


if __name__ == '__main__':
    sys.exit(main())
