"""Appended to automation.py's definitions. Never load, unload or run a job."""
import ctypes
import hashlib
import pwd
import sys

PARK = Path('Library/Application Support/MacHost/lifecycle')


def _directories(home, parent, create=False):
    path = home
    for part in parent.relative_to(home).parts:
        path /= part
        if create:
            path.mkdir(mode=0o700, exist_ok=True)
        try:
            info = path.lstat()
        except FileNotFoundError:
            if create:
                raise
            return
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise ValueError('unsafe folder')


def _version(path):
    info = path.lstat()
    return (info.st_dev, info.st_ino, info.st_ctime_ns, info.st_size)


def _unloaded(label):
    try:
        probe = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}/{label}'],
                               capture_output=True, text=True, timeout=1)
        return probe.returncode == 113 and f'Could not find service "{label}" in domain' in probe.stderr
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        return False


def _choices(home, label):
    if label not in SOURCES or os.getuid() == 0:
        raise ValueError('not managed')
    agent = home / 'Library/LaunchAgents' / (label + '.plist')
    park = home / PARK
    _directories(home, agent.parent)
    _directories(home, park)
    paused, retired = (park / (label + suffix) for suffix in ('.paused', '.retired'))
    found = [p for p in (agent, paused, retired) if os.path.lexists(p)]
    if not found:
        return []
    if len(found) != 1:
        raise ValueError('multiple copies')
    current = found[0]
    source = _root(home) / SOURCES[label] / agent.name
    if current != agent:
        jobs = list(_jobs(home))
        original = _read(current, private=True)
        parsed = plistlib.loads(original)
        if (source.resolve(strict=True) != source or _read(source, private=True) != original
                or not isinstance(parsed, dict) or parsed.get('Label') != label
                or any(job['Label'] == label for _, job in jobs)):
            raise ValueError('not uniquely recoverable')
        state = '已退役' if current == retired else '已移出 · 下次登录停用'
        options = [('restore', current, agent, state, '恢复入口，下次登录生效，不主动启动', source)]
        if current == paused and _unloaded(label):
            options.append(('retire', current, retired, '已停用', '仅退役启动入口，保留原始配置和脚本，可恢复', source))
        return options
    if not managed(home, label):
        raise ValueError('not managed')
    return [('pause', current, paused, '已安装', '保留原件，下次登录停用，当前会话不变', source)]


def _fingerprint(item):
    action, current, destination, _, _, source = item
    identity = (action, str(current), str(destination), str(source), _version(current),
                _version(source), _version(current.parent)[:2])
    return hashlib.sha256(repr(identity).encode() + _read(current, private=True)).hexdigest()


def _token(item):
    try:
        destination = _version(item[2].parent)[:2]
    except FileNotFoundError:
        destination = None
    return hashlib.sha256(repr((_fingerprint(item), destination)).encode()).hexdigest()


def _move(home, item, token):
    _, current, destination, _, _, _ = item
    snapshot = _fingerprint(item)
    if token != _token(item):
        raise ValueError('changed')
    _directories(home, destination.parent, create=True)
    with_dir = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
    old = os.open(current.parent, with_dir)
    try:
        new = os.open(destination.parent, with_dir)
        try:
            if not all(os.path.samestat(os.fstat(fd), path.parent.lstat())
                       for fd, path in ((old, current), (new, destination))) or snapshot != _fingerprint(item):
                raise ValueError('changed')
            # Darwin RENAME_EXCL. Neither an existing file nor a symlink can be replaced.
            rename = ctypes.CDLL(None, use_errno=True).renameatx_np
            if rename(old, os.fsencode(current.name), new, os.fsencode(destination.name), 4):
                raise OSError(ctypes.get_errno(), 'move failed')
        finally:
            os.close(new)
    finally:
        os.close(old)


def _one_row_each(rows):
    """Show each job once: a script joins whatever starts or uses it.

    '脚本正本' only marks a script while collecting; it is never shown."""
    scripts = {r['scriptPath']: r for r in rows if r['group'] == '脚本正本'}
    owners = {r['scriptPath']: r for r in rows if r['group'] != '脚本正本' and r.get('scriptPath')}
    merged = set()
    for path, script in scripts.items():
        if path in owners:
            owners[path]['detail'] += '\n' + script['detail']
            merged.add(path)

    def users(path, seen):
        """Listed entries that reach this helper, possibly through another helper."""
        for caller in scripts[path]['callers']:
            if caller in seen:
                continue
            seen.add(caller)
            if caller in owners:
                yield owners[caller]
            elif caller in scripts:
                if scripts[caller].get('command'):
                    yield scripts[caller]
                else:
                    yield from users(caller, seen)

    for path, script in scripts.items():
        if path in merged or script.get('command'):
            continue
        found = list({id(row): row for row in users(path, {path})}.values())
        for row in found:
            row['detail'] += '\n使用脚本 · ' + path
        if found:
            merged.add(path)
    shown = [r for r in rows if r['group'] != '脚本正本' or r['scriptPath'] not in merged]
    for row in shown:
        if row['group'] == '脚本正本':
            row.update(group='手动运行', state='终端命令' if row.get('command') else '没找到调用')
    for row in rows:
        for key in ('scriptPath', 'callers', 'command'):
            row.pop(key, None)
    return shown


def inventory(home, track=None, system=None):
    issues = []
    notes = _notes(home, issues)
    report = collect(home, notes, track, system)
    rows, warnings = report['rows'], report['warnings']
    installed = {r['label']: r for r in rows if 'label' in r}
    warnings.extend(issues)
    for label in SOURCES:
        try:
            choices = _choices(home, label)
            if not choices:
                continue
            actions = [dict(action=item[0], detail=item[4], token=_token(item)) for item in choices]
            if choices[0][0] == 'pause':
                row = installed.get(label)
                if row is None:
                    raise ValueError('inventory changed')
            else:
                if label in installed:
                    raise ValueError('inventory changed')
                note = notes.get(label, {})
                job = plistlib.loads(_read(choices[0][1], private=True))
                path = _script_path(home, job)
                state = choices[-1][3]
                detail = [_text(note, 'purpose', '用途待核实'), label + ' · ' + _trigger(job),
                          _script_detail(home, job), _evidence(home, label)]
                row = dict(group='自动运行', label=label, title=_text(note, 'name', label),
                           state=state, purpose=detail[0], trigger=_trigger(job), result=detail[-1],
                           scriptPath=_script_key(home, path) if path else None,
                           detail='\n'.join(filter(None, detail)))
                rows.append(row)
            row['actions'] = actions
        except ERRORS:
            warnings.append(label + ' 无法核实唯一正本或安全路径，禁止操作')
    report['rows'] = _one_row_each(rows)
    return report


def _recent(home, system=None):
    import fcntl
    import tempfile
    folder = (home / PARK).parent
    _directories(home, folder, create=True)
    path = folder / 'automation-history.json'
    current = {}

    def track(key, title, definition):
        digest = hashlib.sha256
        current[digest(os.fsencode(key)).hexdigest()] = [title, digest(definition).hexdigest()]

    # Serialize sampling and replacement across overlapping viewer refreshes.
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        report = inventory(home, track, system)
        # History covers the user's folder; an unreadable system entry must not freeze it.
        if any(not w.startswith('系统启动目录') for w in report['warnings']):
            report['warnings'].append('清单不完整，未更新变更记录')
            return report
        try:
            old = json.loads(_read(path, 1 << 20, private=True))
        except FileNotFoundError:
            old = dict(entries=current, events=[])
        if (not isinstance(old, dict) or set(old) != {'entries', 'events'}
                or not isinstance(old['entries'], dict) or not isinstance(old['events'], list)
                or len(old['events']) > 128):
            raise ValueError('invalid history')
        for key, item in old['entries'].items():
            if (not re.fullmatch('[a-f0-9]{64}', key) or not isinstance(item, list) or len(item) != 2
                    or not isinstance(item[0], str) or not re.fullmatch('[a-f0-9]{64}', item[1])):
                raise ValueError('invalid entry')
        for event in old['events']:
            if (not isinstance(event, list) or len(event) != 3 or type(event[0]) is not int
                    or event[1] not in ('新增', '变更', '消失') or not isinstance(event[2], str)):
                raise ValueError('invalid event')
        before = old['entries']
        now = int(time.time())
        events = []
        for key in sorted(set(before) | set(current)):
            if key not in before:
                change = '新增'
            elif key not in current:
                change = '消失'
            elif before[key][1] != current[key][1]:
                change = '变更'
            else:
                continue
            events.append([now, change, (current.get(key) or before[key])[0]])
        events.extend(e for e in old['events'] if now - 7 * 86400 <= e[0] <= now)
        events = events[:128]
        report['changes'] = [time.strftime('%m-%d %H:%M', time.localtime(t)) + ' · ' + kind + ' · ' + title
                             for t, kind, title in events]
        updated = dict(entries=current, events=events)
        if updated != old or not path.exists():
            with tempfile.NamedTemporaryFile(dir=folder, delete=False) as tmp:
                try:
                    tmp.write(json.dumps(updated, ensure_ascii=False).encode())
                    tmp.close()
                    os.replace(tmp.name, path)
                finally:
                    Path(tmp.name).unlink(missing_ok=True)
        return report
    finally:
        os.close(fd)


def lifecycle(home, args, system=None):
    if args == ['--recent']:
        try:
            report = _recent(home, system)
        except ERRORS:
            report = inventory(home, system=system)
            report['warnings'].append('最近变更不可用，未覆盖原记录')
        print(json.dumps(report, ensure_ascii=False))
        return 0
    if args == ['--inventory']:
        print(json.dumps(inventory(home, system=system), ensure_ascii=False))
        return 0
    if not args:
        rows, warnings = [], []
        for label in SOURCES:
            try:
                for item in _choices(home, label):
                    action, _, _, state, detail, _ = item
                    rows.append(dict(group='启动项', title=label, label=label, state=state,
                                     detail=detail, action=action, token=_token(item)))
            except ERRORS:
                warnings.append(label + ' 无法核实唯一正本或安全路径，禁止操作')
        print(json.dumps(dict(rows=rows, warnings=warnings), ensure_ascii=False))
        return 0
    try:
        action, label, token = args
        for item in _choices(home, label):
            if item[0] == action:
                _move(home, item, token)
                print(item[4])
                return 0
    except ERRORS:
        pass
    print('状态已变或无法安全操作，请刷新核对')
    return 1


if __name__ == '__main__':
    sys.exit(lifecycle(Path.home(), sys.argv[1:],
                       # A redirected HOME (tests) stays inside that home.
                       Path('/Library') if str(Path.home()) == pwd.getpwuid(os.getuid()).pw_dir else None))
