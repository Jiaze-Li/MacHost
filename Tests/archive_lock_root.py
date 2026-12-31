"""The lock on one temporary folder. Run from the repository with sudo; it installs nothing.

sudo /usr/bin/python3 -I -B Tests/archive_lock_root.py
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

TOOL = Path(__file__).resolve().parents[1] / ".build/archive-lock"
USER = int(os.environ.get("SUDO_UID", 0))
if os.geteuid() != 0 or USER == 0:
    sys.exit("请用普通账户通过 sudo 运行")
count = 0


def expect(ok, label):
    global count
    if not ok:
        sys.exit(f"失败：{label}")
    count += 1
    print("通过", label)


def user(*command, cwd=None):
    """The same command an ordinary program of the user would run."""
    return subprocess.run(["/usr/bin/sudo", "-n", "-u", f"#{USER}", *map(str, command)], cwd=cwd,
                          capture_output=True, text=True, timeout=60)


def sh(script, *args):
    return user("/bin/sh", "-c", script, "sh", *args).returncode == 0


def tool(*args):
    return subprocess.run([TOOL, *map(str, args)], capture_output=True, text=True, timeout=60)


def refused(path, label):
    before = path.stat().st_ino
    aside = path.with_name("renamed")
    expect(not sh('rm -rf "$1"', path) and path.exists(), f"{label}：不能删")
    expect(not sh('mv "$1" "$2"', path, aside) and not aside.exists(), f"{label}：不能改名")
    expect(not sh('echo x > "$2/x" && mv -f "$2/x" "$1"', path, outside) if path.is_file() else True, f"{label}：不能被替换")
    expect(path.stat().st_ino == before, f"{label}：还是原来那个")


base = Path(tempfile.mkdtemp(prefix="archive-lock-test.", dir="/private/tmp"))
try:
    os.chmod(base, 0o755)
    archive, copies, outside = base / "archive", base / "copies", base / "outside"
    for folder in (archive, copies, outside):
        folder.mkdir()
        os.chown(folder, USER, 20)
    expect(sh('echo old > "$1/old.dat"; mkdir "$1/PN1"; echo old > "$1/PN1/old.dat"; chmod 600 "$1/PN1/old.dat"', archive), "准备已有文件")
    folders = base / "folders.json"
    folders.write_text(json.dumps({"archive": [str(archive)], "library": str(outside), "copies": str(copies)}))

    expect(tool("lock", "--list", folders).returncode == 0, "自动处理能运行")
    expect((archive / "old.dat").stat().st_uid == USER, "一小时内变过的文件先跳过")
    expect(tool("lock", "--now", "--list", folders).returncode == 0, "锁好已有文件")
    expect((archive / "PN1/old.dat").stat().st_uid == 0, "已有文件归系统所有")
    expect(sh('cat "$1"', archive / "PN1/old.dat"), "锁好后仍能读")
    expect(not sh('echo x >> "$1"', archive / "PN1/old.dat"), "已有文件内容不能改")
    refused(archive / "PN1/old.dat", "已有文件")
    refused(archive / "PN1", "已有子文件夹")
    refused(archive, "归档文件夹本身")

    for place in (archive, archive / "PN1"):
        expect(sh('echo new > "$1/n"; cp "$1/n" "$2/copied.dat"', outside, place), "能复制新文件进去")
        refused(place / "copied.dat", "刚复制的文件")
        expect(sh('echo new > "$1/m"; mv "$1/m" "$2/moved.dat"', outside, place), "能移动新文件进去")
        refused(place / "moved.dat", "刚移动的文件")
        expect(sh('mkdir -p "$1/tree"; echo new > "$1/tree/in.dat"; cp -R "$1/tree" "$2/tree"', outside, place), "能复制新文件夹进去")
        refused(place / "tree", "刚复制的文件夹")
        refused(place / "tree/in.dat", "刚复制的文件夹里的文件")
    expect(sh('mkdir "$1/made" && echo new > "$1/made/new.dat"', archive), "能新建子文件夹并放文件")
    refused(archive / "made/new.dat", "新建子文件夹里的文件")
    expect(sh('mv "$1/tree" "$2/movedtree"', outside, archive), "能移动文件夹进去")
    # Known gap (README): a folder moved on the same disk inherits nothing, so only the folder itself is
    # held at once. What is inside it is held after the next run, checked below.
    expect(not sh('mv "$1" "$2"', archive / "movedtree", archive / "renamed"), "刚移动的文件夹：本身不能改名")
    expect(sh('mkdir "$1/empty"; mv "$1/empty" "$2/empty"', outside, archive)
           and not sh('rmdir "$1"', archive / "empty"), "刚移动的文件夹：本身不能删")

    # SpinLab writes ".spinlab-adding-…" next to the destination, then gives it its final name.
    adding = archive / ".spinlab-adding-test"
    expect(sh('echo x > "$1"', adding), "SpinLab 导入：临时文件能写")
    expect(not sh('mv -n "$1" "$2" && test -e "$2"', adding, archive / "final.dat"), "SpinLab 导入：改名被拦住")
    expect(not sh('rm -f "$1"', adding), "SpinLab 导入：临时文件也清不掉")

    victim = outside / "victim"
    expect(sh('echo v > "$1"; ln "$1" "$2/hard"; ln -s "$1" "$2/soft"', victim, archive), "准备链接")
    reply = tool("lock", "--now", "--list", folders)
    expect(reply.returncode == 1 and "hard" in reply.stdout, "硬链接不处理，并报出来")
    expect(victim.stat().st_uid == USER, "不会顺着链接改到文件夹外面")
    for path in (archive / "copied.dat", archive / "moved.dat", archive / "made/new.dat", archive / "movedtree/in.dat"):
        expect(path.stat().st_uid == 0 and not sh('echo x >> "$1"', path), f"自动处理后不能改内容：{path.name}")
        refused(path, f"自动处理后：{path.name}")
    victim.unlink()
    expect(user(TOOL, "status", "--list", folders).returncode == 1, "还没处理的文件会显示没锁上")
    expect(tool("lock", "--now", "--list", folders).returncode == 0, "链接去掉后能锁上")
    expect(user(TOOL, "status", "--list", folders).returncode == 0, "状态显示已锁好")

    target = archive / "PN1/old.dat"
    reply = tool("unlock", target)
    expect(reply.returncode == 0, "解锁指定文件")
    expect(sh('echo changed >> "$1"', target), "解锁后能改")
    expect(not sh('echo x >> "$1"', archive / "old.dat"), "其他文件仍锁着")
    expect(user(TOOL, "status", "--list", folders).returncode == 1, "状态显示有没锁上的")
    tool("lock", "--list", folders)
    expect(target.stat().st_uid == USER, "刚解锁的文件不会马上被锁回去")
    tool("lock", "--now", "--list", folders)
    expect(not sh('echo x >> "$1"', target) and "changed" in target.read_text(), "下次自动处理后重新锁上，修改还在")
    refused(target, "重新锁上")
    expect(tool("unlock", target).returncode == 0 and sh('rm "$1"', target), "解锁后能删")
    expect(tool("unlock", archive / "tree").returncode == 0 and sh('mv "$1" "$2"', archive / "tree", archive / "tree2"), "解锁文件夹后能改名")
    expect(sh('rm -r "$1"', archive / "tree2"), "解锁文件夹后能整个删")
    expect(tool("unlock", victim.parent).returncode != 0, "不在锁里的位置拒绝解锁")

    expect(tool("unlock", archive).returncode == 0 and sh('rm -r "$1" && mkdir "$1"', archive / "PN1"), "整个文件夹解锁后完全恢复")
    print(f"\n全部 {count} 项通过")
finally:
    shutil.rmtree(base)
