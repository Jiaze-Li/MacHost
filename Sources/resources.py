"""Bounded inventory and explicit missing-link repair of configured skill entries and tool components."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import subprocess
import signal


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
        self.mentions = set()
        self.names = {}
        self.roots = {}
        self.sources = {name: absolute(path).resolve(strict=True)
                        for name, path in policy.get('sources', {}).items()}
        self.left = 4096
        self.bytes_left = 32 * 1024 * 1024
        self.retired = policy.get('retired', [])
        if not isinstance(self.retired, list) or not all(
                isinstance(s, str) and s for s in self.retired):
            raise ValueError('invalid retired names')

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
            if (not self.retired and old.get('target') == str(target)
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
                    text = data.decode('utf-8-sig')
                    name = skill_name(text, path.parent.name)
            self.bytes_left -= fingerprint[2]
            if self.bytes_left < 0:
                raise ValueError('file budget exhausted')
            if skill:
                item['source'] = next((name for name, base in self.sources.items()
                                       if base in target.parents), 'unknown')
                item['name'] = name
                self.names.setdefault(name, set()).add(item['sha256'])
                if name in self.retired or path.parent.name in self.retired:
                    self.alerts.add('retired entry ' + key)
                for word in self.retired:
                    pattern = re.compile(r'(?<![\w-])' + re.escape(word) + r'(?![\w-])', re.I)
                    for number, line in enumerate(text.splitlines(), 1):
                        if pattern.search(line):
                            # Keep ordinary prose searchable without treating it as a call.
                            quoted = re.search(r'[`/]' + re.escape(word) + r'[`/ ]', line, re.I)
                            gate = re.search(re.escape(word) + r' (?:merge )?gates?\b', line, re.I)
                            bucket = self.alerts if quoted or gate else self.mentions
                            bucket.add(f'reference {word} {key}:{number}')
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
                if (key in seen or key in self.policy.get('absent', []) or
                        root != root.resolve(strict=True) or not root.is_dir()):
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
        unknown = set(self.policy) - {'roots', 'retired', 'tools', 'containers',
                                      'plugins', 'synced', 'lock', 'sources', 'packages', 'clients', 'keep', 'links', 'absent'}
        if unknown:
            raise ValueError('unknown policy keys ' + str(sorted(unknown)))
        absent = self.policy.get('absent', [])
        if not isinstance(absent, list) or any(not isinstance(k, str) or '/' not in k for k in absent):
            raise ValueError('expected retired entry keys')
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
        for name, parts in self.policy.get('tools', {}).items():
            for role, value in parts.items():
                key = f'{name}/{role}'
                path = absolute(value)
                should_retire = name in self.retired and role not in ('source', 'archive')
                try:
                    try:
                        path.lstat()
                    except FileNotFoundError:
                        if not should_retire:
                            self.alerts.add('missing ' + key)
                        continue
                    if should_retire:
                        self.alerts.add('retired residue ' + key)
                    self.record('tool:' + key, path)
                except (OSError, ValueError, RuntimeError) as exc:
                    self.errors.append(f'{key}: {exc}')
        for key in absent:
            if key in self.records:
                self.alerts.add('retired entry ' + key)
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
                    alerts=sorted(self.alerts), mentions=sorted(self.mentions))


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
        if key.startswith('tool:'):
            continue
        path = item['target'] if item['kind'] != 'dangling' else item['path']
        if item['kind'] == 'file' and path != item['path']:
            watch.add(str(Path(path).parent))
        row = grouped.setdefault(path, dict(target=path, entries=[], name=item.get('name', key.split('/')[-1]),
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
                    grouped[path] = dict(target=path, entries=[], name=item['name'],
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('policy', type=Path)
    parser.add_argument('previous', type=Path, nargs='?')
    parser.add_argument('--catalog', action='store_true')
    native = parser.add_mutually_exclusive_group()
    native.add_argument('--apply-links', action='store_true')
    native.add_argument('--codex-list', type=Path)
    native.add_argument('--codex', action='store_true')
    args = parser.parse_intermixed_args()
    try:
        policy = json.loads(read_file(args.policy))
        if not isinstance(policy, dict) or not any(policy.get(k) for k in
                ('roots', 'tools', 'plugins', 'synced', 'packages')):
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
            result.update(assets=audit.assets, reads=audit.reads, listings=audit.listings)
    except (OSError, ValueError, TypeError, AttributeError, RuntimeError, KeyError) as exc:
        result = dict(errors=[str(exc)])
    print(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True))
    return 2 if result['errors'] else 0


if __name__ == '__main__':
    sys.exit(main())
