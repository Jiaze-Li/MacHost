"""Retire a synthetic skill inside a disposable home folder with local Git remotes."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'Sources/resources.py'
GH = '''#!/usr/bin/python3 -IB
import json, os, sys
# Without an explicit repository gh may choose a fork's upstream, which belongs to someone else.
origin = sys.argv[sys.argv.index('-R') + 1]
log = os.environ['FAKE_GH']
rows = json.load(open(log)) if os.path.exists(log) else []
if sys.argv[1:3] == ['pr', 'list']:
    print(json.dumps([r for r in rows if not r['merged'] and r['origin'] == origin]))
else:
    head = sys.argv[sys.argv.index('--head') + 1]
    rows.append(dict(headRefName=head, merged=False, url='https://example.invalid/' + head, origin=origin))
    json.dump(rows, open(log, 'w'))
    print(rows[-1]['url'])
'''


class Retirement(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.home = self.base / 'home'
        self.home.mkdir()
        (self.base / 'bin').mkdir()
        gh = self.base / 'bin/gh'
        gh.write_text(GH)
        gh.chmod(0o755)
        self.log = self.base / 'gh.json'
        self.env = dict(HOME=str(self.home), PATH=f'{self.base}/bin:/usr/bin:/bin', FAKE_GH=str(self.log),
                        GIT_CONFIG_NOSYSTEM='1', GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.invalid',
                        GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0=f'url.{self.base}/.insteadOf',
                        GIT_CONFIG_VALUE_0='https://github.com/test/',
                        GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.invalid')

        # 1. The source in a repository on main. 2. An old worktree of it.
        self.skills = self.repo('code/skills', {
            'handoff/SKILL.md': '---\nname: handoff\n---\nbody\n',
            'planner/SKILL.md': '---\nname: planner\n---\nFor code, invoke `handoff` first.\nKeep this line.\n'})
        self.old = self.home / 'code/skills-old'
        self.git(self.skills, 'worktree', 'add', '-q', '-b', 'old', str(self.old))
        # 3. A client link to the source, and one into the old worktree.
        self.link('.claude/skills/handoff', self.skills / 'handoff')
        self.link('.gemini/config/skills/elsewhere', self.old / 'handoff')
        # 4 and 5. Independent copies in two clients.
        for client in ('.codex', '.agents'):
            self.write(client + '/skills/handoff/SKILL.md', '---\nname: handoff\n---\nbody\n')
        self.app = self.repo('code/app', {
            'AGENTS.md': 'Build first.\nUse /handoff for every change.\n',
            'check.py': 'MARK = "<!-- handoff:v1 -->"\n'})
        self.policy = self.write('machost/resources.json', json.dumps(dict(
            roots={'claude': str(self.home / '.claude/skills')}, sources={'mine': str(self.skills)},
            links={'mine/handoff': ['claude'], 'mine/planner': ['claude']}), indent=2))
        # Similar names, plain prose and history.
        self.write('notes/handoff/readme.txt', 'not a skill')
        self.write('.codex/skills/handoffs/SKILL.md', '---\nname: handoffs\n---\nother\n')
        self.write('.claude/CLAUDE.md', 'Write a short handoff at the end. See handoff-notes.\n')
        self.write('.claude/projects/x/session.jsonl', '{"text":"run /handoff now"}\n')
        self.write('Backups/one/handoff/SKILL.md', '---\nname: handoff\n---\nbody\n')

    def write(self, name, text):
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def link(self, name, target):
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.symlink_to(target)
        return path

    def git(self, folder, *args):
        return subprocess.check_output(['git', '-C', str(folder), *args], env=self.env, text=True,
                                       stderr=subprocess.STDOUT)

    def repo(self, name, files):
        remote = self.base / (name.replace('/', '-') + '.git')
        subprocess.check_call(['git', 'init', '-q', '--bare', '-b', 'main', str(remote)], env=self.env)
        path = self.home / name
        path.mkdir(parents=True)
        self.git(path, 'init', '-q', '-b', 'main')
        for key, text in files.items():
            self.write(name + '/' + key, text)
        self.git(path, 'add', '.')
        self.git(path, 'commit', '-qm', 'start')
        self.git(path, 'remote', 'add', 'origin', 'https://github.com/test/' + remote.name)
        self.git(path, 'remote', 'add', 'upstream', 'https://github.com/someone/else.git')
        self.git(path, 'push', '-qu', 'origin', 'main')
        return path

    def run_script(self, *args, code=0):
        done = subprocess.run([sys.executable, '-I', '-B', str(SCRIPT), str(self.policy), *map(str, args)],
                              env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, code, done.stderr + done.stdout)
        return json.loads(done.stdout)

    def trace(self):
        return self.run_script('--trace', 'handoff')

    def confirm(self, plan):
        edits = {'For code, invoke `handoff` first.': 'For code, follow the repository.',
                 'Use /handoff for every change.': ''}
        path = self.base / 'confirm.json'
        path.write_text(json.dumps(dict(
            bodies=[b['path'] for b in plan['bodies']],
            references=[dict(path=r['path'], text=r['text'], new=None if r['auto'] else edits[r['text']])
                        for r in plan['references']])))
        return path

    def merge_all(self):
        rows = json.loads(self.log.read_text())
        for row in rows:
            if not row['merged']:
                # The working copy that opened the request is gone. Merge in the remote itself.
                for remote in self.base.glob('*.git'):
                    if subprocess.run(['git', '-C', str(remote), 'rev-parse', '-q', '--verify', row['headRefName']],
                                      env=self.env, capture_output=True).returncode == 0:
                        self.git(remote, 'update-ref', 'refs/heads/main', row['headRefName'])
                        self.git(remote, 'branch', '-qD', row['headRefName'])
                row['merged'] = True
        self.log.write_text(json.dumps(rows))

    def finish(self):
        report = self.run_script('--retire', 'handoff', '--confirm', self.confirm(self.trace()))
        for _ in range(3):
            if report['state'] == 'retired':
                break
            self.merge_all()
            report = self.run_script('--retire', 'handoff')
        return report

    def names(self, rows):
        return sorted(str(Path(r['path']).relative_to(self.home)) for r in rows)

    def test_finds_every_copy_link_and_reference_without_a_registry(self):
        plan = self.trace()
        self.assertEqual(self.names(plan['bodies']), sorted([
            'code/skills/handoff', 'code/skills-old/handoff', '.claude/skills/handoff',
            '.gemini/config/skills/elsewhere', '.codex/skills/handoff', '.agents/skills/handoff']))
        self.assertEqual(self.names(plan['references']), sorted([
            'code/skills/planner/SKILL.md', 'code/skills-old/planner/SKILL.md',
            'code/app/AGENTS.md', 'machost/resources.json']))
        actions = {str(Path(b['path']).relative_to(self.home)): b['action'] for b in plan['bodies']}
        self.assertEqual(actions['code/skills/handoff'], 'pr')
        self.assertEqual(actions['code/skills-old/handoff'], 'commit')
        self.assertEqual(actions['.codex/skills/handoff'], 'move')
        self.assertEqual(actions['.claude/skills/handoff'], 'unlink')
        # A caller is visible before anything is retired.
        self.assertEqual(plan['needed_by'], ['planner'])

    def test_similar_names_and_working_markers_are_never_proposed(self):
        plan = self.trace()
        proposed = self.names(plan['bodies']) + self.names(plan['references'])
        self.assertFalse([p for p in proposed if 'notes/' in p or 'handoffs' in p or 'Backups' in p
                          or p.endswith('check.py') or p == '.claude/CLAUDE.md'])
        self.assertEqual([(m['marker'], m['files']) for m in plan['markers']],
                         [('handoff:v1', [str(self.app / 'check.py')])])
        # Ordinary prose is shown for a decision, not counted as a call.
        self.assertEqual(self.names(plan['unclear']), ['.claude/CLAUDE.md'])
        self.assertEqual(plan['records'], {'logs': 1, 'copies': 1, 'documents': 0})

    def test_one_confirmation_reaches_zero_and_keeps_recoverable_copies(self):
        report = self.finish()
        self.assertEqual((report['state'], report['bodies'], report['references']), ('retired', [], []))
        self.assertEqual((self.skills / 'planner/SKILL.md').read_text(),
                         '---\nname: planner\n---\nFor code, follow the repository.\nKeep this line.\n')
        self.assertEqual((self.app / 'AGENTS.md').read_text(), 'Build first.\n')
        for kept in ('notes/handoff/readme.txt', '.codex/skills/handoffs/SKILL.md', 'Backups/one/handoff/SKILL.md',
                     'code/app/check.py'):
            self.assertTrue((self.home / kept).is_file(), kept)
        policy = json.loads(self.policy.read_text())
        self.assertEqual((policy['retired'], list(policy['links'])), (['handoff'], ['mine/planner']))
        saved = self.home / 'Library/Application Support/MacHost/retired/handoff'
        self.assertEqual(len(list(saved.glob('*/*/SKILL.md'))), 2)
        self.assertEqual(self.run_script('--catalog', '--traces')['retired'],
                         {'handoff': {'bodies': 0, 'references': 0}})

    def test_references_go_before_bodies(self):
        report = self.run_script('--retire', 'handoff', '--confirm', self.confirm(self.trace()))
        self.assertEqual((report['state'], len(report['bodies'])), ('waiting', 6))
        self.assertEqual(len([n for n in report['notes'] if n.startswith('等待合并 https')]), 2, report['notes'])
        self.assertEqual(len(json.loads(self.log.read_text())), 2)
        self.assertEqual(sorted(r['origin'] for r in json.loads(self.log.read_text())),
                         ['test/code-app', 'test/code-skills'])
        # Asking again while the requests are open neither repeats them nor deletes anything.
        again = self.run_script('--retire', 'handoff')
        self.assertEqual((again['state'], len(again['bodies'])), ('waiting', 6))
        self.assertEqual(len(json.loads(self.log.read_text())), 2)

    def test_daily_check_reports_a_returned_body_or_reference(self):
        self.finish()
        quiet = self.run_script('--catalog', '--traces')
        self.assertFalse([a for a in quiet['alerts'] if a.startswith('retired entry')])
        copy = self.write('project/.claude/skills/handoff/SKILL.md', 'back')
        alerts = self.run_script('--catalog', '--traces')['alerts']
        self.assertIn('retired entry handoff 本体 ' + str(copy.parent), alerts)
        shutil.rmtree(copy.parent)
        rule = self.write('project/GEMINI.md', 'Then call `handoff`.')
        alerts = self.run_script('--catalog', '--traces')['alerts']
        self.assertEqual([a for a in alerts if a.startswith('retired')], ['retired entry handoff 引用 ' + str(rule)])

    def test_uncommitted_copy_is_listed_and_left_alone(self):
        draft = self.old / 'handoff/SKILL.md'
        draft.write_text('unfinished work')
        held = [b for b in self.trace()['bodies'] if b['action'] == 'held']
        self.assertEqual(self.names(held), ['code/skills-old/handoff'])
        report = self.finish()
        self.assertEqual(report['state'], 'waiting')
        self.assertEqual(self.names(report['bodies']), ['code/skills-old/handoff'])
        self.assertEqual(draft.read_text(), 'unfinished work')

    def test_an_unsaved_reference_asks_for_wording_once_it_is_saved(self):
        rules = self.app / 'AGENTS.md'
        rules.write_text(rules.read_text() + 'draft\n')
        plan = self.trace()
        confirm = self.confirm(plan)
        data = json.loads(confirm.read_text())
        for row in data['references']:
            if row['path'] == str(rules):
                row['new'] = None
        confirm.write_text(json.dumps(data))
        report = self.run_script('--retire', 'handoff', '--confirm', confirm)
        self.assertEqual((report['state'], [r['action'] for r in report['references'] if r['path'] == str(rules)]),
                         ('waiting', ['held']))
        self.git(self.app, 'commit', '-qam', 'draft')
        self.git(self.app, 'push', '-q')
        report = self.run_script('--retire', 'handoff')
        self.assertEqual((report['state'], report['new']), ('changed', [str(rules)]))
        self.assertIn('/handoff', rules.read_text())

    def test_wording_given_for_an_unsaved_copy_waits_and_is_used_once_it_is_saved(self):
        # The same line stands in two checkouts, so one wording covers both. Only one of them is unsaved.
        copy = self.old / 'planner/SKILL.md'
        copy.write_text(copy.read_text() + 'draft\n')
        report = self.run_script('--retire', 'handoff', '--confirm', self.confirm(self.trace()))
        self.assertEqual((report['state'], [r['action'] for r in report['references'] if r['path'] == str(copy)]),
                         ('waiting', ['held']))
        self.assertTrue(copy.read_text().endswith('invoke `handoff` first.\nKeep this line.\ndraft\n'))
        self.git(self.old, 'commit', '-qam', 'draft')
        self.run_script('--retire', 'handoff')
        self.assertTrue(copy.read_text().endswith('follow the repository.\nKeep this line.\ndraft\n'))

    def test_nothing_happens_to_items_that_were_not_confirmed(self):
        confirm = self.confirm(self.trace())
        late = self.write('.openclaw/skills/handoff/SKILL.md', 'new')
        report = self.run_script('--retire', 'handoff', '--confirm', confirm)
        self.assertEqual((report['state'], report['new']), ('changed', [str(late.parent)]))
        self.assertTrue((self.home / '.codex/skills/handoff/SKILL.md').is_file())
        self.assertFalse(self.log.exists())

    def test_an_edit_that_keeps_the_name_or_is_missing_is_refused(self):
        confirm = self.confirm(self.trace())
        data = json.loads(confirm.read_text())
        for value in (None, 'Still use `handoff`.'):
            for row in data['references']:
                if row['path'].endswith('AGENTS.md'):
                    row['new'] = value
            confirm.write_text(json.dumps(data))
            self.assertTrue(self.run_script('--retire', 'handoff', '--confirm', confirm, code=2)['errors'])
        self.assertFalse(self.log.exists())
        self.assertIn('/handoff', (self.app / 'AGENTS.md').read_text())

    def test_plugin_copies_are_managed_as_a_plugin(self):
        self.write('.codex/plugins/cache/market/tools/1/skills/handoff/SKILL.md', 'vendor')
        plan = self.trace()
        self.assertEqual([p['plugin'] for p in plan['plugins']], ['market/tools'])
        self.assertFalse([b for b in plan['bodies'] if '/plugins/' in b['path']])
        self.assertEqual(plan['supplied'], [])

    def test_a_plugin_file_that_calls_the_skill_is_shown_and_does_not_block(self):
        for place in ('cache/market/tools/1', 'marketplaces/shop'):
            self.write(f'.codex/plugins/{place}/skills/other/SKILL.md', 'Then invoke `handoff`.')
        caller = self.home / '.codex/plugins/cache/market/tools/1/skills/other/SKILL.md'
        report = self.finish()
        self.assertEqual((report['state'], report['supplied']), ('retired', [str(caller)]))
        self.assertEqual(caller.read_text(), 'Then invoke `handoff`.')
        # The daily check still names it, apart from entries that must reach zero.
        self.assertEqual([a for a in self.run_script('--catalog', '--traces')['alerts'] if a.startswith('retired')],
                         ['retired mention handoff 插件 ' + str(caller)])

    def test_a_policy_kept_in_a_repository_takes_one_retirement_after_another(self):
        text = self.policy.read_text()
        self.policy.unlink()
        self.policy = self.repo('dots', {'machost/resources.json': text}) / 'machost/resources.json'
        self.assertEqual(self.finish()['state'], 'retired')
        plan = self.run_script('--trace', 'planner')
        self.assertEqual([(r['text'], r['auto']) for r in plan['references']], [('移除 mine/planner', True)])
        confirm = self.base / 'second.json'
        confirm.write_text(json.dumps(dict(bodies=[b['path'] for b in plan['bodies']], references=[
            dict(path=r['path'], text=r['text'], new=None) for r in plan['references']])))
        report = self.run_script('--retire', 'planner', '--confirm', confirm)
        for _ in range(2):
            self.merge_all()
            report = self.run_script('--retire', 'planner')
        policy = json.loads(self.policy.read_text())
        self.assertEqual((report['state'], policy['links'], policy['retired']), ('retired', {}, ['handoff', 'planner']))

    def test_a_repository_with_unpushed_work_is_left_alone(self):
        clone = self.home / '.openclaw/skills/handoff'
        self.write('.openclaw/skills/handoff/SKILL.md', 'local only')
        self.git(clone, 'init', '-q', '-b', 'main')
        self.git(clone, 'add', '.')
        self.git(clone, 'commit', '-qm', 'never pushed')
        actions = {b['path']: b['action'] for b in self.trace()['bodies']}
        self.assertEqual(actions[str(clone)], 'held')

    def test_a_client_that_shares_the_name_stays_in_the_policy(self):
        policy = json.loads(self.policy.read_text())
        policy['roots']['handoff'] = str(self.home / '.agents/skills')
        self.policy.write_text(json.dumps(policy))
        self.finish()
        self.assertIn('handoff', json.loads(self.policy.read_text())['roots'])

    def test_a_command_inside_compact_settings_is_rewritten(self):
        hooks = self.write('.claude/settings.json', '{"hooks":[{"command":"claude -p /handoff"},{"command":"ls"}],'
                                                    '"allow":["Skill(handoff)","Read"]}')
        plan = self.trace()
        rows = {r['text']: r['auto'] for r in plan['references'] if r['path'] == str(hooks)}
        self.assertEqual(rows, {'移除 Skill(handoff)': True, 'claude -p /handoff': False})
        confirm = self.base / 'confirm.json'
        edits = {'For code, invoke `handoff` first.': '', 'Use /handoff for every change.': '',
                 'claude -p /handoff': 'claude -p check'}
        confirm.write_text(json.dumps(dict(bodies=[b['path'] for b in plan['bodies']], references=[
            dict(path=r['path'], text=r['text'], new=edits.get(r['text'])) for r in plan['references']])))
        self.run_script('--retire', 'handoff', '--confirm', confirm)
        self.assertEqual(json.loads(hooks.read_text()),
                         {'hooks': [{'command': 'claude -p check'}, {'command': 'ls'}], 'allow': ['Read']})

    def test_an_installed_plugin_copy_is_not_called_retired(self):
        self.write('.codex/plugins/marketplaces/shop/skills/handoff/SKILL.md', 'only a catalog')
        self.assertEqual(self.finish()['state'], 'retired')
        self.write('.codex/plugins/cache/market/tools/1/skills/handoff/SKILL.md', 'vendor')
        report = self.run_script('--retire', 'handoff')
        self.assertEqual(report['state'], 'waiting')
        self.write('.codex/skills/.system/handoff/SKILL.md', 'built in')
        alerts = self.run_script('--catalog', '--traces')['alerts']
        self.assertEqual([a for a in alerts if a.startswith('retired')],
                         ['retired entry handoff 插件 .codex/.system', 'retired entry handoff 插件 market/tools'])

    def test_zero_is_not_retired_while_something_could_not_be_read(self):
        folder = self.home / 'private'
        folder.mkdir()
        folder.chmod(0)
        self.addCleanup(folder.chmod, 0o700)
        report = self.finish()
        self.assertEqual((report['state'], report['bodies'], report['references']), ('unchecked', [], []))

    def test_a_failed_reference_search_keeps_the_inventory(self):
        policy = json.loads(self.policy.read_text())
        for names in ('handoff', ['two words']):
            self.policy.write_text(json.dumps(dict(policy, retired=names)))
            report = self.run_script('--catalog', '--traces', code=2)
            self.assertEqual(report['errors'], ['references incomplete invalid retired names'])
            self.assertEqual([s['name'] for s in report['skills']], ['handoff'])

    def test_unreadable_folder_is_reported(self):
        folder = self.home / 'private'
        folder.mkdir()
        folder.chmod(0)
        self.addCleanup(folder.chmod, 0o700)
        self.assertEqual(self.trace()['unreadable'], [str(folder)])


if __name__ == '__main__':
    unittest.main()
