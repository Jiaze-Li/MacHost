import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

collect = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'Sources/development.py'))['collect']


class Development(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.code = self.home / 'Downloads/scripts'
        self.code.mkdir(parents=True)

    def git(self, *args):
        return subprocess.check_output(['/usr/bin/git', '-C', self.repo, *args],
            env={'PATH': '/usr/bin:/bin', 'HOME': str(self.home), 'GIT_CONFIG_NOSYSTEM': '1'},
            timeout=5, stderr=subprocess.PIPE)

    def test_worktree(self):
        self.repo = self.code / 'Demo'
        self.repo.mkdir()
        self.git('init', '-b', 'main')
        self.git('config', 'user.email', 'example@example.org')
        self.git('config', 'user.name', 'Example')
        f = self.repo / 'item'
        f.write_text('original')
        self.git('add', 'item')
        self.git('commit', '-m', 'start')
        self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
        def tree():
            items = [r for r in collect(self.home)['rows'] if r['group'] == '工作树']
            self.assertEqual(len(items), 1)
            return items[0]['detail']
        initial = collect(self.home)['rows']
        self.assertTrue(any(r['group'] == '工作树' and (r['bytes'] or 0) >= f.stat().st_blocks * 512
                            for r in initial))
        self.assertIn('未推送 0', tree())
        self.assertIn('未见未提交', tree())
        f.write_text('modified in place')
        self.assertIn('有未提交', tree())
        self.git('commit', '-am', 'local only')
        self.assertIn('未推送 1', tree())
        (self.repo / 'private').touch()
        self.assertIn('有未提交', tree())
        self.git('worktree', 'add', '-b', 'feature', str(self.code / 'Linked'))
        rows = collect(self.home)['rows']
        self.assertEqual(len([r for r in rows if r['group'] == '工作树']), 2)
        self.assertTrue(any('feature' in r['detail'] for r in rows))
        self.assertTrue((self.repo / 'private').exists())

        # A leftover directory can otherwise be mistaken for a working checkout.
        (self.code / 'Linked/.git').unlink()
        self.git('init', '-b', 'unrelated', str(self.code / 'Linked'))
        self.git('-C', str(self.code / 'Linked'), '-c', 'user.name=Test', '-c',
                 'user.email=test@example.org', 'commit', '--allow-empty', '-m', 'new')
        replacement = next(r for r in collect(self.home)['rows']
                           if r['title'].endswith('/Linked') and 'feature' in r['detail'])
        self.assertIn('核对不完整', replacement['detail'])

    def test_build_size(self):
        build = self.code / 'Demo/.build'
        build.mkdir(parents=True)
        (build / 'artifact').write_bytes(b'x' * 128)
        (self.home / '.tart/vms/snapshot').mkdir(parents=True)
        rows = collect(self.home)['rows']
        self.assertEqual({r['group']: r['bytes'] for r in rows},
                         {'构建与依赖': (build / 'artifact').stat().st_blocks * 512, '虚拟机与演练': 0})
        self.assertTrue(all('保留' in r['state'] for r in rows))

    def test_active_handle(self):
        folder = self.home / '.npm/_cacache'
        folder.mkdir(parents=True)
        with (folder / 'active').open('w') as handle:
            handle.write('keep')
            handle.flush()
            self.assertEqual(collect(self.home)['rows'][0]['state'], '占用中')
        self.assertNotEqual(collect(self.home)['rows'][0]['state'], '占用中')

    def test_nested_project(self):
        self.repo = self.code / 'Bundle/Demo'
        self.repo.mkdir(parents=True)
        self.git('init', '-b', 'main')
        self.git('config', 'user.email', 'example@example.org')
        self.git('config', 'user.name', 'Example')
        self.git('commit', '--allow-empty', '-m', 'start')
        (self.repo / '.build').mkdir()
        (self.home / '.cache/spinlab/verify-1').mkdir(parents=True)
        rows = collect(self.home)['rows']
        self.assertEqual({r['group'] for r in rows}, {'工作树', '本地分支', '构建与依赖', '临时项目'})

    def test_no_checkout_commands(self):
        self.repo = self.code / 'Demo'
        self.repo.mkdir()
        self.git('init', '-b', 'main')
        self.git('config', 'user.email', 'example@example.org')
        self.git('config', 'user.name', 'Example')
        (self.repo / '.gitattributes').write_text('item filter=sample\n')
        f = self.repo / 'item'
        f.write_text('old')
        self.git('add', '.gitattributes', 'item')
        self.git('commit', '-m', 'start')
        self.git('config', 'filter.sample.clean', 'touch ran-filter && cat')
        f.write_text('new')
        before = (self.repo / '.git/index').read_bytes()
        report = collect(self.home)
        self.assertTrue(any('有未提交' in r['detail'] for r in report['rows']))
        self.assertFalse((self.repo / 'ran-filter').exists())
        self.assertEqual((self.repo / '.git/index').read_bytes(), before)
        # Positive control in this disposable checkout proves the hook can fire.
        self.git('status', '--porcelain')
        self.assertTrue((self.repo / 'ran-filter').exists())

    def test_allocated_once(self):
        folder = self.home / '.cache/uv'
        folder.mkdir(parents=True)
        data = folder / 'payload'
        data.write_bytes(b'x' * 10001)
        os.link(data, folder / 'alias')
        (folder / 'outside').symlink_to(self.home)
        (self.home / '.npm').symlink_to('.cache')
        (self.home / '.cache/_cacache').mkdir()
        result = collect(self.home)
        self.assertEqual([r['bytes'] for r in result['rows']], [data.stat().st_blocks * 512])
        self.assertEqual(data.read_bytes(), b'x' * 10001)
        self.assertTrue((folder / 'outside').is_symlink())


if __name__ == '__main__':
    unittest.main()
