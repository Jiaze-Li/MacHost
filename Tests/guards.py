"""Exercise installed interfaces only, without launching any checked command."""
import hashlib, json, os, shutil, subprocess, tempfile, unittest
from pathlib import Path

class Guards(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / '.local/share/agent-guard'
        self.root.mkdir(parents=True)

    def run_tool(self, *args, **kwargs):
        return subprocess.run(args, env=dict(os.environ, HOME=str(self.home)),
                              capture_output=True, text=True, timeout=8, **kwargs)

    def test_hooks(self):
        for name in ('guard.py', 'desktop.py'):
            shutil.copy(Path(os.getenv('GUARDS', 'Guards')) / name, self.root)
        for client in ('codex', 'claude', 'gemini', 'agy', 'opencode', 'desktop'):
            for target in ('Safari', 'Rhythm'):
                command = 'open -a ' + target
                event = {'tool_input': {'command': command}}
                script = ['guard.py', client]
                if client == 'agy':
                    event = {'toolCall': {'args': {'CommandLine': command}}}
                if client == 'desktop':
                    script = ['desktop.py']
                    event = {'tool_input': {'code': 'await cua.getApp("%s")' % target}}
                p = self.run_tool('/usr/bin/python3', '-IB', *script, cwd=self.root, input=json.dumps(event))
                deny = target == 'Rhythm'
                self.assertEqual(p.returncode, 2 if deny and client != 'agy' else 0, p.stderr)
                if client == 'agy':
                    self.assertEqual(json.loads(p.stdout).get('decision') == 'deny', deny)
        log = self.root / 'denials.log'
        self.assertTrue(log.exists(), '保护页需要可核对的拒绝记录')
        self.assertEqual([s.split()[1] for s in log.read_text().splitlines()],
                         ['codex', 'claude', 'gemini', 'agy', 'opencode', 'desktop'])
        self.assertNotIn('Rhythm', log.read_text())

    def test_desktop(self):
        sample = self.home / 'sample'
        rules = self.root / 'blocked.sha256'
        sample.write_bytes(b'_CGEventTapCreate')
        rules.write_text(hashlib.sha256(sample.read_bytes()).hexdigest())
        for expected, content in [('blocked', sample.read_bytes()), ('observe', b'_CGEventTapCreate2'), ('no match', b'ordinary')]:
            sample.write_bytes(content)
            p = self.run_tool(os.getenv('DESKTOP', '.build/DesktopGuard'), '--check', sample, rules)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertTrue(p.stdout.startswith(expected), p.stdout)

    def test_isolated(self):
        if self.run_tool('.build/session').stdout.strip() != 'desktop':
            self.skipTest('No GUI session for positive control')
        (self.root / 'headless.sb').write_text('(version 1)(allow default)')
        p = self.run_tool('Guards/agent-isolated', '/bin/sh', '-c', '.build/session')
        self.assertEqual(p.stdout.strip(), 'headless', p.stderr)
        self.assertEqual(self.run_tool('Guards/agent-isolated', '/usr/bin/true').returncode, 0)
        (self.root / 'headless.sb').unlink()
        self.assertEqual(self.run_tool('Guards/agent-isolated', '.build/session').stdout.strip(), 'headless')

    def test_lifecycle(self):
        def manage(action, tool):
            return self.run_tool('/usr/bin/python3', '-IB', 'Guards/manage.py', action, tool, '--stage', self.home)
        policy = self.root / 'blocked.sha256'
        policy.write_text('personal')
        for tool, entry in [('agent', '.local/bin/agent-guard'), ('isolated', '.local/bin/agent-isolated'),
                            ('desktop', 'Library/LaunchAgents/local.desktop-guard.plist')]:
            before = {p for p in self.home.rglob('*') if not p.is_dir()}
            p = manage('install', tool)
            self.assertEqual(p.returncode, 0, p.stderr)
            path = self.home / entry
            data = path.read_bytes()
            path.write_bytes(b'old')
            self.assertEqual(manage('update', tool).returncode, 0)
            self.assertEqual(path.read_bytes(), data)
            self.assertEqual(manage('uninstall', tool).returncode, 0)
            self.assertEqual(before, {p for p in self.home.rglob('*') if not p.is_dir()})
            self.assertEqual(policy.read_text(), 'personal')

    def test_restart_failure(self):
        import importlib.util
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location('manage', 'Guards/manage.py')
        manager = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(manager)
        binary = self.root / 'DesktopGuard'
        binary.write_bytes(b'old')
        (self.root / 'blocked.sha256').write_text('a' * 64)
        job = self.home / 'Library/LaunchAgents/local.desktop-guard.plist'
        job.parent.mkdir(parents=True)
        job.write_bytes(b'old job')
        with patch('pwd.getpwuid', return_value=type('User', (), {'pw_dir': str(self.home)})), \
             patch('sys.argv', ['manage', 'update', 'desktop']), \
             patch.object(manager, 'launch', return_value=subprocess.CompletedProcess([], 0)), \
             patch.object(manager, 'start', side_effect=[RuntimeError('failed'), None]) as start:
            with self.assertRaisesRegex(RuntimeError, 'failed'):
                manager.main()
            self.assertEqual(start.call_count, 2)
        self.assertEqual(binary.read_bytes(), b'old')
        self.assertEqual(job.read_bytes(), b'old job')

    def test_stage_cannot_escape(self):
        elsewhere = self.home / 'elsewhere'
        elsewhere.mkdir()
        (self.home / '.local/bin').symlink_to(elsewhere)
        p = self.run_tool('/usr/bin/python3', '-IB', 'Guards/manage.py', 'install', 'isolated', '--stage', self.home)
        self.assertNotEqual(p.returncode, 0)
        self.assertFalse(list(elsewhere.iterdir()))

    def test_rotation(self):
        shutil.copy('Guards/guard.py', self.root)
        log = self.root / 'denials.log'
        log.write_bytes(b'x' * 65536)
        for client in ('claude','codex'):
            p = self.run_tool('/usr/bin/python3', '-IB', self.root / 'guard.py', client,
                              input=json.dumps({'tool_input': {'command': 'open -a Rhythm'}}))
            self.assertEqual(p.returncode, 2)
        self.assertEqual([s.split()[1] for s in log.read_text().splitlines()], ['claude','codex'])
        self.assertEqual((self.root / 'denials.previous').read_bytes(), b'x' * 65536)
