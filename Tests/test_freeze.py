"""Ordinary caller at the real CLI boundary. No installation or sudo."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

TOOL = Path(__file__).resolve().parents[1] / ".build/archive-lock"


class Requests(unittest.TestCase):
    def test_preflight(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            source = root / 'data'
            source.write_bytes(b'')
            valid = dict(source=str(source), name='x.bin', sha256='e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')

            def refuse(items, reason):
                r = subprocess.run([TOOL, 'freeze', root], input=json.dumps(items),
                                   text=True, capture_output=True, timeout=5)
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(reason, r.stderr)
            install = subprocess.run([TOOL, 'install-freeze'], capture_output=True, text=True, timeout=5)
            self.assertEqual(install.returncode, 1)
            self.assertIn('sudo', install.stderr)
            blocked = subprocess.run([TOOL, 'register-freeze', root / 'new'], capture_output=True, text=True, timeout=5)
            self.assertEqual(blocked.returncode, 1)
            self.assertIn('sudo', blocked.stderr)
            self.assertFalse((root / 'new').exists())
            status = subprocess.run([TOOL, 'verify', root], capture_output=True, text=True, timeout=5)
            self.assertEqual(status.returncode, 1)
            self.assertIn('未登记', status.stderr)
            refuse([valid], '未登记')
            for name in ('../x', 'a/b', '', '.', '..', '.freeze-x', 'a\0b', 'a:b', 'x' * 256):
                refuse([{**valid, 'name': name}], '请求无效')
            refuse([valid, {**valid, 'name': 'X.BIN'}], '请求无效')
            refuse([{**valid, 'sha256': '0'*63}], '请求无效')
            refuse([{**valid, 'source': 'relative'}], '请求无效')
            refuse([], '请求无效')
            link = root / 'link'
            link.symlink_to(source)
            refuse([{**valid, 'source': str(link)}], '来源')


if __name__ == '__main__':
    unittest.main()
