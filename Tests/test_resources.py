import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Inventory(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.entries = self.root / 'skills'
        self.entries.mkdir()
        self.policy = dict(roots={'shared': str(self.entries)}, retired=['former'],
                           tools={'former': {'runtime': str(self.root / 'old')}})

    def scan(self, previous=None, code=0):
        path = self.root / 'policy.json'
        path.write_text(json.dumps(self.policy))
        args = [sys.executable, '-I', '-B', str(Path(__file__).resolve().parents[1] /
                'Sources/resources.py'), str(path)]
        if previous is not None:
            baseline = self.root / 'before'
            baseline.write_text(json.dumps(previous))
            args.append(str(baseline))
        p = subprocess.run(args, capture_output=True, text=True, timeout=5)
        self.assertEqual(p.returncode, code, p.stderr)
        return json.loads(p.stdout)

    def install(self, name, body):
        dest = self.entries / name
        dest.mkdir()
        (dest / 'SKILL.md').write_text(body)
        return dest

    def test_lifecycle(self):
        empty = self.scan()
        src = self.install('sample', 'one')
        alias = self.entries / 'alias'
        alias.symlink_to(src)
        (src / 'SKILL.md').write_text('---\nname: sample\n---\none')
        shared = self.scan(empty)
        self.assertEqual(len(shared['added']), 2)
        self.assertFalse(shared['alerts'])
        other = self.install('other', '---\nname: sample\n---\ntwo')
        self.assertIn('conflict sample', self.scan()['alerts'])
        (other / 'SKILL.md').unlink()
        self.assertTrue(self.scan(code=2)['errors'])
        other.rmdir()
        (src / 'SKILL.md').write_text('---\nname: sample\n---\nthree')
        self.assertEqual(len(self.scan(shared)['changed']), 2)
        alias.unlink()
        self.assertEqual(len(self.scan(shared)['removed']), 1)

    def test_retire_and_reappear(self):
        self.install('caller', 'invoke `former`')
        old = self.root / 'old'
        old.mkdir()
        before = self.scan()
        self.assertIn('retired residue former/runtime', before['alerts'])
        self.assertIn('reference former shared/caller:1', before['alerts'])
        old.rmdir()
        self.assertEqual(self.scan(before)['removed'], ['tool:former/runtime'])
        old.mkdir()
        self.assertIn('retired residue former/runtime', self.scan()['alerts'])
        self.install('former', 'back')
        self.assertIn('retired entry shared/former', self.scan()['alerts'])

    def test_retirement_keeps_source_and_archive(self):
        roles = self.policy['tools']['former']
        for role in ('source', 'archive'):
            roles[role] = str(self.root / role)
        self.assertEqual(self.scan()['alerts'], ['missing former/archive', 'missing former/source'])
        for role in ('source', 'archive'):
            Path(roles[role]).mkdir()
        self.assertFalse(self.scan()['alerts'])

    def test_tool(self):
        script = self.root / 'script'
        script.write_text('exit 1')
        self.policy['tools']['utility'] = {'launcher': str(script)}
        first = self.scan()
        script.write_text('exit 2')
        self.assertEqual(self.scan(first)['changed'], ['tool:utility/launcher'])

    def test_unreadable_and_partial(self):
        (self.entries / 'gone').symlink_to('nowhere')
        self.assertIn('dangling shared/gone', self.scan()['alerts'])
        (self.entries / 'gone').unlink()
        baseline = self.scan()
        pipe = self.install('pipe', 'ok') / 'SKILL.md'
        pipe.unlink()
        os.mkfifo(pipe)
        broken = self.scan(code=2, previous=baseline)
        self.assertNotIn('removed', broken)
        pipe.unlink()
        pipe.write_text('restored')
        self.assertTrue(self.scan(code=2, previous=broken)['errors'])
        self.assertEqual(self.scan(baseline)['added'], ['shared/pipe'])
        self.assertTrue(self.scan(code=2, previous={})['errors'])


    def test_scopes(self):
        packages = self.root / 'packages'
        cached = packages / 'vendor' / 'extension' / 'version' / 'skills' / 'sample'
        cached.mkdir(parents=True)
        (cached / 'SKILL.md').write_text('cached')
        sync = self.entries / 'sync' / 'account' / 'sample'
        sync.mkdir(parents=True)
        (sync / 'SKILL.md').write_text('active')
        lock = self.root / 'lock.json'
        lock.write_text(json.dumps({'skills': {'sample': {'source': 'vendor'},
                                                'former': {}}}))
        self.policy.update(plugins={'cache': str(packages)}, lock=str(lock),
                           synced={'remote': str(self.entries / 'sync')},
                           containers=['shared/sync'], sources={'local': str(self.root)})
        report = self.scan()
        self.assertEqual(report['alerts'], ['unmatched lock former'])
        self.assertEqual(len(report['records']), 2)
        item = report['records']['remote/account/sample']
        self.assertEqual(item['source'], 'local')
        self.assertEqual(item['lock_hint'], 'vendor')
        lock.write_text('{')
        self.assertTrue(self.scan(code=2)['errors'])

    def test_interruption(self):
        first = self.scan()
        self.install('new', 'new')
        del first['records']
        self.assertTrue(self.scan(first, code=2)['errors'])
        self.assertIn('shared/new', self.scan()['records'])
        self.policy['roots']['missing'] = str(self.root / 'absent')
        self.assertTrue(self.scan(code=2)['errors'])


if __name__ == '__main__':
    unittest.main()
