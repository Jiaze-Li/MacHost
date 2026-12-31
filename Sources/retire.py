"""Preview, back up and retire small, explicitly reviewed local directories."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile
import tempfile


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def digest(path):
    with path.open('rb') as stream:
        h = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
        return h.hexdigest()


def discover(repo, bases):
    """Report candidate clones only. Never feed results into removal."""
    suffix = re.escape(repo)
    url = re.compile(r'^\s*url\s*=\s*(?:https://github\.com/|git@github\.com:)' +
                     suffix + r'(?:\.git)?/?\s*$', re.I | re.M)
    matches = []

    def failed(error):
        raise error

    for base in bases:
        for folder, dirs, files in os.walk(base.resolve(strict=True), onerror=failed):
            if '.git' not in dirs:
                continue
            dirs.remove('.git')
            gitdir = Path(folder) / '.git'
            if gitdir.is_symlink():
                continue
            config = gitdir / 'config'
            if not config.is_symlink() and config.is_file():
                if url.search(config.read_text()):
                    matches.append(folder)
    return sorted(set(matches))


def validate(spec):
    require(set(spec) == {'repository', 'roots'}, 'expected repository and roots')
    require(re.fullmatch(r'[A-Za-z0-9][\w-]*/[A-Za-z0-9][\w.-]*',
                         spec['repository'], re.ASCII), 'invalid GitHub repository')
    roots = {}
    home = Path.home().resolve()
    for name, raw in spec['roots'].items():
        require(re.fullmatch(r'[A-Za-z0-9][\w-]{0,63}', name, re.ASCII), 'invalid label')
        path = Path(raw).expanduser()
        require(path.is_absolute() and home in path.parents and path.parent != home
                and path == path.resolve(strict=True) and path.is_dir(), 'unsafe root ' + raw)
        require(not os.path.ismount(path) and not (path / '.git').is_symlink()
                and not (path / '.git').is_file()
                and not (path / '.git/worktrees').exists()
                and not (path / '.git/objects/info/alternates').exists(), 'not standalone')
        for other in roots.values():
            require(path not in other.parents and other not in path.parents
                    and not path.samefile(other), 'overlapping roots')
        roots[name] = path
    require(roots, 'empty scope')
    return roots


def internal_target(root, path):
    # A link must survive restoring this one root under a different name.
    # Checking just the final realpath misses links that leave and re-enter.
    target = os.readlink(path)
    require(not os.path.isabs(target), 'absolute link')
    current = path.parent
    for part in Path(target).parts:
        if part == '..':
            require(current != root, 'link escapes root')
            current = current.parent
        else:
            current = current / part
            require(not current.is_symlink(), 'chained link')
    require(root in current.parents and current.exists()
            and path.resolve(strict=True) == current, 'external or broken link')
    return target


def snapshot(roots):
    entries = {}
    total = 0

    def visit(root, path, key, device):
        nonlocal total
        info = path.lstat()
        mode = stat.S_IMODE(info.st_mode)
        require(info.st_dev == device and len(entries) < 50000, 'mount or file count limit')
        if stat.S_ISDIR(info.st_mode):
            entries[key] = ('dir', mode, '')
            for child in sorted(path.iterdir()):
                visit(root, child, key + '/' + child.name, device)
        elif stat.S_ISLNK(info.st_mode):
            entries[key] = ('link', mode, internal_target(root, path))
        else:
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, 'special or shared ' + key)
            total += info.st_size
            require(total <= 256 * 1024 * 1024, 'size limit')
            if sys.platform == 'darwin':
                try:
                    fork = (path / '..namedfork/rsrc').stat()
                except FileNotFoundError:
                    pass
                else:
                    require(fork.st_size == 0, 'resource fork ' + key)
            entries[key] = ('file', mode, digest(path))

    for name, path in sorted(roots.items()):
        visit(path, path, name, path.lstat().st_dev)
    return entries


def review(spec, roots, entries):
    doc = {'repository': spec['repository'], 'paths': {k: str(v) for k, v in roots.items()},
           'entries': entries}
    doc['approval'] = hashlib.sha256(json.dumps(doc, sort_keys=True).encode()).hexdigest()
    return doc


def plan(spec):
    roots = validate(spec)
    return review(spec, roots, snapshot(roots))


def gh(*args):
    return subprocess.check_output(['gh', *args], text=True, timeout=180,
                                   env=dict(os.environ, GH_HOST='github.com', GH_PROMPT_DISABLED='1'))


def transfer(repo, tag, archive, download):
    metadata = json.loads(gh('api', 'repos/' + repo))
    require(metadata.get('private') is True and metadata['full_name'] == repo,
            'expected the named private repository')
    require(not metadata['archived'], 'archived target: select a writable private backup repository')
    tags = json.loads(gh('release', 'list', '-R', repo, '--limit', '100', '--json', 'tagName'))
    if tag not in [row['tagName'] for row in tags]:
        gh('release', 'create', tag, str(archive), '-R', repo, '--latest=false',
           '--title', tag, '--notes', 'Private retirement backup. SHA-256 ' + digest(archive))
    release = json.loads(gh('release', 'view', tag, '-R', repo, '--json', 'assets'))
    matches = [asset for asset in release['assets'] if asset['name'] == archive.name]
    require(len(matches) == 1 and matches[0].get('state') == 'uploaded'
            and matches[0].get('digest') == 'sha256:' + digest(archive),
            f'missing or mismatched backup asset for {tag}; no removal')
    gh('release', 'download', tag, '-R', repo, '--pattern', archive.name, '--output', str(download))


def pack(roots, entries, path):
    # Stable member order and headers allow a later retry to use the same release.
    with tarfile.open(path, 'w', dereference=False) as tar:
        for key in entries:
            label, _, relative = key.partition('/')
            source = roots[label] / relative
            info = tar.gettarinfo(str(source), arcname=key)
            info.uid = info.gid = info.mtime = 0
            info.uname = info.gname = ''
            if info.isfile():
                with source.open('rb') as stream:
                    tar.addfile(info, stream)
            else:
                tar.addfile(info)


def verify(path, entries):
    # Compare every member without extracting paths or executing archived code.
    restored = {}
    with tarfile.open(path, 'r:') as tar:
        for item in tar:
            key = item.name
            require(key not in restored and key in entries, 'unexpected member')
            if item.isfile():
                with tar.extractfile(item) as stream:
                    value = hashlib.sha256(stream.read()).hexdigest()
                kind = 'file'
            elif item.issym():
                kind, value = 'link', item.linkname
            else:
                require(item.isdir(), 'unexpected member type')
                kind, value = 'dir', ''
            restored[key] = (kind, item.mode, value)
    require(restored == entries, 'restored inventory mismatch')


def remove_tree(parent, name, key, entries):
    # Anchor all operations to already opened directories. Refuse symlink
    # substitutions and never remove an unlisted child, even during teardown.
    kind, mode, value = entries[key]
    info = os.stat(name, dir_fd=parent, follow_symlinks=False)
    require(stat.S_IMODE(info.st_mode) == mode, 'mode changed')
    if stat.S_ISDIR(info.st_mode):
        require(kind == 'dir', 'directory replaced')
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            require(os.path.samestat(info, os.fstat(fd)), 'directory changed')
            for child in os.listdir(fd):
                child_key = key + '/' + child
                require(child_key in entries, 'unlisted child')
                remove_tree(fd, child, child_key, entries)
        finally:
            os.close(fd)
        require(os.path.samestat(info, os.stat(name, dir_fd=parent, follow_symlinks=False)),
                'directory replaced during removal')
        os.rmdir(name, dir_fd=parent)
        return
    if stat.S_ISLNK(info.st_mode):
        require(kind == 'link' and os.readlink(name, dir_fd=parent) == value,
                'link changed')
    else:
        require(kind == 'file' and stat.S_ISREG(info.st_mode) and info.st_nlink == 1, 'file replaced')
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, 'rb') as stream:
            require(os.path.samestat(info, os.fstat(fd)), 'file replaced while opening')
            require(hashlib.sha256(stream.read()).hexdigest() == value, 'file changed')
    require(os.path.samestat(info, os.stat(name, dir_fd=parent, follow_symlinks=False)),
            'entry replaced')
    os.unlink(name, dir_fd=parent)


def stage_and_remove(roots, entries):
    # Move into private sibling directories on the same volume. Never walk
    # newly introduced paths for deletion. Preserve remaining data on error.
    # Unix readlink supports dir_fd on macOS. Never fall back to resolving
    # an absolute path on a Python build without that capability.
    if any(item[0] == 'link' for item in entries.values()):
        require(os.readlink in os.supports_dir_fd, 'readlink requires dir_fd support')
    staged = {}
    deleted = set()
    containers = []
    try:
        for key, root in roots.items():
            parent = Path(tempfile.mkdtemp(prefix='.retire-', dir=root.parent))
            containers.append(parent)
            print('Staging', root, 'at', parent / key, file=sys.stderr, flush=True)
            os.rename(root, parent / key)
            staged[key] = parent / key
        require(snapshot(staged) == entries, 'changed while staging')
        require(all(not os.path.lexists(p) for p in roots.values()), 'entry returned')
        for key, path in staged.items():
            fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                remove_tree(fd, key, key, entries)
                deleted.add(key)
                print('removed:', key, file=sys.stderr, flush=True)
            finally:
                os.close(fd)
    finally:
        for key, path in staged.items():
            if key in deleted:
                continue
            try:
                if os.path.lexists(roots[key]):
                    print('Original path occupied. Inspect', path, file=sys.stderr)
                    continue
                os.rename(path, roots[key])
                expected = {k: v for k, v in entries.items() if k.split('/')[0] == key}
                intact = snapshot({key: roots[key]}) == expected
                print('restored:' if intact else 'partial, recover from backup:', key, file=sys.stderr)
            except (OSError, ValueError, RuntimeError) as error:
                print('Inspect original and staged paths:', roots[key], path, error, file=sys.stderr)
        for path in containers:
            try:
                path.rmdir()
            except OSError:
                print('Preserved staging directory:', path, file=sys.stderr)
    require(all(not os.path.lexists(p) for p in roots.values()), 'entry returned')


def apply(spec, token, remove):
    roots = validate(spec)
    entries = snapshot(roots)
    require(review(spec, roots, entries)['approval'] == token, 'stale approval')
    tag = 'retirement-' + token[:24]
    with tempfile.TemporaryDirectory() as temp:
        archive = Path(temp) / 'snapshot.tar'
        download = Path(temp) / 'download.tar'
        pack(roots, entries, archive)
        verify(archive, entries)
        expected = digest(archive)
        require(plan(spec)['approval'] == token, 'changed before backup')
        transfer(spec['repository'], tag, archive, download)
        require(digest(download) == expected, 'download mismatch')
        verify(download, entries)
        require(plan(spec)['approval'] == token, 'changed after backup')
        if remove:
            print('Recovery:', spec['repository'], tag, expected, file=sys.stderr, flush=True)
            stage_and_remove(roots, entries)
    return dict(tag=tag, sha256=expected, entries=len(entries), removed=remove)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.argv[1:2] == ['discover']:
        parser.add_argument('repository')
        parser.add_argument('bases', type=Path, nargs='+')
        args = parser.parse_args(sys.argv[2:])
        print(json.dumps(discover(args.repository, args.bases), indent=2))
        return
    parser.add_argument('action', choices=['plan', 'backup', 'remove'])
    parser.add_argument('spec', type=Path)
    parser.add_argument('--approve')
    args = parser.parse_args()
    spec = json.loads(args.spec.read_text())
    if args.action == 'plan':
        result = plan(spec)
    else:
        result = apply(spec, args.approve, args.action == 'remove')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
