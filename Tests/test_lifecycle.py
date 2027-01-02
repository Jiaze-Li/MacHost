"""Exercise the installed command's composition, only in a temporary HOME."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

SRC = Path(__file__).resolve().parents[1] / 'Sources'
PREFIX = (SRC / 'automation.py').read_text().split('if __name__')[0]
FAKE = """
def probe(args, **kw):
    if args[1] == "print-disabled": return subprocess.CompletedProcess(args, 0, "")
    assert args[:2] == ['/bin/launchctl', 'print']
    result = os.environ['PROBE']
    return subprocess.CompletedProcess(args, 0 if result == 'loaded' else 113, '',
        'Could not find service "' + args[2].split('/')[-1] + '" in domain for user gui: 501' if result=='missing' else '')
subprocess.run = probe
"""
PROGRAM = PREFIX + FAKE + '\n' + (SRC / 'lifecycle.py').read_text()


class Lifecycle(unittest.TestCase):
    label = 'com.jack.clean-build-cache'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        name = self.label + '.plist'
        self.source = self.home / 'dotfiles/mac-scripts/launchd' / name
        self.agent = self.home / 'Library/LaunchAgents' / name
        self.park = self.home / 'Library/Application Support/MacHost/lifecycle'
        self.data = plistlib.dumps(dict(Label=self.label, ProgramArguments=['/usr/bin/false']))
        for path in (self.source, self.agent):
            path.parent.mkdir(parents=True)
            path.write_bytes(self.data)

    probe = 'loaded'

    def test_unrecognized_history_never_replaced(self):
        history = self.park.parent / 'automation-history.json'
        history.parent.mkdir(parents=True)
        original = '{"entries": [], "events": []}'
        history.write_text(original)
        report = json.loads(self.cli('--recent'))
        self.assertTrue(report['warnings'])
        self.assertEqual(history.read_text(), original)

    def test_weekly_changes_skip_incomplete_scans_and_do_not_retain_commands(self):
        def recent():
            return json.loads(self.cli('--recent'))['changes']
        self.assertEqual(recent(), [])
        monitor = self.agent.parent / 'example.sampler.plist'
        job = dict(Label='example.sampler', ProgramArguments=['/bin/sh', str(self.home / 'old.sh'), 'private-arg'])
        monitor.write_bytes(plistlib.dumps(job))
        self.assertIn('新增', recent()[0])
        job['ProgramArguments'][1] = str(self.home / 'new.sh')
        monitor.write_bytes(plistlib.dumps(job))
        events = recent()
        self.assertIn('变更', events[0])
        self.assertEqual(events, recent())
        monitor.write_bytes(b'broken')
        self.assertTrue(json.loads(self.cli('--recent'))['warnings'])
        monitor.unlink()
        events = recent()
        self.assertEqual(len(events), 3)
        self.assertIn('消失', events[0])
        self.assertIn('example.sampler', events[0])
        history = self.park.parent / 'automation-history.json'
        self.assertNotIn('private-arg', history.read_text())
        self.assertNotIn(str(self.home), history.read_text())
        later = PROGRAM.replace("if __name__ == '__main__':", "time.time = lambda: 5000000000\nif __name__ == '__main__':")
        self.assertEqual(json.loads(self.cli('--recent', program=later))['changes'], [])

    def test_unreadable_system_entry_keeps_history(self):
        system = self.home / 'system/LaunchDaemons'
        system.mkdir(parents=True)
        (system / 'vendor.plist').write_bytes(b'broken')
        program = PROGRAM.replace("Path('/Library') if", "Path(%r) if True or" % str(system.parent))
        report = json.loads(self.cli('--recent', program=program))
        self.assertTrue(report['warnings'])
        self.assertIn('changes', report)

    def test_inventory_only_folds_exact_script_path(self):
        script = self.home / 'dotfiles/mac-scripts/demo.sh'
        other = self.home / 'dotfiles/agent-env/demo.sh'
        other.parent.mkdir()
        for path in (script, other):
            path.write_text('exit 1')
        job = dict(Label=self.label, ProgramArguments=['/bin/sh', str(script)], StartInterval=900)
        for path in (self.agent, self.source):
            path.write_bytes(plistlib.dumps(job))
        rows = json.loads(self.cli('--inventory'))['rows']
        self.assertEqual(len(rows), 2)
        spare = next(r for r in rows if r['group']=='手动运行')
        self.assertIn('agent-env/demo.sh', spare['detail'])
        self.assertEqual(spare['state'], '没找到调用')
        row = next(r for r in rows if r.get('label') == self.label)
        self.assertIn('启动项提及', row['detail'])
        self.assertEqual(row['trigger'], '每 900 秒')
        self.assertIsNone(row['result'])

    def test_every_script_sits_under_what_starts_it(self):
        scripts = self.home / 'dotfiles/mac-scripts'
        (scripts / 'helper.py').write_text('import deeper.py')
        (scripts / 'second.py').write_text('import deeper.py')
        (scripts / 'job.sh').write_text('python3 helper.py second.py')
        (scripts / 'aliased.sh').write_text('exit 0')
        (self.home / 'alias.sh').symlink_to(scripts / 'aliased.sh')
        aliased = dict(Label='com.jack.alias', ProgramArguments=['/bin/bash', str(self.home / 'alias.sh')])
        self.agent.parent.joinpath('com.jack.alias.plist').write_bytes(plistlib.dumps(aliased))
        (scripts / 'deeper.py').write_text('pass')
        (scripts / 'tool').write_text('#!/bin/sh\n')
        (scripts / 'linked.py').write_text('pass')
        tools = self.home / '.local/bin'
        tools.mkdir(parents=True)
        (tools / 'tool').symlink_to(scripts / 'tool')
        (tools / 'linked').symlink_to(scripts / 'linked.py')
        job = dict(Label=self.label, ProgramArguments=['/bin/bash', str(scripts / 'job.sh')])
        other = dict(Label='com.jack.linked', ProgramArguments=[str(tools / 'linked'), 'check'])
        for path in (self.agent, self.source):
            path.write_bytes(plistlib.dumps(job))
        (self.agent.parent / 'com.jack.linked.plist').write_bytes(plistlib.dumps(other))
        rows = {r['title']: r for r in json.loads(self.cli('--inventory'))['rows']}
        self.assertEqual(set(rows), {self.label, 'com.jack.linked', 'com.jack.alias', 'tool'})
        self.assertEqual(rows[self.label]['detail'].count('使用脚本 · ~/dotfiles/mac-scripts/deeper.py'), 1)
        self.assertIn('dotfiles/mac-scripts/aliased.sh', rows['com.jack.alias']['detail'])
        for name in ('job.sh', 'helper.py', 'deeper.py'):
            self.assertIn(name, rows[self.label]['detail'])
        self.assertIn('~/.local/bin/linked', rows['com.jack.linked']['detail'])
        self.assertEqual((rows['tool']['group'], rows['tool']['state']), ('手动运行', '终端命令'))
        self.assertFalse(any(k in r for r in rows.values() for k in ('scriptPath', 'callers', 'command')))

    def test_single_management_row_across_moves(self):
        notes = self.park.parent / 'tasks.json'
        notes.parent.mkdir(parents=True)
        notes.write_text(json.dumps({self.label: dict(name='缓存维护', purpose='清理构建缓存')}))

        def check(actions):
            rows = json.loads(self.cli('--inventory'))['rows']
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]['title'], '缓存维护')
            self.assertIn('清理构建缓存', rows[0]['detail'])
            choices = {a['action']: a['token'] for a in rows[0].get('actions', [])}
            self.assertEqual(set(choices), set(actions))
            return choices

        self.cli('pause', self.label, check(['pause'])['pause'])
        check(['restore'])
        self.probe = 'missing'
        self.cli('retire', self.label, check(['restore', 'retire'])['retire'])
        self.cli('restore', self.label, check(['restore'])['restore'])
        self.assertEqual(self.agent.read_bytes(), self.data)
        self.source.write_bytes(self.data + b' ')
        check([])

    def cli(self, *args, ok=True, program=PROGRAM):
        result = subprocess.run([sys.executable, '-I', '-B', '-c', program, *args],
                                env=dict(HOME=str(self.home), PROBE=self.probe), capture_output=True, text=True, timeout=4)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        self.assertNotIn('Traceback', result.stderr)
        return result.stdout

    def actions(self):
        return {row['action']: row['token'] for row in json.loads(self.cli())['rows']}

    def test_retire_only_unloaded(self):
        self.cli('pause', self.label, self.actions()['pause'])
        self.assertEqual(set(self.actions()), {'restore'})
        self.probe = 'unknown'
        self.assertEqual(set(self.actions()), {'restore'})
        self.probe = 'missing'
        options = self.actions()
        self.assertEqual(set(options), {'retire', 'restore'})
        self.probe = 'loaded'
        self.cli('retire', self.label, options['retire'], ok=False)
        self.probe = 'missing'
        self.cli('retire', self.label, options['retire'])
        self.assertEqual((self.park / (self.label + '.retired')).read_bytes(), self.data)
        self.assertEqual(set(self.actions()), {'restore'})
        self.cli('restore', self.label, self.actions()['restore'])
        self.assertEqual(self.agent.read_bytes(), self.data)

    def test_restore_never_overwrites(self):
        self.cli('pause', self.label, self.actions()['pause'])
        options = self.actions()
        self.assertIn('restore', options)
        self.agent.symlink_to(self.source)
        self.cli('restore', self.label, options['restore'], ok=False)
        self.assertTrue(self.agent.is_symlink())
        self.agent.unlink()
        self.cli('restore', self.label, self.actions()['restore'])
        self.assertEqual(self.agent.read_bytes(), self.data)

    def test_fresh_consent_after_park_replacement(self):
        self.park.mkdir(parents=True)
        original = self.actions()['pause']
        self.park.rename(self.park.with_name('old'))
        self.park.mkdir()
        self.cli('pause', self.label, original, ok=False)
        self.assertEqual(self.agent.read_bytes(), self.data)
        self.cli('pause', self.label, self.actions()['pause'])

    def test_never_overwrite_late_arrival(self):
        # A competing writer wins *after* the final preview, just before the Darwin call.
        race = """
native = ctypes.CDLL
def competing_writer(*args, **kwargs):
    (Path.home() / PARK / 'com.jack.clean-build-cache.paused').write_bytes(b'other')
    return native(*args, **kwargs)
ctypes.CDLL = competing_writer
"""
        program = PROGRAM.replace("if __name__ == '__main__':", race + "\nif __name__ == '__main__':")
        self.cli('pause', self.label, self.actions()['pause'], ok=False, program=program)
        self.assertEqual((self.park / (self.label + '.paused')).read_bytes(), b'other')
        self.assertEqual(self.agent.read_bytes(), self.data)

    def test_no_stale_token_or_redirected_park(self):
        token = self.actions()['pause']
        self.source.write_bytes(self.data + b' ')
        self.agent.write_bytes(self.source.read_bytes())
        self.cli('pause', self.label, token, ok=False)
        self.assertTrue(self.agent.exists())
        self.cli('pause', 'local.agent-guard', token, ok=False)
        self.park.parent.mkdir(parents=True)
        self.park.symlink_to(self.home)
        self.assertFalse(self.actions())
        self.cli('pause', self.label, token, ok=False)
        self.assertTrue(self.agent.exists())

    def test_pause_keeps_original(self):
        actions = self.actions()
        self.assertEqual(set(actions), {'pause'})
        self.assertFalse(self.park.exists())
        self.assertIn('下次登录', self.cli('pause', self.label, actions['pause']))
        self.assertFalse(self.agent.exists())
        self.assertEqual((self.park / (self.label + '.paused')).read_bytes(), self.data)
        self.assertEqual(self.source.read_bytes(), self.data)


if __name__ == '__main__':
    unittest.main()
