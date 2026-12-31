"""The old machine supplies definitions only. Never infer a verified backup from presence."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

collect = runpy.run_path(str(Path(__file__).parents[1]/'Sources/migration.py'))['collect']


class Migration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.home = self.root/'Users/demo'
        self.config = self.home/'Downloads/scripts/dotfiles'
        (self.config/'machost').mkdir(parents=True)
        (self.home/'dotfiles').symlink_to(self.config)
        self.file = self.config/'machost/files.json'
        self.file.write_text('private sample')
        (self.config/'.env').write_text('never include')
        (self.home/'Library/LaunchAgents').mkdir(parents=True)
        (self.home/'Library/LaunchAgents/demo.plist').write_text('private argument')
        (self.home/'Backups').mkdir()

    def test_manifest(self):
        def inventory():
            report = collect(self.home, self.root)
            wire = json.dumps(report)
            for secret in ['private sample', 'never include', 'private argument', str(self.home), '.env']:
                self.assertNotIn(secret, wire)
            return {row['title']:row for row in report['rows']}
        old = inventory()
        self.assertIn('demo.plist', old)
        self.assertIn('~/dotfiles/machost/files.json', old)
        self.assertEqual(old['独立备份与科研数据']['state'], '待核实')
        self.file.write_text('changed')
        new = inventory()
        self.assertNotEqual(old['~/dotfiles/machost/files.json'], new['~/dotfiles/machost/files.json'])
        self.assertEqual(old['demo.plist'], new['demo.plist'])

    def test_versions_and_links(self):
        import plistlib
        package = self.root/'opt/homebrew/Cellar/demo/2.1'
        package.mkdir(parents=True)
        app = self.root/'Applications/Example.app/Contents'
        app.mkdir(parents=True)
        (app/'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString':'1.3'}))
        (self.config/'mac-scripts').mkdir()
        script = self.config/'mac-scripts/test.sh'
        script.write_text('echo test')
        (self.config/'mac-scripts/link.sh').symlink_to(script)
        rows = {r['title']:r for r in collect(self.home, self.root)['rows']}
        self.assertEqual(rows['Example.app']['detail'], '1.3')
        self.assertEqual(rows['demo']['detail'], '2.1')
        self.assertEqual(rows['~/dotfiles/mac-scripts/link.sh']['state'], '待核实')
        self.assertEqual(rows['~/dotfiles/mac-scripts/test.sh']['state'], '已记录')

if __name__ == '__main__':
    unittest.main()
