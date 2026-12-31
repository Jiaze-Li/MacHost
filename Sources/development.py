"""Local development inventory. Never delete, fetch or execute a project."""
import json
import os
from pathlib import Path
import re
import selectors
import stat
import subprocess
import time

BUILDS = ('.build', 'node_modules', '.venv', '__pycache__', 'DerivedData')
CACHES = ('Library/Developer/Xcode/DerivedData', '.npm/_cacache', '.npm/_npx',
          '.cache/uv', 'Library/Caches/uv', 'Library/Caches/Homebrew')
VMS = ('.tart/vms', '.tart/cache', '.tart/tmp', 'Library/Application Support/MacHost/Tart',
       'Library/Application Support/MacHost/TartBuilds')


def local(path, device):
    # Skip directory links, mounts and offline placeholders, including parents.
    for part in [*reversed(path.parents), path]:
        if part == Path('/'):
            continue
        s = part.lstat()
        if not stat.S_ISDIR(s.st_mode) or s.st_flags & 0x40000000 or part.name == '..':
            return False
    return s.st_dev == device


def allocated(root, device, deadline, exclude=()):
    size = skipped = 0
    links = set()
    left = 300000

    def walk(fd, depth):
        nonlocal size, skipped, left
        with os.scandir(fd) as entries:
            for item in entries:
                left -= 1
                if left < 0 or time.monotonic() > deadline or depth >= 64:
                    raise TimeoutError
                s = item.stat(follow_symlinks=False)
                if (s.st_dev != device or s.st_flags & 0x40000000 or stat.S_ISLNK(s.st_mode)
                        or (depth == 0 and item.name in exclude)):
                    skipped += 1
                elif stat.S_ISDIR(s.st_mode):
                    child = os.open(item.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                    try:
                        if not os.path.samestat(s, os.fstat(child)):
                            raise OSError
                        walk(child, depth + 1)
                    finally:
                        os.close(child)
                elif stat.S_ISREG(s.st_mode):
                    if s.st_nlink > 1:
                        if s.st_ino in links:
                            continue
                        links.add(s.st_ino)
                    size += s.st_blocks * 512
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        walk(fd, 0)
    finally:
        os.close(fd)
    return size, skipped


def run(args, deadline, seconds=2):
    # Child output is bounded even if a checkout contains millions of entries.
    end = min(deadline, time.monotonic() + seconds)
    if time.monotonic() >= end:
        raise TimeoutError
    env = dict(PATH='/usr/bin:/bin', LC_ALL='C', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/dev/null', GIT_OPTIONAL_LOCKS='0', GIT_NO_LAZY_FETCH='1',
               GIT_ALLOW_PROTOCOL='', GIT_TERMINAL_PROMPT='0')
    data = bytearray()
    with subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=env) as proc, selectors.DefaultSelector() as poll:
        try:
            poll.register(proc.stdout, selectors.EVENT_READ)
            while True:
                if time.monotonic() >= end or not poll.select(end - time.monotonic()):
                    raise TimeoutError
                chunk = os.read(proc.stdout.fileno(), 65536)
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > 8 * 1024 * 1024:
                    raise ValueError
            if proc.wait(timeout=max(0, end - time.monotonic())) != 0:
                raise ValueError
        except subprocess.TimeoutExpired:
            raise TimeoutError
        finally:
            if proc.poll() is None:
                proc.kill()
    return data.decode('utf-8')


def git(repo, deadline, *args):
    return run(['/usr/bin/git', '--no-pager', '--no-lazy-fetch', '-C', repo,
                '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null',
                '-c', 'core.untrackedCache=false', '-c', 'core.preloadIndex=false',
                *args], deadline)


def dirty(repo, deadline):
    # Never call status/diff-files, which can execute a repository's clean filter.
    # Compare only cached index/object metadata, plus stat timestamps of tracked paths.
    if git(repo, deadline, 'ls-files', '--others', '--directory', '--exclude-standard', '-z'):
        return True
    if git(repo, deadline, 'diff-index', '--cached', '--no-ext-diff', '--no-textconv',
           '--ignore-submodules=all', '--name-only', '-z', 'HEAD', '--'):
        return True
    index = git(repo, deadline, 'ls-files', '--debug', '-z')
    offset = 0
    while offset < len(index):
        if time.monotonic() >= deadline:
            raise TimeoutError
        end = index.index('\0', offset)
        name = index[offset:end]
        if name.startswith('/') or '..' in name.split('/'):
            raise ValueError
        info = re.compile(r'  ctime: (\d+):(\d+)\n  mtime: (\d+):(\d+)\n[^\n]*\n[^\n]*\n  size: (\d+)\s+flags: [^\n]*\n').match(index, end + 1)
        if not info:
            raise ValueError
        cs, cn, ms, mn, size = map(int, info.groups())
        try:
            current = (repo / name).lstat()
        except FileNotFoundError:
            return True
        if (current.st_size, current.st_ctime_ns, current.st_mtime_ns) != (
                size, cs * 1000000000 + cn, ms * 1000000000 + mn):
            return True
        offset = info.end()
    return False


def inventory(repo, home, device, deadline, rows):
    blocks = git(repo, deadline, 'worktree', 'list', '--porcelain', '-z')
    heads = git(repo, deadline, 'for-each-ref', '--format=%(objectname) %(refname)', 'refs/heads')
    unique = set(git(repo, deadline, 'rev-list', '--branches', '--not', '--remotes').splitlines())
    branches = [line.split(' ', 1) for line in heads.splitlines()]
    local_only = [ref[len('refs/heads/'):] for tip, ref in branches if tip in unique]
    rows.append(dict(group='本地分支', title=repo.name, bytes=None, state='保留',
                     detail=f'{len(branches)} 个分支 · 本地远端引用未覆盖 {len(local_only)} 个 · ' +
                     '、'.join(local_only[:25]) + ('…' if len(local_only) > 25 else '')))
    for block in blocks.rstrip('\0').split('\0\0'):
        if len(rows) >= 256 or time.monotonic() > deadline:
            raise TimeoutError
        fields = dict(item.partition(' ')[::2] for item in block.split('\0'))
        if 'worktree' not in fields:
            raise ValueError
        path = Path(fields['worktree'])
        title = '~/' + str(path.relative_to(home)) if home in path.parents else str(path)
        label = fields.get('branch', '分离 HEAD').removeprefix('refs/heads/')
        size = None
        if 'locked' in fields:
            label += ' · 已锁定'
        try:
            if not (home / 'Downloads/scripts' in path.parents or home / '.codex/worktrees' in path.parents
                    or Path('/private/tmp') in path.parents):
                raise ValueError
            if not local(path, device) or path.stat().st_uid != os.getuid() or (path/'.git').is_symlink():
                raise ValueError
            marker = (path / '.git').lstat()
            if not (stat.S_ISREG(marker.st_mode) or stat.S_ISDIR(marker.st_mode)):
                raise ValueError
            identity = git(path, deadline, 'rev-parse', '--path-format=absolute',
                           '--git-common-dir', '--show-toplevel', 'HEAD').splitlines()
            if identity != [str(repo / '.git'), str(path), fields.get('HEAD')]:
                raise ValueError
            n = int(git(path, deadline, 'rev-list', '--count', 'HEAD', '--not', '--remotes'))
            label += f' · 未推送 {n}（按本地远端引用）'
            label += ' · 有未提交或元数据变化' if dirty(path, deadline) else ' · 未见未提交（按元数据）'
            code = home / 'Downloads/scripts'
            excluded = ('.git', '.claude') + (BUILDS if code in (path.parent, path.parent.parent) else ())
            size, skipped = allocated(path, device, deadline, excluded)
            label += f' · 跳过 {skipped} 项（含版本库和另计的构建目录）'
        except (OSError, ValueError, RuntimeError):
            label += ' · 核对不完整'
        rows.append(dict(group='工作树', title=title, detail=label, bytes=size, state='保留'))


def collect(home):
    rows, warnings = [], []
    deadline = time.monotonic() + 25
    device = home.stat().st_dev

    def measure(path, group):
        title = '~/' + str(path.relative_to(home)) if home in path.parents else str(path)
        try:
            if not local(path, device):
                warnings.append(title + ' · 链接或跨卷，未统计')
                return
        except FileNotFoundError:
            return
        except (OSError, RuntimeError):
            warnings.append(title + ' · 目录无法确认')
            return
        try:
            size, skipped = allocated(path, device, deadline)
            detail = f'普通文件分配量，跳过 {skipped} 项。未验证可再生成或有独立备份。'
        except (OSError, RecursionError):
            size, detail = None, '统计不完整或超过预算，空间未知'
        rows.append(dict(group=group, title=title, bytes=size, detail=detail, state='保留'))

    def projects(folder, descend):
        nonlocal left
        with os.scandir(folder) as entries:
            for entry in entries:
                left -= 1
                if left < 0 or time.monotonic() > deadline or len(rows) >= 256:
                    raise TimeoutError
                if (entry.name.startswith('.') or entry.name.lower() in ('archive', 'backups', 'backup')
                        or entry.name in BUILDS or not entry.is_dir(follow_symlinks=False)):
                    continue
                repo = Path(entry.path)
                try:
                    if not local(repo, device):
                        continue
                    for name in BUILDS:
                        measure(repo / name, '构建与依赖')
                    marker = repo / '.git'
                    if marker.is_symlink():
                        warnings.append(repo.name + ' · .git 是链接，请核对')
                    elif marker.is_dir():
                        inventory(repo, home, device, deadline, rows)
                    elif descend and not marker.exists():
                        projects(repo, False)
                except (OSError, ValueError, RuntimeError):
                    warnings.append(repo.name + ' · 项目信息不完整，请保留')

    left = 512
    code = home / 'Downloads/scripts'
    try:
        if not local(code, device):
            raise ValueError
        projects(code, True)
    except (OSError, ValueError, RuntimeError):
        warnings.append('~/Downloads/scripts 检查受限或已超出预算')
    for rel in CACHES:
        measure(home / rel, '开发缓存')
    for rel in VMS:
        measure(home / rel, '虚拟机与演练')
    for rel in ('.cache/spinlab', '.codex/worktrees'):
        measure(home / rel, '临时项目')
    if home == Path.home():
        temp = Path('/private/tmp') / f'claude-{os.getuid()}'
        try:
            if temp.lstat().st_uid == os.getuid():
                measure(temp, '临时项目')
        except FileNotFoundError:
            pass
        except OSError:
            warnings.append('会话临时目录不可读')
    try:
        files = run(['/usr/sbin/lsof', '-nP', '-Fpn0', '-u', str(os.getuid())], deadline, 4)
        opened = {field[1:] for field in files.split('\0') if field.startswith('n/')}
        if not opened:
            raise ValueError
    except (OSError, ValueError):
        opened = None
        warnings.append('无法核对当前用户的文件句柄，请保留')
    for row in rows:
        if row['group'] == '本地分支':
            continue
        path = row['title']
        if path.startswith('~/'):
            path = str(home / path[2:])
        if not opened:
            row['state'] = '占用未知'
        elif any(p == path or p.startswith(path + '/') for p in opened):
            row['state'] = '占用中'
        else:
            row['detail'] += ' · 未见本用户打开'
    return dict(rows=rows, warnings=warnings)


if __name__ == '__main__':
    print(json.dumps(collect(Path.home()), ensure_ascii=False))
