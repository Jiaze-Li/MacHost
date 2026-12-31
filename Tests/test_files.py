import gzip
import json
from unittest.mock import patch
from pathlib import Path
import runpy
import tempfile
import unittest

files = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'Sources/files.py'))
Inventory = files['Inventory']


class LocalFiles(unittest.TestCase):
    def setUp(self):
        self.free = 130 * 10**9
        mock = patch.dict(files['scan'].__globals__, available=lambda _: self.free)
        mock.start()
        self.addCleanup(mock.stop)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.state = self.home / 'Library/MacHost'
        self.policy = dict(code='~/Downloads/scripts', config='~/dotfiles', output='~/Desktop/AI产出',
                           backup='~/Backups', growth=3, commands=['mine'], agents=['test.'],
                           appFolders=['Desktop/Vendor'], shell=['.zshrc'], tools={'.demo': 'Demo'})
        for path in ['Downloads/scripts/dotfiles/jobs', 'Desktop/AI产出', 'Backups', 'Library/LaunchAgents',
                     '.local/bin', 'Library/CloudStorage', '.demo', 'Desktop/App.app', 'Desktop/Vendor', 'Desktop/project/.git']:
            (self.home / path).mkdir(parents=True)
        (self.home / 'dotfiles').symlink_to('Downloads/scripts/dotfiles')
        (self.home / 'dotfiles/jobs/test.ok.plist').touch()

    def inventory(self):
        return Inventory(self.home, self.policy)

    def test_locations(self):
        for name in ['Library/LaunchAgents/test.ok.plist', 'Library/LaunchAgents/vendor.plist',
                     'Backups/copy.bak', 'Downloads/scripts/tool.py', 'Desktop/AI产出/sample.py',
                     'Desktop/App.app/a.py', 'Desktop/Vendor/backup.py', '.demo/sample.py', 'Library/CloudStorage/ignore',
                     'Desktop/project/b.py', 'Desktop/a.py', 'Desktop/copy.bak', '.local/bin/mine',
                     'Library/LaunchAgents/test.other.plist']:
            (self.home / name).touch()
        (self.home / 'Desktop/20261231_demo_report').mkdir()
        (self.home / '.zshrc').symlink_to('dotfiles/jobs/test.ok.plist')
        (self.home / 'Desktop/alias').symlink_to(self.home)
        inv = self.inventory()
        inv.walk(self.home)
        self.assertEqual(set(inv.issues), {(name, self.policy[k]) for name,k in [
            ('Desktop/a.py', 'code'), ('Desktop/copy.bak', 'backup'), ('Desktop/project', 'code'),
            ('Desktop/20261231_demo_report', 'output'), ('Library/LaunchAgents/test.other.plist', 'config'),
            ('.local/bin/mine', 'config')]})
        self.assertNotIn('Library/CloudStorage', inv.counts)
        self.assertNotIn('Desktop/alias', inv.counts)

    def test_baseline(self):
        def run(reset=False):
            files['scan'](self.state, self.inventory(), reset)
            return json.loads((self.state / 'files.json').read_text())
        self.assertFalse(run()['growth'])
        (self.home / '.demo/run').mkdir()
        for i in range(2):
            (self.home / '.demo/run' / str(i)).touch()
        self.assertFalse(run()['growth'])
        (self.home / '.demo/run/third').touch()
        self.assertEqual(run()['growth'], ['+0 B  +3 个文件    Demo  ·  ~/.demo/run'])
        self.assertFalse(run(True)['growth'])
        base = self.state / 'files-base.gz'
        previous = base.read_bytes()
        inv = self.inventory()
        inv.left = 1
        with self.assertRaises(OverflowError):
            files['scan'](self.state, inv, True)
        self.assertEqual(base.read_bytes(), previous)

    def test_ratchet(self):
        def run(gb, reset=False):
            self.free = gb * 10**9
            files['scan'](self.state, self.inventory(), reset)
            return json.loads((self.state / 'files.json').read_text())

        self.state.mkdir()
        old = dict(time=1, counts={'': 1}, skipped=[])
        files['write'](self.state / 'files-base.gz', old)
        previous = self.state / 'files-previous.gz'
        self.assertEqual(run(130)['best'], self.free)
        self.assertEqual(json.loads(gzip.decompress(previous.read_bytes())), old)
        peak = run(140)
        self.assertEqual(peak['best'], self.free)
        self.assertEqual(json.loads(gzip.decompress(previous.read_bytes()))['free'], 130 * 10**9)
        self.assertEqual(run(140)['start'], peak['start'])
        for name, size in [('Desktop/small', 4096), ('Backups/big', 200000)]:
            (self.home / name).write_bytes(b'x' * size)
        low = run(125)
        self.assertEqual(low['best'], peak['best'])
        self.assertIn('~/Backups', low['growth'][0])
        self.assertIn('~/Desktop', low['growth'][1])
        self.assertLess(low['unattributed'], 15 * 10**9)
        self.assertEqual(run(135)['start'], peak['start'])
        self.assertFalse(run(150)['growth'])
        self.assertEqual(run(120, True)['best'], self.free)
        self.assertEqual(json.loads(gzip.decompress(previous.read_bytes()))['free'], 150 * 10**9)

    def test_permission_changes(self):
        def run(gb, *missing):
            self.free = gb * 10**9
            inv = self.inventory()
            inv.skipped.update(missing)
            files['scan'](self.state, inv, False)
            return json.loads((self.state / 'files.json').read_text())

        baseline = self.state / 'files-base.gz'
        run(134, 'Library/Private')
        partial = baseline.read_bytes()
        # Even with the same number of failures, the paths can differ.
        self.assertIsNone(run(135, 'Library/Other')['unattributed'])
        self.assertEqual(baseline.read_bytes(), partial)
        private = self.home / 'Library/Private'
        private.mkdir()
        (private / 'old').write_bytes(b'x' * 4096)
        restored = run(127)
        self.assertEqual(restored['time'], restored['start'])
        self.assertEqual(restored['unattributed'], 0)
        self.assertEqual(restored['growth'], [])
        self.assertEqual(gzip.decompress((self.state / 'files-previous.gz').read_bytes()),
                         gzip.decompress(partial))
        full = baseline.read_bytes()
        self.assertIsNone(run(145, 'Library/Other')['unattributed'])
        self.assertEqual(baseline.read_bytes(), full)
        later = run(126)
        self.assertEqual(later['start'], restored['start'])
        self.assertEqual(later['unattributed'], 10**9)

    def test_parent_remainder_and_existing_file(self):
        inv = self.inventory()
        inv.counts = {'Desktop/sub': 1, 'Desktop': 2, '': 2}
        inv.sizes = {'Desktop/sub': 3000, 'Desktop': 4000, '': 4000}
        old = {'Desktop/sub': 1000, 'Desktop': 1000, '': 1000}
        self.assertEqual(inv.growth(inv.counts, sizes=old), [
            '+2.00 KB  +0 个文件    ~/Desktop/sub', '+1.00 KB  +0 个文件    ~/Desktop（其余）'])

    def test_incomplete(self):
        inv = self.inventory()
        inv.counts = {'Desktop/unknown/sub': 100, 'Desktop/unknown': 100, 'Desktop': 100}
        self.assertEqual(inv.growth({}, ['Desktop/unknown']), [])


if __name__ == '__main__':
    unittest.main()
