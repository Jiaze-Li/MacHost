"""Monthly comparison on a synthetic archive and Library. Needs no administrator."""
import contextlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest

TOOL = Path(__file__).resolve().parents[1] / ".build/archive-lock"


def edit(path, change):
    """Change the content, keeping the name, the size and the modification time."""
    info = path.stat()
    data = change(path.read_bytes())
    assert len(data) == info.st_size
    path.write_bytes(data)
    os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))


class Compare(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name).resolve()
        self.archive, self.library, self.copies = root / "archive", root / "library", root / "copies"
        self.write(self.archive / "PN1/a.dat", "raw data a")
        self.write(self.archive / "PN1/b.dat", "raw data b")
        self.write(self.library / "storage/src_1/payload.bin", "raw data a")
        self.write(self.library / "storage/dst_1/rev_1/table.bin", "derived")
        self.write(self.library / "storage/att_1/rev_1/photo.jpg", "photo")
        self.write(self.library / "_spinlab/raw_plots/index/1.json", "{}")
        self.sample = self.library / "records/samples/smp_1/sample.json"
        self.save(self.sample, {"id": "smp_1", "metadata": {"remark": "good film", "靶": "NCO"}})
        self.other = self.library / "records/samples/smp_2/sample.json"
        self.save(self.other, {"id": "smp_2", "metadata": {"remark": "second"}})
        self.batch = self.library / "records/batches/PN1/batch.json"
        self.save(self.batch, {"growths": [{"id": "g1", "parameters": {"growthTemperature": 700}},
                                           {"id": "g2", "parameters": {"growthTemperature": 650}}]})
        self.database = self.library / "_spinlab/library.sqlite"
        self.live = sqlite3.connect(self.database)
        self.addCleanup(self.live.close)
        # As in SpinLab: the newest rows live only in the -wal file while the app is open.
        self.live.execute("PRAGMA journal_mode=WAL")
        self.sql("CREATE TABLE source_context (source_id TEXT PRIMARY KEY, conditions_json TEXT)")
        self.sql("INSERT INTO source_context VALUES ('src_1', '{\"T\":\"5 K\"}'), ('src_2', '{\"T\":\"9 K\"}')")
        self.copies.mkdir()
        self.list = root / "folders.json"
        self.save(self.list, {"archive": [str(self.archive)], "library": str(self.library), "copies": str(self.copies)})

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def save(self, path, value):
        self.write(path, json.dumps(value, ensure_ascii=False))

    def sql(self, statement):
        self.live.execute(statement)
        self.live.commit()

    def compare(self, status):
        """Runs once; returns the problem lines and the lines of ordinary edits."""
        reply = subprocess.run([TOOL, "compare", "--list", self.list], capture_output=True, text=True, timeout=60)
        self.assertEqual(reply.returncode, status, reply.stdout + reply.stderr)
        self.folder = max(self.copies.iterdir())
        text = (self.folder / "结果.txt").read_text()
        problems, _, rest = text.partition("\n正常变化")
        return problems, rest

    def test_first_run_is_the_baseline_and_later_quiet(self):
        self.compare(0)
        self.compare(0)
        self.assertEqual(len(list(self.copies.iterdir())), 2)

    def test_finds_deleted_archive_file_and_library_original_once(self):
        self.compare(0)
        (self.archive / "PN1/b.dat").unlink()
        (self.library / "storage/src_1/payload.bin").unlink()
        problems, _ = self.compare(1)
        self.assertIn("PN1/b.dat", problems)
        self.assertIn("src_1/payload.bin", problems)
        self.compare(0)

    def test_finds_content_change_behind_same_name_size_and_time(self):
        self.compare(0)
        edit(self.archive / "PN1/a.dat", lambda b: b.replace(b"a", b"x"))
        edit(self.library / "storage/src_1/payload.bin", lambda b: b.replace(b"r", b"x"))
        problems, _ = self.compare(1)
        self.assertIn("PN1/a.dat", problems)
        self.assertIn("src_1/payload.bin", problems)

    def test_moved_original_is_not_lost_but_one_of_two_copies_is(self):
        self.write(self.archive / "PN1/twin.dat", "raw data b")
        self.compare(0)
        (self.archive / "PN1/a.dat").rename(self.archive / "PN1/renamed.dat")
        _, rest = self.compare(0)
        self.assertIn("renamed.dat", rest)
        (self.archive / "PN1/twin.dat").unlink()
        problems, _ = self.compare(1)
        self.assertIn("twin.dat", problems)

    def test_unreadable_original_is_reported_and_stays_in_the_baseline(self):
        self.compare(0)
        hidden = self.archive / "PN1"
        hidden.chmod(0)
        try:
            problems, _ = self.compare(1)
            self.assertIn("读不到", problems)
            self.assertNotIn("b.dat", problems)
        finally:
            hidden.chmod(0o755)
        (hidden / "b.dat").unlink()
        problems, _ = self.compare(1)
        self.assertIn("b.dat", problems)

    def test_finds_deleted_and_emptied_records(self):
        self.compare(0)
        self.other.unlink()
        self.save(self.sample, {"id": "smp_1", "metadata": {"remark": "", "靶": "NCO"}})
        self.save(self.batch, {"growths": [{"id": "g2", "parameters": {"growthTemperature": 650}}]})
        self.sql("DELETE FROM source_context WHERE source_id = 'src_1'")
        self.sql("UPDATE source_context SET conditions_json = '{}' WHERE source_id = 'src_2'")
        problems, _ = self.compare(1)
        for name in ["smp_2/sample.json", "remark", "g1", "src_1", "src_2"]:
            self.assertIn(name, problems)
        self.assertNotIn("g2", problems)

    def test_emptied_file_is_reported(self):
        self.compare(0)
        self.sample.write_text("")
        problems, _ = self.compare(1)
        self.assertIn("smp_1/sample.json", problems)

    def test_ordinary_edits_are_only_listed(self):
        self.compare(0)
        self.save(self.sample, {"id": "smp_1", "metadata": {"remark": "better film", "靶": "NCO", "AFM": "ok"}})
        self.sql("UPDATE source_context SET conditions_json = '{\"T\":\"6 K\"}' WHERE source_id = 'src_1'")
        self.sql("INSERT INTO source_context VALUES ('src_3', '{}')")
        _, rest = self.compare(0)
        self.assertIn("smp_1/sample.json", rest)
        self.assertIn("src_1", rest)

    def test_copy_equals_the_original_and_opens(self):
        self.compare(0)
        copy = self.folder / "Library"
        for path in [self.sample, self.other, self.batch, self.library / "storage/att_1/rev_1/photo.jpg"]:
            self.assertEqual((copy / path.relative_to(self.library)).read_bytes(), path.read_bytes())
        for left_out in ["storage/src_1", "storage/dst_1", "_spinlab/raw_plots", "_spinlab/library.sqlite-wal"]:
            self.assertFalse((copy / left_out).exists(), left_out)
        database = copy / "_spinlab/library.sqlite"
        # Once locked it is a read-only file in a folder where nothing can be removed.
        database.chmod(0o444)
        with contextlib.closing(sqlite3.connect(f"file:{database}?mode=ro", uri=True)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            rows = "SELECT * FROM source_context ORDER BY 1"
            self.assertEqual(db.execute(rows).fetchall(), self.live.execute(rows).fetchall())

    def test_damaged_database_is_reported_and_keeps_its_last_good_copy(self):
        self.compare(0)
        self.live.close()
        good = self.database.read_bytes()
        self.database.write_bytes(good[:100] + b"junk" * ((len(good) - 100) // 4))
        self.other.unlink()
        problems, _ = self.compare(1)
        self.assertIn("没有复制成功：_spinlab/library.sqlite", problems)
        self.assertIn("smp_2/sample.json", problems)
        # The rest moved on: the lost record is not repeated, only the file that is still damaged.
        problems, _ = self.compare(1)
        self.assertNotIn("smp_2", problems)
        self.assertIn("问题 1 个", problems)
        self.database.write_bytes(good)
        with contextlib.closing(sqlite3.connect(self.database)) as db:
            db.execute("DELETE FROM source_context WHERE source_id = 'src_1'")
            db.commit()
        problems, _ = self.compare(1)
        self.assertIn("src_1", problems)

    def test_unreadable_records_are_not_called_lost(self):
        self.compare(0)
        folder = self.other.parent
        folder.chmod(0)
        try:
            problems, _ = self.compare(1)
            self.assertIn("读不到", problems)
            self.assertNotIn("记录消失", problems)
        finally:
            folder.chmod(0o755)
        self.other.unlink()
        problems, _ = self.compare(1)
        self.assertIn("记录消失：records/samples/smp_2/sample.json", problems)

    def test_does_not_write_to_archive_or_library(self):
        def state():
            return {p: (p.stat().st_mtime_ns, p.read_bytes()) for base in (self.archive, self.library)
                    for p in base.rglob("*") if p.is_file() and not p.name.endswith("-shm")}
        before = state()
        self.compare(0)
        self.assertEqual(state(), before)


if __name__ == "__main__":
    unittest.main()
