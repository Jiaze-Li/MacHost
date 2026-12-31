"""Portable definitions only. No activation, credentials or machine state."""
import hashlib
import itertools
import json
import os
from pathlib import Path
import stat
import plistlib
from xml.parsers.expat import ExpatError


def collect(home, root=Path('/')):
    rows, warnings = [], []

    def add(group, title, detail, state='已记录'):
        rows.append(dict(group=group, title=title, detail=detail, state=state))

    def entries(folder, label):
        try:
            if folder.resolve(strict=True) != folder:
                raise ValueError()
            paths = list(itertools.islice(folder.iterdir(), 1025))
            if len(paths) > 1024:
                warnings.append(label + ' 超过 1024 项，清单不完整')
            return sorted(p for p in paths[:1024] if not p.name.startswith('.'))
        except FileNotFoundError:
            return []
        except (RuntimeError, OSError, ValueError):
            warnings.append(label + ' 无法安全读取')
            return []

    def fingerprint(group, path, title):
        try:
            if path.parent.resolve(strict=True) != path.parent:
                raise ValueError()
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as f:
                info = os.fstat(f.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size > 1048576 or getattr(info, 'st_flags', 0) & 0x40000000:
                    raise ValueError()
                data = f.read(1048577)
                if len(data) != info.st_size:
                    raise ValueError()
            add(group, title, 'SHA-256  ' + hashlib.sha256(data.replace(os.fsencode(home), b'~')).hexdigest())
        except (ValueError, OSError, RuntimeError):
            add(group, title, '缺失、过大或无法读取，请单独核实', '待核实')

    for folder, group in [(root/'Applications', '应用'), (home/'Applications', '个人应用')]:
        for app in entries(folder, group):
            if app.suffix != '.app':
                continue
            try:
                info = app/'Contents/Info.plist'
                if info.resolve(strict=True) != info or not info.is_file() or info.stat().st_size > 1048576:
                    raise ValueError()
                with info.open('rb') as f:
                    data = plistlib.loads(f.read(1048577))
                version = data.get('CFBundleShortVersionString') or data.get('CFBundleVersion')
                if not isinstance(version, str) or not version or len(version) > 120:
                    raise ValueError()
                add(group, app.name, version)
            except (OSError, RuntimeError, ValueError, TypeError, AttributeError, plistlib.InvalidFileException, ExpatError):
                add(group, app.name, '版本不可读', '待核实')
    for base in ['opt/homebrew/Cellar', 'opt/homebrew/Caskroom', 'usr/local/Cellar']:
        for pkg in entries(root/base, base):
            if pkg.is_symlink() or not pkg.is_dir():
                continue
            versions = [p.name for p in entries(pkg, base) if not p.is_symlink() and p.is_dir()]
            add(base, pkg.name, ', '.join(versions) or '版本不可读', '已记录' if versions else '待核实')
    for path in entries(home/'Library/LaunchAgents', '用户启动项'):
        if path.suffix == '.plist':
            fingerprint('用户启动项', path, path.name)
    try:
        config = (home/'dotfiles').resolve(strict=True)
        if home not in config.parents or config.stat().st_dev != home.stat().st_dev:
            raise ValueError()
        for name in ['machost/files.json', 'machost/resources.json', 'claude/.claude/CLAUDE.md', 'zsh/.zshenv']:
            fingerprint('配置', config/name, '~/dotfiles/' + name)
        for folder in ['mac-scripts', 'mac-scripts/launchd', 'agent-env', 'workspace-tidy', 'machost']:
            for path in entries(config/folder, folder):
                if path.suffix in ('.py', '.sh', '.plist') or path.name in ('project-backup', 'fix-agy-vpn'):
                    fingerprint('脚本与任务正本', path, '~/dotfiles/' + folder + '/' + path.name)
    except (OSError, RuntimeError, ValueError):
        warnings.append('dotfiles 正本无法定位，先恢复仓库和本机链接')
    fingerprint('配置', home/'Library/Application Support/MacHost/tasks.json', '~/Library/Application Support/MacHost/tasks.json')
    for title, detail in [
        ('仓库和未完成工作', '核对开发环境页，另存未推送分支、未跟踪和忽略的独有文件。先恢复 dotfiles 再预览链接。'),
        ('任务与系统保护', '逐项核实用途和停用状态，先核对归档锁及 Guardian，再按需加载任务。'),
        ('凭据与授权', '通过原服务重新授权，另核实钥匙串和系统授权。清单不含凭据。'),
        ('技能和插件', '从各客户端原生来源安装，核对正本与启用状态，再补齐链接。')]:
        add('人工核验', title, detail, '待核实')
    add('人工核验', '独立备份与科研数据', '另存原始数据、未提交工作和快照。在新位置恢复副本，再核对内容、记录和依赖。', '待核实')
    return dict(rows=rows, warnings=warnings)


if __name__ == '__main__':
    print(json.dumps(collect(Path.home()), ensure_ascii=False))
