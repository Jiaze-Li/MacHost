"""Exercise real signing and atomic replacement only in a disposable directory."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts"))
import install as viewer


class ViewerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name).resolve() / "Applications"
        self.target = self.directory / "MacHost.app"

    def only_app(self):
        self.assertEqual(list(self.directory.iterdir()), [self.target])
        return viewer.check_bundle(self.target)

    def test_upgrade(self):
        cli = ROOT / ".build/machost"
        self.assertFalse(cli.is_symlink())
        self.assertTrue(cli.is_file())
        viewer.install(self.directory)
        original = self.only_app()
        viewer.install(self.directory)
        self.assertNotEqual(original, self.only_app())
        result = subprocess.check_output([self.target / viewer.BINARY, "replay", "0:50000"], timeout=5)
        self.assertEqual(result, b"SIMULATION\n0 allow\n")

    def test_failed_verification(self):
        check = viewer.check_bundle

        def fail_installed(app):
            if app == self.target and app.stat().st_ino != old:
                raise ValueError("failed verification")
            return check(app)

        for old in [None, 0]:
            if old is not None:
                viewer.install(self.directory)
                old = self.only_app()
            with patch.object(viewer, "check_bundle", side_effect=fail_installed):
                with self.assertRaisesRegex(ValueError, "failed verification"):
                    viewer.install(self.directory)
            if old is None:
                self.assertEqual(list(self.directory.iterdir()), [])
            else:
                self.assertEqual(old, self.only_app())

    def test_failed_signing(self):
        viewer.install(self.directory)
        old = self.only_app()
        with patch.object(viewer, "run", side_effect=OSError("signing")):
            with self.assertRaisesRegex(OSError, "signing"):
                viewer.install(self.directory)
        self.assertEqual(old, self.only_app())

    def test_preserve_unknown_files_and_links(self):
        viewer.install(self.directory)
        extra = self.target / "notes"
        extra.write_text("keep")
        with self.assertRaises(ValueError):
            viewer.install(self.directory)
        self.assertEqual(extra.read_text(), "keep")
        other = self.target.rename(self.directory / "other")
        self.target.symlink_to(other)
        with self.assertRaises(ValueError):
            viewer.install(self.directory)
        self.assertTrue(self.target.is_symlink())
        self.assertEqual(extra.read_text(), "keep")


if __name__ == "__main__":
    unittest.main()
