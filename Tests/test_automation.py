import json
import os
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'Sources/automation.py'))
collect = module['collect']
managed = module['managed']


class Automation(unittest.TestCase):
    label = 'com.jack.clean-build-cache'

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.agents = self.home / 'Library/LaunchAgents'
        self.agents.mkdir(parents=True)
        source = self.home / 'Downloads/scripts/dotfiles'
        source.mkdir(parents=True)
        (self.home / 'dotfiles').symlink_to(source)
        self.folder = self.home / 'dotfiles/mac-scripts/launchd'
        self.folder.mkdir(parents=True)
        self.source = self.folder / (self.label + '.plist')
        self.installed = self.agents / self.source.name
        self.script = self.folder.parent / 'clean-build-cache.sh'
        self.script.write_text('exit 0')
        self.job = dict(Label=self.label, StartInterval=900,
                        ProgramArguments=['/bin/bash', str(self.script), 'never-publish-this'])
        self.source.write_bytes(plistlib.dumps(self.job))
        self.installed.write_bytes(self.source.read_bytes())

    @patch('subprocess.run')
    def test_installed(self, run):
        run.return_value.stdout = f'\tpath = {self.installed}\n\tstate = not running\n\tlast exit code = 0\n'
        run.return_value.returncode = 0
        result = collect(self.home)
        row = next((r for r in result['rows'] if r.get('label') == self.label), None)
        self.assertIsNotNone(row)
        self.assertIn('每 900 秒', row['detail'])
        self.assertIn('配置脚本 · ~/dotfiles/mac-scripts/clean-build-cache.sh', row['detail'])
        self.assertIn('正本一致', row['detail'])
        self.assertIn('退出码 0', row['detail'])
        self.assertIn('业务结果待核实', row['detail'])
        self.assertNotIn('never-publish-this', json.dumps(result))
        self.source.write_bytes(self.source.read_bytes() + b' ')
        result = collect(self.home)
        self.assertNotIn(self.label, [r.get('label') for r in result['rows']])
        self.assertIn('正本有差异', str(result))

    @patch('subprocess.run', side_effect=OSError)
    def test_script_callers(self, _):
        helper = self.folder.parent / 'maintenance.py'
        helper.write_text('raise AssertionError("do not run")')
        self.script.write_text('python3 "$HOME/dotfiles/mac-scripts/maintenance.py" secret-value')
        tools = self.home / '.local/bin'
        tools.mkdir(parents=True)
        (tools / 'demo').symlink_to(helper)
        notes = self.home / 'Library/Application Support/MacHost/tasks.json'
        notes.parent.mkdir(parents=True)
        notes.write_text(json.dumps({'manual.example': dict(manual=True, name='手动示例', purpose='示例用途')}))
        result = collect(self.home)
        rows = {r['title']:r for r in result['rows']}
        self.assertIn('maintenance.py', rows)
        self.assertIn('clean-build-cache.sh', rows['maintenance.py']['detail'])
        self.assertIn('~/.local/bin/demo', rows['maintenance.py']['detail'])
        self.assertIn(self.label, rows['clean-build-cache.sh']['detail'])
        self.assertIn('示例用途', rows['手动示例']['detail'])
        self.assertNotIn('secret-value', str(result))
        self.assertNotIn('never-publish-this', str(result))
        self.assertEqual(rows[self.label]['state'], '待核实')

    @patch('subprocess.run', side_effect=OSError)
    def test_separate_preview_from_execution(self, _):
        label = 'com.jack.workspace-tidy'
        self.job.update(Label=label, StartCalendarInterval=dict(Hour=10, Minute=30))
        (self.agents / (label + '.plist')).write_bytes(plistlib.dumps(self.job))
        log = self.home / 'Library/Application Support/workspace-tidy/log.jsonl'
        log.parent.mkdir(parents=True)
        def detail():
            return next(row['detail'] for row in collect(self.home)['rows'] if row['title'] == label)
        record = dict(time=1234567890, applied=False, errors=[], removed=['never-publish-this'])
        log.write_text(json.dumps(record))
        self.assertIn('仅预览', detail())
        self.assertIn('每天 10:30', detail())
        record['applied'] = True
        log.write_text(json.dumps(record))
        self.assertIn('已执行', detail())
        self.assertNotIn('never-publish-this', detail())
        record['errors'] = ['private message']
        log.write_text(json.dumps(record))
        self.assertIn('有错误', detail())
        self.assertNotIn('private message', detail())
        log.write_text('{')
        self.assertIn('业务结果待核实', detail())

    @patch('subprocess.run', side_effect=OSError)
    def test_file_scan_evidence(self, _):
        label = 'local.machost.files'
        (self.agents / (label + '.plist')).write_bytes(plistlib.dumps(dict(self.job, Label=label)))
        stats = self.home / 'Library/Application Support/MacHost/files.json'
        stats.parent.mkdir(parents=True)
        def detail():
            return next(row['detail'] for row in collect(self.home)['rows'] if row['title'] == label)
        report = dict(time=1234567890, count=45, skipped=1)
        stats.write_text(json.dumps(report))
        self.assertIn('45 个文件', detail())
        self.assertIn('1 处未读取', detail())
        self.assertIn('已过期', detail())
        report['count'] = -1
        stats.write_text(json.dumps(report))
        self.assertIn('业务结果待核实', detail())

    @patch('subprocess.run', side_effect=OSError)
    def test_incomplete_inventory(self, _):
        (self.agents / 'bad.plist').write_bytes(b'bad')
        more = self.agents / 'last.plist'
        more.write_bytes(plistlib.dumps(dict(self.job, Label='other')))
        # Directory order must not hide intact entries after the first corrupt one.
        original = Path.iterdir
        def ordered(folder):
            return iter(sorted(original(folder)))
        with patch.object(Path, 'iterdir', ordered):
            result = collect(self.home)
        self.assertTrue(result['warnings'])
        self.assertNotIn(self.label, [r.get('label') for r in result['rows']])
        self.assertEqual({r['title'] for r in result['rows'] if r['group'] == '用户启动项'},
                         {self.label, 'other'})

    @patch('subprocess.run')
    def test_confirm_unloaded(self, run):
        run.return_value.returncode = 113
        run.return_value.stderr = 'permission denied'
        self.assertEqual(collect(self.home)['rows'][0]['state'], '待核实')
        run.return_value.stderr = f'Could not find service "{self.label}" in domain for user gui'
        self.assertEqual(collect(self.home)['rows'][0]['state'], '未加载')

    @patch('subprocess.run', side_effect=OSError)
    def test_shell_wrapped_jobs(self, _):
        for label, relative, seconds in [('closeout', 'tidy/project.py', 900),
                                         ('installer', 'Project Updater/update.py', 1800)]:
            script = self.home / 'Library/Application Support' / relative
            script.parent.mkdir(parents=True)
            script.write_text('raise AssertionError("private-body")')
            command = f'/usr/bin/python3 -Bu "$HOME/Library/Application Support/{relative}" --private; exit $?'
            job = dict(Label=label, StartInterval=seconds, ProgramArguments=['/bin/bash', '-c', command])
            (self.agents / (label + '.plist')).write_bytes(plistlib.dumps(job))

            def current():
                return next(r for r in collect(self.home)['rows'] if r['title'] == label)
            row = current()
            self.assertIn('配置脚本 · ~/Library/Application Support/' + relative, row['detail'])
            self.assertIn('修改于', row['detail'])
            self.assertIn(f'每 {seconds} 秒', row['detail'])
            self.assertNotIn('private', str(row))
            self.assertNotIn('label', row)
            os.utime(script, (1000000000, 1000000000))
            self.assertNotEqual(row, current())
            script.unlink()
            self.assertIn('文件待核实', current()['detail'])
            script.symlink_to(self.script)
            self.assertIn('文件待核实', current()['detail'])

    def test_literal_script_only(self):
        detail = module['_script_detail']
        path = str(self.home / 'demo.py')
        self.assertEqual(detail(self.home, dict(Program=path)), '配置脚本 · ~/demo.py')
        for args in [['python3', '-c', path], ['python3', '-m', path],
                     ['bash', '-c', 'echo "$HOME/demo.py"'],
                     ['bash', '-c', 'python3 "$HOME/../demo.py"'],
                     ['bash', '-c', 'python3 "$HOME/$(secret).py"'],
                     ['bash', '-c', 'python3 "$HOME/demo.py"suffix'],
                     ['bash', '-c', 42], ['python3', '/tmp/data.py']]:
            self.assertIsNone(detail(self.home, dict(ProgramArguments=args)))

    def test_control_requires_unique_reviewed_install(self):
        self.assertTrue(managed(self.home, self.label))
        self.source.write_bytes(self.source.read_bytes() + b' ')
        self.assertFalse(managed(self.home, self.label))
        self.source.write_bytes(self.installed.read_bytes())
        self.assertTrue(managed(self.home, self.label))
        alias = self.agents / 'second.plist'
        alias.write_bytes(self.installed.read_bytes())
        self.assertFalse(managed(self.home, self.label))
        alias.unlink()
        self.installed.unlink()
        self.installed.symlink_to(self.source)
        self.assertFalse(managed(self.home, self.label))
        self.assertFalse(managed(self.home, 'local.agent-guard'))


if __name__ == '__main__':
    unittest.main()
