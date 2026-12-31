"""Read-only user LaunchAgent inventory. Never run a script or echo its arguments."""
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import time
from xml.parsers.expat import ExpatError

SOURCES = {
    'com.jack.clean-build-cache': 'mac-scripts/launchd',
    'com.jack.clean-instruments-trace': 'mac-scripts/launchd',
    'local.telegram-clean': 'mac-scripts/launchd',
    'com.jack.workspace-tidy': 'workspace-tidy',
    'local.machost.files': 'machost',
}
ERRORS = (OSError, ValueError, TypeError, OverflowError, RuntimeError, plistlib.InvalidFileException, ExpatError)


def _read(path, limit=262144, private=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit or getattr(info, 'st_flags', 0) & 0x40000000:
            raise ValueError('not a local file')
        if private and (info.st_uid != os.getuid() or info.st_mode & 0o022 or info.st_nlink != 1):
            raise ValueError('unsafe file')
        data = os.read(fd, limit + 1)
        if len(data) != info.st_size:
            raise ValueError('incomplete file')
        return data
    finally:
        os.close(fd)


def _root(home):
    root = (home / 'dotfiles').resolve(strict=True)
    if home not in root.parents or root.stat().st_dev != home.stat().st_dev:
        raise ValueError('unknown root')
    return root


def _jobs(home):
    folder = home / 'Library/LaunchAgents'
    if folder.resolve(strict=True) != folder:
        raise ValueError('indirect folder')
    incomplete = False
    for i, path in enumerate(folder.iterdir()):
        if i >= 128:
            raise ValueError('too many items')
        if path.suffix != '.plist':
            continue
        try:
            job = plistlib.loads(_read(path))
            if not isinstance(job, dict) or not isinstance(job.get('Label'), str):
                raise ValueError('invalid job')
        except ERRORS:
            incomplete = True
            continue
        yield path, job
    if incomplete:
        raise ValueError('partial inventory')


def managed(home, label):
    """Recheck immediately before action. Never authorize on a partial inventory."""
    if not isinstance(label, str) or label not in SOURCES:
        return False
    try:
        target = home / 'Library/LaunchAgents' / (label + '.plist')
        matches = [p for p, job in _jobs(home) if job['Label'] == label]
        source = _root(home) / SOURCES[label] / target.name
        return (matches == [target] and source.resolve(strict=True) == source
                and _read(source, private=True) == _read(target, private=True))
    except ERRORS:
        return False


def _trigger(job):
    result = []
    if job.get('RunAtLoad'):
        result.append('加载时')
    if job.get('KeepAlive'):
        result.append('保活')
    if type(job.get('StartInterval')) is int:
        result.append('每 %d 秒' % job['StartInterval'])
    calendar = job.get('StartCalendarInterval')
    if calendar is not None:
        if isinstance(calendar, dict) and set(calendar) == {'Hour', 'Minute'} and all(type(v) is int for v in calendar.values()):
            result.append('每天 %02d:%02d' % (calendar['Hour'], calendar['Minute']))
        else:
            result.append('日历计划')
    if job.get('WatchPaths') or job.get('QueueDirectories'):
        result.append('路径变化')
    return '、'.join(result) or '其他或未知'


def _script_path(home, job):
    """Recognize a literal script operand only. Never evaluate shell text."""
    args = job.get('ProgramArguments', [])
    if not isinstance(args, list) or not all(isinstance(a, str) for a in args):
        return None
    program = job.get('Program', args[0] if args else '')
    if not isinstance(program, str):
        return None
    name = os.path.basename(program)
    target = program
    if name in ('bash', 'sh', 'zsh') and args[1:2] in (['-c'], ['-lc']):
        # Only the leading Python invocation, with an explicitly quoted path.
        match = re.match(r'^\s*(?:/usr/bin/)?python3?(?:\s+-[BIuE]+)*\s+"(\$HOME/[^"$`\\]+)"(?=\s|;|$)',
                         args[2] if len(args) > 2 else '')
        if not match:
            return None
        target = str(home) + match[1][5:]
    elif name in ('python', 'python3', 'bash', 'sh', 'zsh'):
        operands = iter(args[1:])
        target = next(operands, '')
        if name.startswith('python'):
            while re.fullmatch('-[BIuE]+', target):
                target = next(operands, '')
    path = Path(target)
    if (not target.isprintable() or len(target) > 1024 or '..' in path.parts
            or home not in path.parents or path.suffix not in ('.py', '.sh', '.zsh', '.command')):
        return None
    return path


def _script_detail(home, job):
    path = _script_path(home, job)
    if path is None:
        return None
    detail = '配置脚本 · ~/' + str(path.relative_to(home))
    if home / 'Library/Application Support' not in path.parents:
        return detail
    try:
        info = path.lstat() if path.parent.resolve(strict=True) == path.parent else None
        if info and stat.S_ISREG(info.st_mode) and info.st_dev == home.stat().st_dev:
            return detail + ' · 修改于 ' + time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(info.st_mtime))
    except ERRORS:
        pass
    return detail + ' · 文件待核实'


def _status(path, label, deadline):
    unknown = ('待核实', '退出码未知')
    if time.monotonic() >= deadline:
        return unknown
    try:
        reply = subprocess.run(['/bin/launchctl', 'print', 'gui/%s/%s' % (os.getuid(), label)],
                               capture_output=True, timeout=0.5,
                               text=True, errors='replace')
    except (OSError, subprocess.SubprocessError):
        return unknown
    if reply.returncode == 113 and f'Could not find service "{label}" in domain' in reply.stderr:
        return '未加载', '退出码未知'
    if reply.returncode or ('\tpath = ' + str(path)) not in reply.stdout.splitlines():
        return unknown
    code = re.search(r'^\tlast exit code = (-?\d+)$', reply.stdout, re.M)
    running = '\tstate = running' in reply.stdout.splitlines()
    return ('运行中' if running else '已加载', '上次退出码 ' + code[1] if code else '退出码未知')


def _notes(home, warnings):
    try:
        notes = json.loads(_read(home / 'Library/Application Support/MacHost/tasks.json', 131072))
        if not isinstance(notes, dict) or len(notes) > 128 or not all(isinstance(n, dict) for n in notes.values()):
            raise ValueError()
        return notes
    except FileNotFoundError:
        return {}
    except ERRORS:
        warnings.append('任务说明不可用')
        return {}


def _text(note, name, default):
    value = note.get(name)
    return value if isinstance(value, str) and 0 < len(value) <= 180 and value.isprintable() else default


def _evidence(home, label):
    root = home / 'Library/Application Support'
    try:
        if label == 'local.machost.files':
            report = json.loads(_read(root / 'MacHost/files.json', 2 << 20))
            if isinstance(report, dict) and all(type(report.get(k)) is int and report[k] >= 0 for k in ('count', 'skipped')):
                stamp = report.get('time')
                if type(stamp) in (float, int) and 0 < stamp <= time.time():
                    return ('统计 ' + time.strftime('%Y-%m-%d %H:%M', time.localtime(stamp))
                            + ' · %d 个文件 · %d 处未读取' % (report['count'], report['skipped'])
                            + (' · 已过期' if time.time() - stamp > 90000 else ''))
        if label == 'com.jack.workspace-tidy':
            log = _read(root / 'workspace-tidy/log.jsonl', 2 << 20).splitlines()
            record = json.loads(log[-1]) if log else None
            if isinstance(record, dict) and type(record.get('applied')) is bool and isinstance(record.get('errors'), list):
                state = '已执行' if record['applied'] else '仅预览'
                if record['errors']:
                    state += ' · 有错误'
                stamp = record.get('time')
                if type(stamp) in (float, int) and 0 < stamp <= time.time():
                    return '最近整理记录 ' + time.strftime('%Y-%m-%d %H:%M', time.localtime(stamp)) + ' · ' + state
    except ERRORS:
        pass
    return '业务结果待核实'


def collect(home, notes=None):
    rows, warnings = [], []
    if notes is None:
        notes = _notes(home, warnings)
    deadline = time.monotonic() + 6
    jobs = []
    try:
        jobs.extend(_jobs(home))
    except ERRORS:
        warnings.append('启动目录检查不完整，停用与退役操作受限')
    for path, job in jobs:
        label = job['Label']
        if not re.fullmatch(r'[a-zA-Z0-9_.-]{1,150}', label):
            warnings.append('跳过无效标签')
            continue
        note = notes.get(label, {})
        source = '正本待核实'
        if label in SOURCES:
            rel = SOURCES[label] + '/' + label + '.plist'
            try:
                original = _root(home) / rel
                if original.resolve(strict=True) == original:
                    source = ('正本一致' if _read(original) == _read(path) else '正本有差异') + ' · ~/dotfiles/' + rel
            except ERRORS:
                pass
        state, code = _status(path, label, deadline)
        detail = [_text(note, 'purpose', '用途待核实'), label + ' · ' + _trigger(job),
                  '~/' + str(path.relative_to(home)), source, code + ' · ' + _evidence(home, label)]
        script = _script_detail(home, job)
        if script:
            detail.insert(2, script)
        row = dict(group='用户启动项', title=_text(note, 'name', label), state=state, bytes=None,
                   trigger=_trigger(job), result=detail[-1], purpose=detail[0])
        if script:
            row['scriptPath'] = '~/' + str(_script_path(home, job).relative_to(home))
        if managed(home, label):
            row['label'] = label
            detail.append('退役前先停用并核实依赖，保留正本')
        else:
            detail.append('只读 · 请通过原安装工具管理')
        row['detail'] = '\n'.join(detail)
        rows.append(row)
    for label, note in notes.items():
        if note.get('manual') is True or note.get('scriptOnly') is True:
            rows.append(dict(group='手动工具' if note.get('manual') else '脚本说明',
                             title=_text(note, 'name', '未命名'), state='仅登记', bytes=None,
                             trigger='手动' if note.get('manual') else '待核实',
                             purpose=_text(note, 'purpose', '用途待核实'), result='运行结果待核实',
                             detail=_text(note, 'purpose', '用途待核实') + '\n入口与运行结果待核实'))
    try:
        _scripts(home, jobs, rows, warnings)
    except ERRORS:
        warnings.append('脚本检查不完整，请核实 dotfiles 目录')
    return dict(rows=rows, warnings=warnings)


def _entries(folder, limit):
    for i, path in enumerate(folder.iterdir()):
        if i >= limit:
            raise ValueError('too many entries')
        if path.name.isprintable():
            yield path


def _scripts(home, jobs, rows, warnings):
    root = _root(home)
    scripts = {}
    for name in ('mac-scripts', 'mac-scripts/desktop', 'workspace-tidy', 'agent-env'):
        folder = root / name
        if not folder.exists():
            continue
        if folder.resolve(strict=True) != folder:
            raise ValueError('redirected folder')
        for path in _entries(folder, 128):
            if path.suffix not in ('.command', '.py', '.sh', '.zsh', '') or path.name.startswith(('.', 'test_')):
                continue
            if path.is_symlink() or not path.is_file():
                continue
            if len(scripts) >= 64:
                raise ValueError('too many scripts')
            try:
                content = _read(path)
                if path.suffix or content.startswith(b'#!'):
                    scripts[path] = content
            except ERRORS:
                warnings.append('未读取脚本 ' + path.name)
    aliases = {}
    tools = home / '.local/bin'
    if tools.exists() and tools.resolve(strict=True) == tools:
        for path in _entries(tools, 128):
            if path.is_symlink():
                aliases.setdefault(path.resolve(), []).append('~/.local/bin/' + path.name)
    for path, content in scripts.items():
        rel = '~/dotfiles/' + str(path.relative_to(root))
        links = aliases.get(path, [])
        callers = [p.name for p, text in scripts.items() if p != path and path.name.encode() in text]
        calls = [p.name for p in scripts if p != path and p.name.encode() in content]
        refs = []
        for _, job in jobs:
            args = job.get('ProgramArguments', [])
            values = [job.get('Program')] + (args if isinstance(args, list) else [])
            if re.fullmatch(r'[a-zA-Z0-9_.-]{1,150}', job['Label']) and any(
                    isinstance(v, str) and path.name in v for v in values):
                refs.append(job['Label'])
        detail = [rel]
        for title, items in [('命令链接', links), ('启动项提及', refs), ('脚本提及', callers), ('可能调用', calls)]:
            if items:
                detail.append(title + ' · ' + '、'.join(sorted(items)[:10]))
        detail.append('按文件名提示，退役前须复核引用、停用入口并留存正本')
        rows.append(dict(group='脚本正本', title=path.name, scriptPath=rel, detail='\n'.join(detail),
                         state='有入口线索' if links or refs or callers else '入口待核实', bytes=None))


if __name__ == '__main__':
    print(json.dumps(collect(Path.home()), ensure_ascii=False))
