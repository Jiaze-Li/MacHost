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
