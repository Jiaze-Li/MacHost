"""Install just the viewer, under the current user's Applications directory."""
import ctypes
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IDENTIFIER = "local.machost.viewer"
BINARY = "Contents/MacOS/MacHost"
ICON = "Contents/Resources/MacHost.icns"
PLIST = "Contents/Info.plist"
FILES = {PLIST, ICON, BINARY, "Contents/_CodeSignature/CodeResources"}
DIRS = {"Contents", "Contents/MacOS", "Contents/Resources", "Contents/_CodeSignature"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args):
    return subprocess.run(args, check=True, timeout=15, stdout=subprocess.PIPE).stdout


def check_bundle(app):
    """Refuse to replace foreign applications, links or bundles with extra data."""
    require(not app.is_symlink() and app.is_dir(), "目标不是普通应用目录")
    entries = set()
    for folder in ["", *sorted(DIRS)]:
        for item in (app / folder).iterdir():
            name = str(item.relative_to(app))
            require(not item.is_symlink() and
                    ((name in DIRS and item.is_dir()) or (name in FILES and item.is_file())),
                    f"应用中有未知项目，保留原样 {item}")
            entries.add(name)
    require(entries == FILES | DIRS, "应用不完整")
    info = plistlib.loads((app / PLIST).read_bytes())
    require(info.get("CFBundleIdentifier") == IDENTIFIER and
            info.get("CFBundleExecutable") == "MacHost", "目标不是 MacHost")
    run("/usr/bin/codesign", "--verify", "--strict", app)
    return app.stat().st_ino


def stage(app):
    (app / BINARY).parent.mkdir(parents=True)
    (app / ICON).parent.mkdir()
    binary = ROOT / ".build/machost"
    require(binary.is_file() and not binary.is_symlink(), "请重新构建独立可执行文件")
    shutil.copy(binary, app / BINARY)
    shutil.copy(ROOT / "Sources/Info.plist", app / PLIST)
    shutil.copy(ROOT / "Sources/MacHost.icns", app / ICON)
    run("/usr/bin/codesign", "--force", "--sign", "-", app)
    require(run(app / BINARY, "replay", "0:50000") == b"SIMULATION\n0 allow\n", "自检失败")
    return check_bundle(app)


def publish(source, target, exchange):
    # Darwin renamex_np: never clobber an unexpected first install.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    if rename(os.fsencode(source), os.fsencode(target), 2 if exchange else 4):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def install(directory):
    require(shutil.rmtree.avoids_symlink_attacks, "当前 Python 无法安全清理暂存目录")
    directory.mkdir(exist_ok=True)
    require(directory.resolve() == directory, "安装目录含符号链接")
    target = directory / "MacHost.app"
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # No .app suffix even during verification or an interrupted installation.
        tmp = Path(tempfile.mkdtemp(prefix=".machost-", dir=directory))
        pending = tmp / "viewer"
        preserve = False
        try:
            new = stage(pending)
            old = check_bundle(target) if os.path.lexists(target) else None
            preserve = True
            try:
                publish(pending, target, old is not None)
            except OSError:
                preserve = False
                raise
            try:
                require(check_bundle(target) == new, "安装后身份改变")
                if old is not None:
                    require(check_bundle(pending) == old, "旧版本身份改变")
            except BaseException:
                # Never discard the previous version if recovery itself fails.
                if target.lstat().st_ino == new:
                    if old is None:
                        publish(target, pending, False)
                        preserve = False
                    elif pending.lstat().st_ino == old:
                        publish(pending, target, True)
                        preserve = False
                raise
            preserve = False
        finally:
            if preserve:
                print(f"请检查安装状态，已保留 {tmp}", file=sys.stderr)
            else:
                # Only our private staging directory, never the live application.
                shutil.rmtree(tmp)
    finally:
        os.close(fd)
    return target


if __name__ == "__main__":
    require(os.geteuid() != 0, "请用普通账户安装")
    jobs = run("/bin/launchctl", "print", f"gui/{os.getuid()}")
    require(b"application.local.machost.viewer." not in jobs, "请先退出 MacHost 再安装")
    print("已安装", install(Path.home() / "Applications"))
