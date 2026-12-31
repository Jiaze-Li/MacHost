"""Exercise retirement with disposable files and a fake remote."""
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources"))
import retire


class Retirement(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "apps" / "sample"
        self.root.mkdir(parents=True)
        self.file = self.root / "run"
        self.file.write_text("one")
        self.alias = self.root / "alias"
        self.alias.symlink_to("run")
        self.remote = self.home / "remote.tar.gz"
        self.spec = {"repository": "owner/tool", "roots": {"tool": str(self.root)}}
        mocked = patch.object(retire.Path, "home", return_value=self.home)
        mocked.start()
        self.addCleanup(mocked.stop)
        self.token = retire.plan(self.spec)["approval"]

    def transfer(self, repo, tag, archive, download):
        if not self.remote.exists():
            shutil.copyfile(archive, self.remote)
        shutil.copyfile(self.remote, download)

    def test_restore_then_remove(self):
        with patch.object(retire, "transfer", self.transfer):
            retire.apply(self.spec, self.token, False)
            self.assertTrue(self.file.exists())
            retire.apply(self.spec, self.token, True)
        self.assertFalse(self.root.exists())
        self.assertTrue(self.remote.is_file())

    def test_changed_approval(self):
        self.file.write_text("different")
        with patch.object(retire, "transfer") as remote, self.assertRaises(ValueError):
            retire.apply(self.spec, self.token, True)
        remote.assert_not_called()
        self.assertTrue(self.file.exists())

    def test_corrupt_download(self):
        self.remote.write_bytes(b"truncated")
        with patch.object(retire, "transfer", self.transfer), self.assertRaises(ValueError):
            retire.apply(self.spec, self.token, True)
        self.assertTrue(self.file.exists())

    def test_change_during_upload(self):
        def drift(*args):
            self.transfer(*args)
            (self.root / "new").write_text("another writer")
        with patch.object(retire, "transfer", drift), self.assertRaises(ValueError):
            retire.apply(self.spec, self.token, True)
        self.assertTrue(self.file.exists())
        self.assertTrue((self.root / "new").exists())

    def test_unsafe_paths(self):
        for bad in [self.home, self.home / "apps", self.alias, Path("/")]:
            with self.assertRaises(ValueError):
                retire.plan(dict(self.spec, roots={"bad": str(bad)}))
        self.alias.unlink()
        (self.home / "outside").touch()
        self.alias.symlink_to("../../outside")
        with self.assertRaises(ValueError):
            retire.plan(self.spec)

    def test_discover_unexpected_name(self):
        config = self.root / '.git/config'
        config.parent.mkdir()
        config.write_text('[remote "origin"]\n  url = git@github.com:owner/tool.git\n')
        self.assertEqual(retire.discover('owner/tool', [self.home]), [str(self.root)])
        self.assertFalse(retire.discover('owner/other', [self.home]))

    def test_unreviewed_child_survives(self):
        original = retire.remove_tree
        def race(parent, name, key, entries):
            if key == 'tool':
                fd = os.open(name + '/added', os.O_CREAT | os.O_WRONLY, dir_fd=parent)
                os.close(fd)
            original(parent, name, key, entries)
        with patch.object(retire, 'transfer', self.transfer), patch.object(retire, 'remove_tree', race):
            with self.assertRaises(ValueError):
                retire.apply(self.spec, self.token, True)
        self.assertTrue((self.root / 'added').is_file())

    def test_link_leaving_then_returning_is_not_portable(self):
        self.alias.unlink()
        self.alias.symlink_to('../sample/run')
        self.assertEqual(self.alias.resolve(), self.file)
        with self.assertRaises(ValueError):
            retire.plan(self.spec)

    def test_link_through_unarchived_directory(self):
        self.alias.unlink()
        (self.home / 'apps' / 'bridge').symlink_to(self.root)
        self.alias.symlink_to('../bridge/run')
        with self.assertRaises(ValueError):
            retire.plan(self.spec)

    def test_remote_preconditions(self):
        tag = 'retirement-' + self.token[:24]
        private = '{"private":true,"full_name":"owner/tool","archived":false}'
        tags = json.dumps([{'tagName': tag}])
        archived = private.replace('false', 'true')
        for replies, reason in [([archived], 'archived'), ([private, tags, '{"assets":[]}'], 'asset'),
                                ([private, tags, '{"assets":[{"name":"snapshot.tar","digest":"sha256:bad"}]}'],
                                 'asset')]:
            with patch.object(retire, 'gh', side_effect=replies) as cli:
                with self.assertRaisesRegex(ValueError, reason):
                    retire.apply(self.spec, self.token, True)
                self.assertEqual(cli.call_count, len(replies))
            self.assertTrue(self.file.exists())

    def test_linked_git_metadata(self):
        target = self.home / 'foreign'
        target.mkdir()
        (target / 'config').write_text('url = https://github.com/owner/tool.git')
        (self.root / '.git').symlink_to(target)
        self.assertEqual(retire.discover('owner/tool', [self.home]), [])
        with self.assertRaises(ValueError):
            retire.plan(self.spec)

    def test_link_capability_checked_before_staging(self):
        entries = retire.snapshot({'tool': self.root})
        with patch.object(os, "supports_dir_fd", os.supports_dir_fd - {os.readlink}):
            with self.assertRaisesRegex(ValueError, "readlink"):
                retire.stage_and_remove({'tool': self.root}, entries)
        self.assertTrue(self.alias.is_symlink())
        self.assertEqual(self.file.read_text(), 'one')

    def test_readlink_relative_to_open_parent(self):
        # Exercise the real system call even when the process cwd is elsewhere.
        parent = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            self.assertIn(os.readlink, os.supports_dir_fd)
            self.assertEqual(os.readlink('alias', dir_fd=parent), 'run')
        finally:
            os.close(parent)

    def test_staged_link_replacement(self):
        entries = retire.snapshot({'tool': self.root})
        external = self.home / 'external'
        external.write_text('one')
        self.file.unlink()
        self.file.symlink_to(external)
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            with self.assertRaises(ValueError):
                retire.remove_tree(fd, 'run', 'tool/run', entries)
        finally:
            os.close(fd)
        self.assertEqual(external.read_text(), 'one')
        self.assertTrue(self.file.is_symlink())

    def test_drift_before_upload(self):
        original = retire.pack
        def mutate(*args):
            original(*args)
            self.file.write_text('late')
        with patch.object(retire, 'pack', mutate), patch.object(retire, 'transfer') as remote:
            with self.assertRaises(ValueError):
                retire.apply(self.spec, self.token, True)
            remote.assert_not_called()

    def test_public_repository(self):
        with patch.object(retire, "gh", return_value='{"private":false}'), self.assertRaises(ValueError):
            retire.apply(self.spec, self.token, True)
        self.assertTrue(self.file.exists())

    def test_report_after_partial_removal(self):
        second = self.home / "apps" / "other"
        second.mkdir()
        self.spec["roots"]["other"] = str(second)
        token = retire.plan(self.spec)["approval"]
        original = retire.remove_tree
        def fail(parent, name, key, entries):
            if key == "other":
                raise OSError("busy")
            original(parent, name, key, entries)
        with patch.object(retire, "transfer", self.transfer), patch.object(retire, "remove_tree", fail):
            with patch.object(sys, "stderr", new_callable=io.StringIO) as log:
                with self.assertRaises(OSError):
                    retire.apply(self.spec, token, True)
                self.assertIn("removed: tool", log.getvalue())
                self.assertIn("restored: other", log.getvalue())
                self.assertIn("retirement-" + token[:24], log.getvalue())
        self.assertFalse(self.root.exists())
        self.assertTrue(second.is_dir())

    def test_partial_stage(self):
        second = self.home / "apps" / "other"
        second.mkdir()
        self.spec["roots"]["other"] = str(second)
        token = retire.plan(self.spec)["approval"]
        real = os.rename
        def fail_second(src, dst):
            if Path(src) == second:
                raise OSError("busy")
            real(src, dst)
        with patch.object(retire, "transfer", self.transfer), patch.object(os, "rename", fail_second):
            with self.assertRaises(OSError):
                retire.apply(self.spec, token, True)
        self.assertTrue(self.file.exists())
        self.assertTrue(second.exists())


if __name__ == "__main__":
    unittest.main()
