"""Read-only, bounded inventory of configured skill entries and tool components."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys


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


class Audit:
    def __init__(self, policy):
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

    def children(self, path):
        with os.scandir(path) as entries:
            for entry in entries:
                self.left -= 1
                if self.left < 0:
                    raise ValueError('directory budget exhausted')
                if not entry.name.startswith('.'):
                    yield entry

    def record(self, key, path, skill=False):
        if key in self.records:
            raise ValueError('duplicate resource ' + key)
        target = path.resolve(strict=True)
        item = dict(path=str(path), target=str(target))
        if target.is_dir() and not skill:
            item['kind'] = 'directory'
        else:
            data = read_file(target, min(1024 * 1024, self.bytes_left))
            self.bytes_left -= len(data)
            item.update(kind='file', sha256=digest(data))
            if skill:
                item['source'] = next((name for name, base in self.sources.items()
                                       if base in target.parents), 'unknown')
                text = data.decode('utf-8-sig')
                name = skill_name(text, path.parent.name)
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
            path = Path(entry.path)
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
            if not entry.is_dir(follow_symlinks=False):
                continue
            path = Path(entry.path)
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

    def run(self):
        unknown = set(self.policy) - {'roots', 'retired', 'tools', 'containers',
                                      'plugins', 'synced', 'lock', 'sources', 'packages'}
        if unknown:
            raise ValueError('unknown policy keys ' + str(sorted(unknown)))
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('policy', type=Path)
    parser.add_argument('previous', type=Path, nargs='?')
    args = parser.parse_args()
    try:
        policy = json.loads(read_file(args.policy))
        if not isinstance(policy, dict) or not any(policy.get(k) for k in
                ('roots', 'tools', 'plugins', 'synced', 'packages')):
            raise ValueError('no inventory scope')
        result = Audit(policy).run()
        result['policy'] = digest(json.dumps(policy, sort_keys=True).encode())
        if args.previous:
            before = json.loads(read_file(args.previous, 16 * 1024 * 1024))
            if before.get('policy') != result['policy'] or before['errors']:
                raise ValueError('baseline incomplete or policy changed')
            old, new = before['records'], result['records']
            if not result['errors']:
                result.update(added=sorted(new.keys() - old.keys()),
                              removed=sorted(old.keys() - new.keys()),
                              changed=sorted(k for k in old.keys() & new.keys() if old[k] != new[k]))
    except (OSError, ValueError, TypeError, AttributeError, RuntimeError, KeyError) as exc:
        result = dict(errors=[str(exc)])
    print(json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True))
    return 2 if result['errors'] else 0


if __name__ == '__main__':
    sys.exit(main())
