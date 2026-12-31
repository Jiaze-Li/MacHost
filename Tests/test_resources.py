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

    def scan(self, previous=None, code=0, catalog=False, apply=False):
        path = self.root / 'policy.json'
        path.write_text(json.dumps(self.policy))
        args = [sys.executable, '-I', '-B', str(Path(__file__).resolve().parents[1] /
                'Sources/resources.py'), str(path)]
        if apply:
            args.append('--apply-links')
        if catalog:
            args.append('--catalog')
        if isinstance(catalog, Path):
            args.extend(['--codex-list', str(catalog)])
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

    def test_catalog_keeps_distinct_copies_but_groups_shared_targets(self):
        source = self.install('sample', '---\nname: sample\n---\nshared')
        (self.entries / 'alias').symlink_to(source)
        self.install('copy', '---\nname: sample\n---\nshared')
        report = self.scan(catalog=True)
        self.assertEqual(report['definitions'], 3)
        self.assertEqual(len(report['skills']), 2)
        self.assertEqual(sorted(len(s['entries']) for s in report['skills']), [1, 2])
        self.assertTrue(all(s['status'] == 'unknown' for s in report['skills']))
        self.assertFalse(report['complete'])

    def test_same_body_is_not_enough_to_identify_a_copy(self):
        self.policy['retired'] = []
        a = self.install('one', '---\nname: demo\n---\ncontent')
        b = self.install('two', '---\nname: demo\n---\ncontent')
        (self.entries / 'alias').symlink_to(a)
        for d in (a,b):
            (d / 'helper').write_text('original')
        first = self.scan(catalog=True)
        self.assertEqual(first['copies'], 1)
        self.assertEqual(first['skills'][0]['duplicate'], 'copy')
        warm = self.scan(first, catalog=True)
        self.assertEqual(warm['reads'], 0)
        (b / 'helper').write_text('different')
        last = self.scan(warm, catalog=True)
        self.assertEqual(last['copies'], 0)
        self.assertEqual(last['skills'][0]['duplicate'], 'variant')
        self.assertEqual(last['skills'], self.scan(catalog=True)['skills'])

    def test_oversize_attachment_keeps_inventory_but_never_claims_a_copy(self):
        for name in ['one','two']:
            directory = self.install(name, 'same')
            with (directory / 'large').open('wb') as stream:
                stream.truncate(33 * 1024 * 1024)
        report = self.scan(catalog=True)
        self.assertEqual(report['definitions'], 2)
        self.assertEqual(report['unchecked'], 2)
        self.assertTrue(all(s['duplicate'] == 'unchecked' for s in report['skills']))
        self.assertIn('comparison incomplete shared/one', report['alerts'])

    def test_unaffordable_pair_cannot_starve_smaller_pairs(self):
        for name in ['a','b','x','y']:
            large = name in ('a','b')
            directory = self.install(name, 'large' if large else 'small')
            with (directory / 'asset').open('wb') as stream:
                stream.truncate((31 if large else 1) * 1024 * 1024)
        report = self.scan(catalog=True)
        self.assertEqual(report['copies'], 1)
        self.assertEqual(report['unchecked'], 2)
        self.assertEqual([s['duplicate'] for s in report['skills']],
                         ['unchecked','unchecked','copy','copy'])

    def test_links_preview_repair_and_refuse_overwrite(self):
        source = self.root / 'repo' / 'sample'
        source.mkdir(parents=True)
        (source / 'SKILL.md').write_text('original')
        self.policy.update(sources={'mine':str(source.parent)}, links={'mine/sample':['shared']})
        link = self.entries / 'sample'
        self.assertIn('missing link shared/sample', self.scan(catalog=True)['alerts'])
        self.assertFalse(link.is_symlink())
        self.assertEqual(self.scan(apply=True)['created'], ['shared/sample'])
        self.assertTrue(link.is_symlink() and link.samefile(source))
        self.assertEqual(self.scan(apply=True)['created'], [])
        link.unlink()
        self.install('sample','private')
        self.assertIn('wrong link shared/sample', self.scan(catalog=True)['alerts'])
        self.scan(apply=True, code=2)
        self.assertEqual((link / 'SKILL.md').read_text(), 'private')
        self.policy['links'] = {'mine/../escape':['shared']}
        self.scan(apply=True, code=2)

    def test_reappearance_is_scoped_to_an_entry_not_a_shared_name(self):
        self.policy.update(retired=[], tools={}, absent=['shared/example'])
        self.install('retained', '---\nname: example\n---\nnew')
        baseline = self.scan(catalog=True)
        self.assertEqual(baseline['alerts'], [])
        self.install('example', 'old')
        self.assertIn('retired entry shared/example', self.scan(baseline, catalog=True)['alerts'])

    def test_warm_scan_and_restart_read_only_changed_definitions(self):
        self.policy['retired'] = []
        one = self.install('first', 'one') / 'SKILL.md'
        self.install('second', 'two')
        a = self.scan(catalog=True)
        b = self.scan(a, catalog=True)
        self.assertEqual((b['reads'], b['listings']), (0, 0))
        one.write_text('replacement')
        c = self.scan(b, catalog=True)
        self.assertEqual((c['reads'], c['changed']), (1, ['shared/first']))
        self.install('third', 'three')
        d = self.scan(c, catalog=True)
        self.assertEqual((d['reads'], d['added']), (1, ['shared/third']))
        self.assertEqual(d['skills'], self.scan(catalog=True)['skills'])

    def test_enabled_count_includes_system_and_missing_definitions(self):
        skill = self.install('example', 'text')
        (self.entries / 'alias').symlink_to(skill)
        evidence = self.root / 'native.json'
        rows = [dict(name='example', enabled=True, scope='system', path=str(skill / 'SKILL.md')),
                dict(name='other', enabled=True, scope='user', path=str(self.root / 'outside')),
                dict(name='off', enabled=False, scope='user', path=str(self.root / 'absent'))]
        evidence.write_text(json.dumps(dict(data=[dict(skills=rows, errors=[])])))
        report = self.scan(catalog=evidence)
        self.assertEqual(report['enabled'], 2)
        self.assertFalse(report['complete'])
        self.assertEqual(sorted(s['status'] for s in report['skills']), ['active','unmapped'])

    def test_client_collision_is_scoped_and_includes_unmapped(self):
        path = self.install('sample', 'body') / 'SKILL.md'
        proof = self.root / 'client'
        one = dict(name='sample', enabled=True, path=str(path))
        two = dict(one, path=str(self.root / 'system'))
        proof.write_text(json.dumps(dict(data=[dict(skills=[one, one, two], errors=[])])))
        report = self.scan(catalog=proof)
        self.assertEqual(report['collisions'], ['sample'])
        self.assertTrue(all(row['collision'] for row in report['skills']))
        proof.write_text(json.dumps(dict(data=[dict(skills=[one], errors=[]), dict(skills=[two], errors=[])])))
        self.assertEqual(self.scan(catalog=proof)['collisions'], [])
        self.assertIsNone(self.scan(catalog=True)['collisions'])

    def test_plugin_switch_does_not_disable_personal_alias(self):
        source = self.install('example', 'body')
        (self.entries / 'alias').symlink_to(source)
        settings = self.root / 'settings'
        settings.write_text('{"plugins":{"example":{"enabled":false},"alias":{"enabled":false}}}')
        self.policy['clients'] = {'shared': {'kind':'gemini','settings':str(settings)}}
        row = self.scan(catalog=True)['skills'][0]
        self.assertEqual(row['status'], 'unknown')
        self.assertEqual(row['disabled'], [])

    def test_retirement_preview_reuses_package_owner(self):
        package = self.root / 'plugins' / 'example' / 'skills' / 'extra'
        package.mkdir(parents=True)
        (package / 'SKILL.md').write_text('body')
        settings = self.root / 'settings.json'
        settings.write_text('{"plugins":{"example":{"enabled":false}}}')
        self.policy.update(packages={'items': str(self.root / 'plugins')},
                           clients={'items': {'kind':'gemini','settings':str(settings)}},
                           keep=['necessary'])
        report = self.scan(catalog=True)
        self.assertEqual(report['skills'][0]['status'], 'disabled')
        self.assertNotIn('proposal', report['skills'][0])
        settings.write_text('{"plugins":{}}')
        self.assertEqual(self.scan(report, catalog=True)['skills'][0]['status'], 'unknown')
        self.assertTrue((package/'SKILL.md').is_file())

    def test_only_configured_watch_paths_and_retargeted_alias(self):
        target = self.root / 'outside'
        target.mkdir()
        (target / 'SKILL.md').write_text('first')
        link = self.entries / 'alias'
        link.symlink_to(target)
        report = self.scan(catalog=True)
        self.assertIn(str(target), report['watch'])
        self.assertIn(str(self.entries), report['watch'])
        link.unlink()
        current = self.scan(report, catalog=True)
        self.assertEqual(current['removed'], ['shared/alias'])
        self.assertNotIn(str(target), current['watch'])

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
