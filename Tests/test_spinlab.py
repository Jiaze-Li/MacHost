import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

api = runpy.run_path("Sources/spinlab.py")
batch, recovery = api["batch"], api["recovery"]


class Audit(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.a = self.root / "spinlab-backup-1"
        self.b = self.root / "restore"
        files = {"storage/.raw": b"sample", "records/empty": b"",
                 api["DATABASE"]: b"opaque", api["VERSION"]: b'{"version":2}'}
        rows = []
        for name, value in files.items():
            path = self.a / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(value)
            rows.append(dict(path=name, size=len(value), sha256=hashlib.sha256(value).hexdigest()))
        shutil.copytree(self.a, self.b)
        self.manifest = self.a / api["MANIFEST"]
        self.manifest.write_text(json.dumps(dict(formatVersion=1, layoutVersion=2,
            createdAtUTC="1", directories=["storage", "records", "_spinlab"], files=rows)))
        self.marker = self.b / api["MARKER"]
        self.marker.write_text(json.dumps(dict(backupName=self.a.name, backupCreatedAtUTC="1", libraryId=None)))

    def verify(self):
        return recovery(str(self.a), str(self.b))

    def test_same_volume(self):
        self.assertFalse(self.verify())
        self.assertFalse(self.verify())

    def test_stale_or_interrupted(self):
        self.marker.write_text(self.marker.read_text().replace("backup-1", "backup-0"))
        self.assertRaises(ValueError, self.verify)
        self.marker.unlink()
        self.assertRaises(KeyError, self.verify)
        self.manifest.unlink()
        self.assertRaises(KeyError, self.verify)

    def test_actual_loss(self):
        for relative in ["storage/.raw", "records/empty", api["DATABASE"]]:
            target = self.b / relative
            target.unlink()
            self.assertRaises(ValueError, self.verify)
            shutil.copyfile(self.a / relative, target)
            target.write_bytes(b"broken")
            self.assertRaises(ValueError, self.verify)
            shutil.copyfile(self.a / relative, target)
            self.assertFalse(self.verify())

    def test_manifest(self):
        data = json.loads(self.manifest.read_text())
        data["files"].append(data["files"][0])
        self.manifest.write_text(json.dumps(data))
        self.assertRaises(ValueError, self.verify)
        data["files"][-1] = dict(path="../../escape", size=0, sha256="")
        self.manifest.write_text(json.dumps(data))
        self.assertRaises(ValueError, self.verify)

    def test_batch_cli_preserves_text_and_status(self):
        result = subprocess.run([sys.executable, "-I", "-B", "Sources/spinlab.py", "--batch",
                                 self.a / "storage", self.b / "storage"],
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "SpinLab｜封存副本 字节一致，副本权限未达标，上层路径未受保护｜整库 未核验。"
                                        "输入未判定为只读，请保留，另验独立备份及库内关系。\n")

    def test_batch(self):
        a, b = str(self.a / "storage"), str(self.b / "storage")
        self.assertEqual(batch(a, b), (False, False))
        self.assertRaises(ValueError, batch, a, a)
        target = Path(b) / ".raw"
        with target.open("r+b") as handle:
            handle.write(b"Damage")
            handle.flush()
            self.assertRaises(ValueError, batch, a, b)
        target.unlink()
        target.symlink_to(Path(a) / ".raw")
        self.assertRaises(ValueError, batch, a, b)
        target.unlink()
        os.link(Path(a) / ".raw", target)
        self.assertRaises(ValueError, batch, a, b)

    def test_write_access_vetoes_apparently_safe_modes(self):
        a, b = self.a / "storage", self.b / "storage"
        fstat, access = os.fstat, os.access

        def safe_metadata(fd):
            info = fstat(fd)
            return SimpleNamespace(st_uid=0, st_mode=info.st_mode & ~0o222,
                                   **{key: getattr(info, key) for key in
                                      ("st_dev", "st_ino", "st_size", "st_mtime_ns", "st_ctime_ns")})

        # Keep real descriptor traversal and W_OK for the selected writable node.
        # Isolate that one grant without changing ownership, ACLs or permissions.
        def writable(name, mode, *, dir_fd):
            return (target is not None and mode == os.W_OK and
                    os.path.samestat(target.stat(), os.stat(name, dir_fd=dir_fd)) and
                    access(name, mode, dir_fd=dir_fd))

        with patch.object(os, "fstat", safe_metadata), patch.object(os, "access", writable):
            for target, expected in [(None, (True, True)), (b / ".raw", (False, True)),
                                     (b, (False, True)), (self.b, (True, False))]:
                with self.subTest(target=target):
                    self.assertEqual(batch(str(a), str(b)), expected)

    def test_ancestor_is_independent(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as folder:
            tree = api["Tree"](folder)
            self.assertTrue(tree.anchored)
            self.assertFalse(tree.locked)
            child = Path(folder) / "child"
            child.mkdir()
            self.assertFalse(api["Tree"](str(child)).anchored)

    def test_links_and_moves(self):
        alias = self.root / "alias"
        alias.symlink_to(self.b)
        self.assertRaises(OSError, recovery, str(self.a), str(alias))
        self.b.rename(self.root / "lost")
        self.assertRaises(OSError, self.verify)


if __name__ == "__main__":
    unittest.main()
