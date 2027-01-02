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
        self.assertIsNone(row['result'])
        self.assertIn('配置脚本 · ~/dotfiles/mac-scripts/clean-build-cache.sh', row['detail'])
        self.assertIn('正本一致', row['detail'])
        self.assertIn('退出码 0', row['detail'])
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
        self.assertEqual(rows[self.label]['state'], '状态未知')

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
        self.assertNotIn('业务结果', detail())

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
        self.assertNotIn('业务结果', detail())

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
        self.assertEqual({r['title'] for r in result['rows'] if r['group'] in ('后台任务', '第三方软件')},
                         {self.label, 'other'})

    @patch('subprocess.run')
    def test_confirm_unloaded(self, run):
        run.return_value.returncode = 113
        run.return_value.stderr = 'permission denied'
        self.assertEqual(collect(self.home)['rows'][0]['state'], '状态未知')
        run.return_value.stderr = f'Could not find service "{self.label}" in domain for user gui'
        self.assertEqual(collect(self.home)['rows'][0]['state'], '未启用')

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

    @patch('subprocess.run')
    def test_disabled_override_is_not_a_failed_run(self, run):
        from subprocess import CompletedProcess
        def reply(args, **kwargs):
            if args[1] == 'print-disabled':
                return CompletedProcess(args, 0, f'  "{self.label}" => disabled\n')
            return CompletedProcess(args, 113, '', f'Could not find service "{self.label}" in domain')
        run.side_effect = reply
        self.assertEqual(collect(self.home)['rows'][0]['state'], '已停用')
        run.side_effect = None
        run.return_value.returncode = 0
        run.return_value.stdout = f'\tpath = {self.installed}\n\tlast exit code = 1\n'
        self.assertEqual(collect(self.home)['rows'][0]['state'], '上次失败')

    @patch('subprocess.run', side_effect=OSError)
    def test_node_entry_and_missing_dependencies(self, _):
        node = self.home / 'bin/node'
        node.parent.mkdir()
        node.symlink_to('/bin/false')
        script = self.home / 'sync.js'
        script.touch()
        self.job.update(ProgramArguments=[str(node), str(script), 'sensitive'])
        self.installed.write_bytes(plistlib.dumps(self.job))
        def current():
            return collect(self.home)['rows'][0]
        self.assertIn('~/sync.js', current()['detail'])
        self.assertIn('解释器 · ~/bin/node', current()['detail'])
        self.assertNotIn('sensitive', str(current()))
        script.unlink()
        self.assertIn('脚本缺失', current()['state'])
        script.touch()
        node.unlink()
        self.assertIn('解释器失效', current()['state'])

    @patch('subprocess.run', side_effect=OSError)
    def test_shared_hooks_keep_each_event_without_exposing_commands(self, _):
        guard = self.home / '.local/share/agent-guard/guard.py'
        backup = self.home / 'dotfiles/workspace-tidy/backups.py'
        for script in (guard, backup):
            script.parent.mkdir(parents=True)
            script.touch()
        for directory, file, before in [('.codex','hooks.json','PreToolUse'),
                                        ('.claude','settings.json','PreToolUse'),
                                        ('.gemini','settings.json','BeforeTool')]:
            config = self.home / directory / file
            config.parent.mkdir()
            cmd = f"/bin/sh -c 'exec /usr/bin/python3 -I -B \"$0\" client' {backup}"
            first = dict(command=f'/usr/bin/python3 -I {guard} hidden-value')
            hooks = {before: [dict(hooks=[first, dict(command=cmd)])]}
            if before == 'PreToolUse':
                hooks['Stop'] = [dict(hooks=[dict(command=cmd)])]
            config.write_text(json.dumps(dict(hooks=hooks)))
        result = collect(self.home)
        rows = [r for r in result['rows'] if r['group']=='AI Hooks']
        self.assertEqual(len(rows), 2)
        for script, count in [(guard, 3), (backup, 5)]:
            row = next(r for r in rows if script.name in r['detail'])
            self.assertIn(f'{count} 个入口', row['trigger'])
            for client in ['Claude','Codex','Gemini']:
                self.assertIn(client, row['trigger'])
            self.assertNotIn('label', row)
            self.assertEqual(row['state'], '已配置')
        self.assertNotIn('hidden-value', str(result))
        self.assertNotIn(backup.name,[r['title'] for r in result['rows']])
        config.write_text('{')
        self.assertTrue(collect(self.home)['warnings'])

    @patch('subprocess.run', side_effect=OSError)
    def test_feature_names_and_related_manual_control(self, _):
        for label in ('com.jack.spinlab-update', 'com.jack.spinlab-closeout',
                      'com.user.autoeject-idle-disks'):
            (self.agents / (label + '.plist')).write_bytes(plistlib.dumps(dict(self.job, Label=label)))
        notes = {'desktop.eject':dict(manual=True, name='磁盘设置'),
                 'com.user.autoeject-idle-disks':dict(name='磁盘服务')}
        rows = {r['title']:r for r in collect(self.home, notes)['rows']}
        self.assertIn('SpinLab 应用更新', rows)
        self.assertIn('SpinLab 仓库同步与收尾', rows)
        self.assertIn('磁盘设置', rows['磁盘服务']['detail'])
        self.assertIn('磁盘服务', rows['磁盘设置']['detail'])

    @patch('subprocess.run', side_effect=OSError)
    def test_commands_and_dangling_link(self, _):
        folder = self.home / 'bin'
        folder.mkdir()
        alias = folder / 'demo'
        alias.symlink_to(self.script)
        tool = folder / 'standalone'
        tool.write_text('#!/bin/sh\nexit 1')
        tool.chmod(0o700)
        def commands():
            return [r for r in collect(self.home)['rows'] if r['group']=='个人命令']
        self.assertEqual([r['title'] for r in commands()], ['standalone'])
        self.assertIn('~/bin/demo', str(collect(self.home)))
        self.script.unlink()
        self.assertIn('链接断开', [r['state'] for r in commands()])

    @patch('subprocess.run', side_effect=OSError)
    def test_desktop_control_matches_only_verified_link(self, _):
        desktop = self.home / 'Desktop'
        desktop.mkdir()
        target = self.folder.parent / 'desktop/外接盘自动弹出管理.command'
        target.parent.mkdir()
        target.touch()
        link = desktop / target.name
        link.symlink_to(target)
        notes = {'desktop.eject':dict(manual=True, name='磁盘设置')}
        def check():
            return next(r for r in collect(self.home, notes)['rows'] if r['title']=='磁盘设置')
        self.assertIn('~/Desktop/', check()['detail'])
        self.assertEqual(check()['state'], '入口已核实')
        link.unlink()
        self.assertEqual(check()['state'], '仅登记')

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


    @patch('subprocess.run')
    def test_named_exit_code_is_a_failure(self, run):
        run.return_value.returncode = 0
        run.return_value.stdout = f'\tpath = {self.installed}\n\tlast exit code = 75: EX_TEMPFAIL\n'
        row = collect(self.home)['rows'][0]
        self.assertEqual((row['state'], row['result']), ('上次失败', '上次退出码 75'))

    @patch('subprocess.run', side_effect=OSError)
    def test_unreadable_system_entry_is_named_and_others_listed(self, _):
        folder = self.home / 'system/LaunchAgents'
        folder.mkdir(parents=True)
        (folder / 'broken.plist').write_bytes(b'broken')
        (folder / 'linked.plist').symlink_to(self.installed)
        (folder / 'z.plist').write_bytes(plistlib.dumps(dict(Label='com.vendor.z')))
        result = collect(self.home, system=folder.parent)
        titles = [r['title'] for r in result['rows']]
        self.assertIn('com.vendor.z', titles)
        self.assertIn(self.label, titles)
        self.assertIn('系统启动目录 LaunchAgents 读不到 broken.plist、linked.plist', result['warnings'])

    @patch('subprocess.run')
    def test_system_and_third_party_jobs(self, run):
        system = self.home / 'system'
        (system / 'LaunchDaemons').mkdir(parents=True)
        own = system / 'LaunchDaemons/local.archive-lock.plist'
        own.write_bytes(plistlib.dumps(dict(Label='local.archive-lock', KeepAlive=True)))
        (self.agents / 'com.vendor.updater.plist').write_bytes(plistlib.dumps(dict(Label='com.vendor.updater')))
        run.return_value.returncode = 0
        run.return_value.stdout = f'\tpath = {own}\n\tstate = running\n'
        rows = {r['title']: r for r in collect(self.home, system=system)['rows']}
        self.assertEqual((rows['归档锁']['group'], rows['归档锁']['state']), ('后台任务', '正在运行'))
        self.assertEqual(rows['com.vendor.updater']['group'], '第三方软件')
        self.assertIn(['/bin/launchctl', 'print', 'system/local.archive-lock'], [c.args[0] for c in run.call_args_list])

if __name__ == '__main__':
    unittest.main()
