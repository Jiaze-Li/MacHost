"""Read-only comparisons for explicit, local, quiescent SpinLab trees. No cleanup authority."""
import argparse
import hashlib
import json
import os
import stat
import sys

MANIFEST = "backup_manifest.json"
MARKER = "_spinlab/restored_from.json"
DATABASE = "_spinlab/library.sqlite"
VERSION = "_spinlab/layout_version.json"
DATALESS = 0x40000000  # Darwin SF_DATALESS


def require(condition):
    if not condition:
        raise ValueError("incomplete evidence")


def stable(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


class Tree:
    """Walk by descriptor. Never resolve a name supplied by a manifest."""
    def __init__(self, path, metadata=()):
        # Foundation may preserve the macOS /var spelling for temporary directories.
        if path.startswith("/var/") and os.readlink("/var") == "private/var":
            path = "/private" + path
        require(path.startswith("/") and os.path.normpath(path) == path and path != "/")
        self.files, self.metadata, self.directories = {}, {}, set()
        self.identities = set()
        self.locked = True
        self.anchored = True
        with_dirs = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        fd = os.open("/", with_dirs)
        try:
            for part in path[1:].split("/"):
                # A sticky ancestor cannot be used to rename a root-owned child.
                # The next iteration (or visit) independently checks child ownership.
                parent = os.fstat(fd)
                self.anchored &= parent.st_uid == 0 and (
                    bool(parent.st_mode & stat.S_ISVTX) or
                    (not parent.st_mode & 0o022 and not os.access(".", os.W_OK, dir_fd=fd)))
                require(part and not (os.stat(part, dir_fd=fd, follow_symlinks=False).st_flags & DATALESS))
                child = os.open(part, with_dirs, dir_fd=fd)
                os.close(fd)
                fd = child
            self.device = os.fstat(fd).st_dev
            self.visit(fd, "", metadata)
        finally:
            os.close(fd)

    def check(self, fd, parent_fd, name):
        info = os.fstat(fd)
        forbidden = 0o022 if stat.S_ISDIR(info.st_mode) else 0o222
        writable = os.access(name, os.W_OK, dir_fd=parent_fd)
        self.locked &= info.st_uid == 0 and not (info.st_mode & forbidden) and not writable
        return info

    def visit(self, fd, prefix, metadata):
        before = self.check(fd, fd, ".")
        self.identities.add((before.st_dev, before.st_ino))
        for name in os.listdir(fd):
            path = prefix + name
            item = os.stat(name, dir_fd=fd, follow_symlinks=False)
            require(item.st_dev == self.device and not item.st_flags & DATALESS)
            directory = stat.S_ISDIR(item.st_mode)
            require(directory or (stat.S_ISREG(item.st_mode) and item.st_nlink == 1))
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            child = os.open(name, flags | (os.O_DIRECTORY if directory else 0), dir_fd=fd)
            try:
                require(stable(item) == stable(os.fstat(child)))
                if directory:
                    self.directories.add(path)
                    self.visit(child, path + "/", metadata)
                else:
                    self.check(child, fd, name)
                    self.identities.add((item.st_dev, item.st_ino))
                    digest = hashlib.sha256()
                    data = bytearray()
                    size = 0
                    while True:
                        block = os.read(child, 1024 * 1024)
                        if not block:
                            break
                        size += len(block)
                        digest.update(block)
                        if path in metadata:
                            require(size <= 32 * 1024 * 1024)
                            data.extend(block)
                    require(size == item.st_size)
                    self.files[path] = (size, digest.hexdigest())
                    if path in metadata:
                        self.metadata[path] = json.loads(data)
                require(stable(item) == stable(os.fstat(child)))
            finally:
                os.close(child)
        require(stable(before) == stable(os.fstat(fd)))


def batch(source, archive):
    original, copy = Tree(source), Tree(archive)
    require(original.identities.isdisjoint(copy.identities))
    require(original.files and original.files == copy.files and original.directories == copy.directories)
    return copy.locked, copy.anchored


def recovery(snapshot, restored):
    require(os.path.basename(snapshot).startswith("spinlab-backup-"))
    backup = Tree(snapshot, (MANIFEST, VERSION))
    target = Tree(restored, (MARKER,))
    require(backup.identities.isdisjoint(target.identities))
    manifest = backup.metadata[MANIFEST]
    require(manifest["formatVersion"] == 1 and manifest["layoutVersion"] == 2)
    require(backup.metadata[VERSION]["version"] == 2)
    entries = manifest["files"]
    expected = {row["path"]: (row["size"], row["sha256"]) for row in entries}
    require(len(entries) == len(expected) and {DATABASE, VERSION} <= expected.keys())
    require(MANIFEST not in expected and MARKER not in expected)
    require(set(manifest["directories"]) == backup.directories == target.directories)
    backup.files.pop(MANIFEST)
    marker = target.metadata[MARKER]
    require(marker["backupName"] == os.path.basename(snapshot))
    require(marker["backupCreatedAtUTC"] == manifest["createdAtUTC"])
    require(marker["libraryId"] == manifest.get("libraryId"))
    target.files.pop(MARKER)
    require(backup.files == expected == target.files)
    return backup.device != target.device


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--batch", nargs=2, metavar=("SOURCE", "ARCHIVE"))
    parser.add_argument("--recovery", nargs=2, metavar=("SNAPSHOT", "RESTORED"))
    args = parser.parse_args()
    if not (args.batch or args.recovery) or os.geteuid() == 0:
        parser.error("普通用户运行，至少指定一组本地绝对路径")
    seal, restore = "未核验", "未核验"
    protected = matched = False
    if args.batch:
        try:
            locked, anchored = batch(*args.batch)
            protected = locked and anchored
            seal = "字节一致，" + ("符合 root 只读基线" if locked else "副本权限未达标")
            if not anchored:
                seal += "，上层路径未受保护"
        except (OSError, ValueError, RecursionError):
            seal = "读取失败或副本不符"
    if args.recovery:
        try:
            separate = recovery(*args.recovery)
            restore = "恢复字节一致，" + ("跨卷" if separate else "同卷")
            matched = True
        except (OSError, ValueError, TypeError, KeyError, RecursionError):
            restore = "读取失败或恢复不符"
    print(f"SpinLab｜封存副本 {seal}｜整库 {restore}。输入未判定为只读，请保留，另验独立备份及库内关系。")
    return 0 if (not args.batch or protected) and (not args.recovery or matched) else 1


if __name__ == "__machost__":
    require(os.geteuid() != 0)
    request, source, archive = sys.argv[1:]
    try:
        locked, anchored = batch(source, archive)
    except (OSError, ValueError, RecursionError):
        print(json.dumps([request]))
        sys.exit(3)
    print(json.dumps([request, locked, anchored]))
elif __name__ == "__main__":
    sys.exit(main())
