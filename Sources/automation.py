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
    elif name in ('python', 'python3', 'bash', 'sh', 'zsh', 'node'):
        operands = iter(args[1:])
        target = next(operands, '')
        if name.startswith('python'):
            while re.fullmatch('-[BIuE]+', target):
                target = next(operands, '')
    path = Path(target)
    if (not target.isprintable() or len(target) > 1024 or '..' in path.parts
            or home not in path.parents or path.suffix not in ('.py', '.sh', '.zsh', '.command', '.js', '.mjs', '.cjs')):
        return None
    return path


def _display(home, path):
    return '~/' + str(path.relative_to(home)) if home in path.parents else str(path)


def _health(home, path, interpreter):
    lines, issues = [], []
    for target, problem in [(path, '脚本缺失'), (interpreter, '解释器失效')]:
        if not target:
            continue
        if target == interpreter:
            lines.append('解释器 · ' + _display(home, target))
        if not target.is_absolute():
            issues.append('路径待核实')
            continue
        try:
            info = target.stat()
            if not stat.S_ISREG(info.st_mode) or (target == interpreter and not os.access(target, os.X_OK)):
                issues.append(problem)
        except (FileNotFoundError, NotADirectoryError):
            issues.append(problem)
        except OSError:
            issues.append('路径待核实')
    return lines, issues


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


def _disabled():
    try:
        reply = subprocess.run(['/bin/launchctl', 'print-disabled', f'gui/{os.getuid()}'],
                               capture_output=True, timeout=1, text=True, errors='replace')
        if not reply.returncode:
            return set(re.findall(r'^\s*"([\w.-]+)"\s*=>\s*disabled\s*$', reply.stdout, re.M))
    except (OSError, subprocess.SubprocessError):
        pass
    return set()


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
    state = '运行中' if running else '上次退出异常' if code and int(code[1]) else '已加载'
    return (state, '上次退出码 ' + code[1] if code else '退出码未知')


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


HOOKS = {
    '.claude/settings.json': 'Claude', '.claude/settings.local.json': 'Claude 本地',
    '.codex/hooks.json': 'Codex', '.gemini/settings.json': 'Gemini',
}
HOOK_NAMES = {
    '~/dotfiles/workspace-tidy/backups.py': 'AI 遗留备份管理',
    '~/.local/share/agent-guard/guard.py': 'AI 命令资源保护',
    '~/.local/share/agent-guard/desktop.py': 'AI 桌面操作保护',
    '~/.claude/hooks/spinlab_desktop_build.sh': 'SpinLab 桌面构建（需显式启用）',
}


def _hook_target(home, command):
    import shlex
    if not isinstance(command, str) or len(command) > 4096 or not command.isprintable():
        return None
    try:
        args = shlex.split(command)
    except ValueError:
        return None
    if not args:
        return None
    interpreter = None
    if args[:2] == ['/bin/sh', '-c'] and len(args) == 4:
        # The backup wrapper passes its script as $0. Never execute shell text.
        if not re.search(r'(?:^|;\s*)exec /usr/bin/python3 (?:-[IBuE]+ )*"\$0"(?: [\w-]+)?$', args[2]):
            return None
        interpreter, target = Path('/usr/bin/python3'), args[3]
    elif Path(args[0]).name in ('python3', 'python', 'node', 'sh', 'bash', 'zsh'):
        interpreter = Path(args[0])
        target = next((a for a in args[1:] if not re.fullmatch('-[IBuE]+', a)), '')
    else:
        target = args[0]
    path = home / target[2:] if target.startswith('~/') else Path(target)
    if (home not in path.parents or '..' in path.parts or len(target) > 1024
            or re.search(r'[$`;&|<>()*?]', target) or path.suffix not in ('.py','.js','.sh','.zsh','.mjs','.cjs')):
        return None
    return path, interpreter


def _hook_entries(home, config):
    path = home / config
    try:
        target = path.resolve(strict=True)
    except FileNotFoundError:
        if path.is_symlink():
            raise
        return
    if home not in target.parents or target.stat().st_dev != home.stat().st_dev:
        raise ValueError()
    data = json.loads(_read(target))
    if not isinstance(data, dict) or not isinstance(data.get('hooks', {}), dict):
        raise ValueError()
    for event, groups in data.get('hooks', {}).items():
        if not re.fullmatch('[A-Za-z]{1,48}', event) or not isinstance(groups, list):
            raise ValueError()
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get('hooks'), list):
                raise ValueError()
            for hook in group['hooks']:
                if not isinstance(hook, dict):
                    raise ValueError()
                yield event, _hook_target(home, hook.get('command'))


def _hooks(home, rows, warnings, track):
    found = {}
    for config, client in HOOKS.items():
        try:
            for i, (event, target) in enumerate(_hook_entries(home, config)):
                if i >= 128:
                    raise ValueError()
                if not target:
                    warnings.append(client + ' · ' + event + ' 有入口无法解析')
                    continue
                path, interpreter = target
                found.setdefault(path, []).append((client, event, interpreter, config))
        except ERRORS:
            warnings.append(client + ' Hook 配置检查不完整')
    for path, entries in found.items():
        rel = _display(home, path)
        row = next((r for r in rows if r['group'] == '脚本正本' and r['scriptPath'] == rel), None)
        if row is None:
            row = dict(detail=rel)
            rows.append(row)
        details, issues = [row['detail']], set()
        for client, event, interpreter, config in entries:
            lines, problems = _health(home, path, interpreter)
            issues.update(problems)
            details.append(' · '.join([client, event, '~/' + config] + lines))
        if track:
            track('Hook/' + rel, HOOK_NAMES.get(rel, path.name), '\n'.join(sorted(details[1:])).encode())
        row['scriptPath'] = rel
        clients = '、'.join(dict.fromkeys(e[0] for e in entries))
        row.update(group='AI Hooks', title=HOOK_NAMES.get(rel, path.name),
                   trigger=f'{len(entries)} 个入口 · {clients}', detail='\n'.join(details),
                   state='、'.join(sorted(issues)) or '已配置', result='实际执行待核实')


def collect(home, notes=None, track=None):
    rows, warnings = [], []
    if notes is None:
        notes = _notes(home, warnings)
    disabled = _disabled()
    deadline = time.monotonic() + 6
    jobs = []
    try:
        jobs.extend(_jobs(home))
    except ERRORS:
        warnings.append('启动目录检查不完整，停用与退役操作受限')
    disk = None
    for path, job in jobs:
        label = job['Label']
        if not re.fullmatch(r'[a-zA-Z0-9_.-]{1,150}', label):
            warnings.append('跳过无效标签')
            continue
        note = notes.get(label, {
            'com.jack.spinlab-update': dict(name='SpinLab 应用更新', purpose='检查并安装符合条件的发布版本'),
            'com.jack.spinlab-closeout': dict(name='SpinLab 仓库同步与收尾', purpose='同步主分支，检查已合并的工作树'),
            'local.machost.tart-pressure': dict(name='隔离压力测试', purpose='检查隔离测试请求'),
        }.get(label, {}))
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
        if track:
            track('启动项/' + path.name, _text(note, 'name', label), plistlib.dumps(job, fmt=plistlib.FMT_BINARY))
        if label in disabled:
            state = '已禁用' if state == '未加载' else '已禁用 · ' + state
        detail = [_text(note, 'purpose', '用途待核实'), label + ' · ' + _trigger(job),
                  '~/' + str(path.relative_to(home)), source, code + ' · ' + _evidence(home, label)]
        script = _script_detail(home, job)
        if script:
            detail.insert(2, script)
            args = job.get('ProgramArguments', [])
            program = Path(job.get('Program', args[0] if args else ''))
            target = _script_path(home, job)
            lines, issues = _health(home, target, program if program != target else None)
            detail[3:3] = lines
            if issues:
                state += ' · ' + '、'.join(issues)
        row = dict(group='用户启动项', title=_text(note, 'name', label), state=state, bytes=None,
                   trigger=_trigger(job), result=detail[-1], purpose=detail[0])
        if script:
            row['scriptPath'] = _display(home, target)
        if managed(home, label):
            row['label'] = label
            detail.append('退役前先停用并核实依赖，保留正本')
        else:
            detail.append('只读 · 请通过原安装工具管理')
        row['detail'] = '\n'.join(detail)
        if label == 'com.user.autoeject-idle-disks':
            disk = row
        rows.append(row)
    for label, note in notes.items():
        if note.get('manual') is True or note.get('scriptOnly') is True:
            rows.append(dict(group='手动工具' if note.get('manual') else '脚本说明',
                             title=_text(note, 'name', '未命名'), state='仅登记', bytes=None,
                             trigger='手动' if note.get('manual') else '待核实',
                             purpose=_text(note, 'purpose', '用途待核实'), result='运行结果待核实',
                             detail=_text(note, 'purpose', '用途待核实') + '\n入口与运行结果待核实'))
            if label == 'desktop.eject' and note.get('manual'):
                _desktop_control(home, rows[-1])
            if label == 'desktop.eject' and disk and note.get('manual'):
                disk['detail'] += '\n关联手动工具 · ' + rows[-1]['title']
                rows[-1]['detail'] += '\n关联后台服务 · ' + disk['title']
    try:
        _scripts(home, jobs, rows, warnings)
    except ERRORS:
        warnings.append('脚本检查不完整，请核实 dotfiles 目录')
    _hooks(home, rows, warnings, track)
    for folder in (home / 'bin', home / '.local/bin'):
        try:
            if folder.exists():
                _commands(home, folder, rows, track)
        except ERRORS:
            warnings.append(_display(home, folder) + ' 命令检查不完整')
    return dict(rows=rows, warnings=warnings)


def _desktop_control(home, row):
    name = '外接盘自动弹出管理.command'
    script = home / 'dotfiles/mac-scripts/desktop' / name
    link = home / 'Desktop' / name
    try:
        if (link.is_symlink() and link.resolve(strict=True) == script.resolve(strict=True)
                and script.parent.resolve() == _root(home) / 'mac-scripts/desktop'
                and not script.is_symlink() and script.is_file()):
            row.update(state='入口已核实', scriptPath=_display(home, script),
                       detail=row['purpose'] + '\n' + _display(home, link))
    except ERRORS:
        pass


def _commands(home, folder, rows, track):
    if folder.resolve(strict=True) != folder:
        raise ValueError()
    indexed = {(home / r['scriptPath'][2:]).resolve(): r for r in rows
               if r['group'] in ('脚本正本', 'AI Hooks')}
    for path in _entries(folder, 128):
        rel = _display(home, path)
        try:
            target = path.resolve(strict=True)
            if home not in target.parents or not target.is_file():
                continue
            linked = indexed.get(target)
            if linked:
                if track:
                    track(rel, path.name, os.fsencode(target))
                linked['detail'] += '\n命令链接 · ' + rel
                if linked['group'] == '脚本正本':
                    linked['state'] = '有入口线索'
                continue
            if target.stat().st_size > 262144 or not _read(target).startswith(b'#!'):
                continue
            state = '可执行' if os.access(target, os.X_OK) else '无执行权限'
        except FileNotFoundError:
            state = '链接断开'
        except ERRORS:
            state = '待核实'
        if track:
            track(rel, path.name, os.fsencode(target) if state in ('可执行', '无执行权限') else state.encode())
        rows.append(dict(group='个人命令', title=path.name, detail=rel,
                         trigger='手动', state=state, result='实际执行待核实'))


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
    for path, content in scripts.items():
        rel = '~/dotfiles/' + str(path.relative_to(root))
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
        for title, items in [('启动项提及', refs), ('脚本提及', callers), ('可能调用', calls)]:
            if items:
                detail.append(title + ' · ' + '、'.join(sorted(items)[:10]))
        detail.append('按文件名提示，退役前须复核引用、停用入口并留存正本')
        rows.append(dict(group='脚本正本', title=path.name, scriptPath=rel, detail='\n'.join(detail),
                         state='有入口线索' if refs or callers else '入口待核实', bytes=None))


if __name__ == '__main__':
    print(json.dumps(collect(Path.home()), ensure_ascii=False))
