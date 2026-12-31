"""Deploy one user tool. Never edit client settings or personal rules."""
import argparse
import os
import pwd
import plistlib
import subprocess
import tempfile
import time
from pathlib import Path

source = Path(__file__).resolve().parent
label = 'local.desktop-guard'
domain = 'gui/' + str(os.getuid())
target = domain + '/' + label


def launch(*args, check=True):
    return subprocess.run(['/bin/launchctl', *args], capture_output=True, text=True,
                          check=check, timeout=8)


def start(job, binary):
    launch('bootstrap', domain, job)
    for _ in range(30):
        state = launch('print', target).stdout.splitlines()
        if '\tstate = running' in state and '\tprogram = ' + str(binary) in state:
            return
        time.sleep(.1)
    raise RuntimeError('无法确认桌面守护已启动')


def put(path, value):
    if value is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        new = Path(tmp) / 'new'
        if isinstance(value, Path):
            new.symlink_to(value)
        else:
            data, mode = value
            new.write_bytes(data)
            new.chmod(mode)
        new.replace(path)


def previous(path):
    if path.is_symlink():
        return Path(os.readlink(path))
    if path.exists():
        if not path.is_file():
            raise ValueError(path)
        return path.read_bytes(), path.stat().st_mode & 0o777


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['install', 'update', 'uninstall'])
    parser.add_argument('tool', choices=['agent', 'isolated', 'desktop'])
    parser.add_argument('--stage', type=Path, help='temporary home without launchd')
    args = parser.parse_args()
    actual = Path(pwd.getpwuid(os.getuid()).pw_dir)
    home = actual if not args.stage else args.stage.resolve()
    if args.stage and (home == actual.resolve() or not home.is_dir()):
        parser.error('use a separate staging directory')
    root = home / '.local/share/agent-guard'
    commands = home / '.local/bin'
    job = home / 'Library/LaunchAgents' / (label + '.plist')
    binary = root / 'DesktopGuard'
    live = args.tool == 'desktop' and not args.stage
    remove = args.action == 'uninstall'

    def payload(name, mode=0o700):
        return None if remove else ((source / name).read_bytes(), mode)

    if args.tool == 'agent':
        files = {root / 'guard.py': payload('guard.py'), root / 'desktop.py': payload('desktop.py', 0o600),
                 commands / 'agent-guard': root / 'guard.py'}
        if remove:
            for config in ('.codex/hooks.json', '.codex-api/hooks.json', '.claude/settings.json',
                           '.gemini/settings.json', '.gemini/config/hooks.json', '.config/opencode/plugins/agent-guard/index.js'):
                path = home / config
                if path.exists() and 'agent-guard/' in path.read_text():
                    parser.error('需先解除客户端接入 ' + config)
    elif args.tool == 'isolated':
        files = {root / 'headless.sb': payload('headless.sb', 0o644),
                 commands / 'agent-isolated': payload('agent-isolated')}
    else:
        spec = dict(Label=label, ProgramArguments=[str(binary)], KeepAlive=True, RunAtLoad=True,
                    LimitLoadToSessionType='Aqua', ThrottleInterval=20, Umask=63)
        files = {binary: payload('../.build/DesktopGuard'), job: (plistlib.dumps(spec), 0o600)}
        if live and not remove and not (root / 'blocked.sha256').read_text().strip():
            parser.error('缺少个人指纹')
    for path in files:
        parent = home.resolve() / path.parent.relative_to(home)
        if path.parent.resolve() != parent:
            parser.error('安装目录不能经由软链接 ' + str(path.parent))
    old = {p: previous(p) for p in files}
    if any(p.is_symlink() and value != files[p] for p, value in old.items()):
        parser.error('未知链接')
    if args.action == 'install' and any(v is not None for v in old.values()):
        parser.error('已有安装，请使用 update')
    running = live and launch('print', target, check=False).returncode == 0
    if running:
        launch('bootout', target)
    try:
        for path, value in files.items():
            put(path, None if remove else value)
        if live and not remove:
            start(job, binary)
    except BaseException:
        if live:
            launch('bootout', target, check=False)
        for path, value in old.items():
            put(path, value)
        if running:
            start(job, binary)
        raise


if __name__ == '__main__':
    main()
