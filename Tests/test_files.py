import json
from pathlib import Path
import runpy
import tempfile
import unittest

files = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'Sources/files.py'))
Inventory = files['Inventory']


class LocalFiles(unittest.TestCase):
    def setUp(self):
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
        self.assertEqual(run()['growth'], ['+3    Demo  ·  ~/.demo/run'])
        self.assertFalse(run(True)['growth'])
        base = self.state / 'files-base.gz'
        previous = base.read_bytes()
        inv = self.inventory()
        inv.left = 1
        with self.assertRaises(OverflowError):
            files['scan'](self.state, inv, True)
        self.assertEqual(base.read_bytes(), previous)

    def test_incomplete(self):
        inv = self.inventory()
        inv.counts = {'Desktop/unknown/sub': 100, 'Desktop/unknown': 100, 'Desktop': 100}
        self.assertEqual(inv.growth({}, ['Desktop/unknown']), [])


if __name__ == '__main__':
    unittest.main()
