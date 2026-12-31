"""python3 data-guard/test_guard.py — edits are reversible, and every loading failure stops the start."""
import shutil, importlib.util, json, os, pathlib, subprocess, tempfile, tomllib, unittest
from unittest import mock
HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("guard", HERE / "guard.py"); g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)


class Guard(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); t = pathlib.Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)
        self.lib = t / "lib"; self.sup = t / "sup"; self.lib.mkdir(); self.sup.mkdir()
        (self.sup / "library_settings.json").write_text(json.dumps({"rootPath": str(self.lib)}))
        (self.sup / "rules_book.json").write_text("{}")
        self.here = t / "here"; self.here.mkdir(); self.paths([str(self.lib), str(self.sup)])
        for k, v in {"HERE": self.here, "SUPPORT": self.sup}.items():
            p = mock.patch.object(g, k, v); p.start(); self.addCleanup(p.stop)
        p = mock.patch.object(g.os, "execv", side_effect=AssertionError("started")); p.start(); self.addCleanup(p.stop)

    def paths(self, data): (self.here / "paths.json").write_text(json.dumps({"data": data, "config": [], "remove": [], "removeSettings": []}))

    def stops(self):
        with self.assertRaises((g.Stop, OSError)): g.run("claude", [])

    def test_starts_when_protected(self):
        with self.assertRaisesRegex(AssertionError, "started"): g.run("claude", [])
        self.assertEqual(g.os.execv.call_args[0][0], "/usr/bin/sandbox-exec")

    def test_agy_starts_inside_the_sandbox_with_its_own_permissions(self):
        with mock.patch.object(g, "sandboxed", return_value=False), mock.patch.object(g, "writable", return_value=[]):
            with self.assertRaisesRegex(AssertionError, "started"): g.run("agy", ["-p", "hi"])
        cmd = g.os.execv.call_args[0][1]
        self.assertEqual((cmd[0], cmd[3:]), ("/usr/bin/sandbox-exec", [str(g.HOME / ".local/bin/agy"), "--no-server", "-p", "hi"]))

    def test_every_client_has_a_shell_function(self):
        for c in g.CLIENTS: self.assertIn(f'guard.py" run {c} "$@" }}\n', g.shell_block().replace(str(g.HERE), ""))
        self.assertEqual(subprocess.run(["/bin/zsh", "-nc", g.shell_block()]).returncode, 0)
        self.assertEqual(g.shell_text(g.shell_text("x\n", True), False), "x\n" + g.ALIAS)

    def test_missing_list(self): (self.here / "paths.json").unlink(); self.stops()
    def test_broken_list(self): (self.here / "paths.json").write_text("{"); self.stops()
    def test_empty_list(self): self.paths([]); self.stops()
    def test_missing_folder(self): self.paths([str(self.lib), str(self.sup), "/nope"]); self.stops()
    def test_moved_library(self): self.paths([str(self.sup)]); self.stops()
    def test_bad_profile(self):
        with mock.patch.object(g, "profile", return_value="(version 1)(nonsense"): self.stops()
    def test_profile_that_does_not_protect(self):
        with mock.patch.object(g, "profile", return_value="(version 1)(allow default)"): self.stops()

    def test_unwritable_data_alone_does_not_skip_the_sandbox(self):
        with mock.patch.object(g, "sandboxed", return_value=False), mock.patch.object(g, "writable", return_value=[]):
            with self.assertRaisesRegex(AssertionError, "started"): g.run("claude", [])
        self.assertEqual(g.os.execv.call_args[0][0], "/usr/bin/sandbox-exec")

    def test_sandbox_unavailable(self):
        with mock.patch.object(g, "sandboxed", return_value=True): self.stops()

    def test_codex_background_server_is_out_of_reach(self):
        import socket
        with tempfile.TemporaryDirectory(dir="/private/tmp") as d, socket.socket(socket.AF_UNIX) as srv:
            srv.bind(d + "/s"); srv.listen()
            code = f"import socket; socket.socket(socket.AF_UNIX).connect('{d}/s')"
            def rc(daemon):
                with mock.patch.object(g, "DAEMON", daemon): box = g.profile(sum(g.protected(), []))
                r = subprocess.run(["/usr/bin/sandbox-exec", "-p", box, "/usr/bin/python3", "-I", "-c", code], capture_output=True, text=True)
                return r.returncode, "PermissionError" in r.stderr
            self.assertEqual(rc(["/private/tmp/none"]), (0, False))
            self.assertEqual(rc([d]), (1, True))

    def test_link_to_protected_place_cannot_be_swapped(self):
        t = pathlib.Path(self.tmp.name); link = t / "link"; link.symlink_to(self.lib); self.paths([str(link), str(self.sup)])
        code = "import os,sys\nfor f in (os.unlink, lambda p: os.rename(p, p + 'x')):\n  try: f(sys.argv[1]); sys.exit(1)\n  except PermissionError: pass"
        box = ["/usr/bin/sandbox-exec", "-p", g.profile(sum(g.protected(), []))]
        self.assertEqual(subprocess.run([*box, "/usr/bin/python3", "-I", "-c", code, str(link)]).returncode, 0)
        self.assertTrue(link.is_symlink())

    def test_planted_temp_link_is_not_followed(self):
        t = pathlib.Path(self.tmp.name); conf = t / "conf"; conf.write_text("old"); victim = self.lib / "v"; victim.write_text("data")
        for n in ("conf.data-guard-tmp", "conf.tmp"): (t / n).symlink_to(victim)
        os.chmod(conf, 0o600); g.write(conf, "new")
        self.assertEqual((conf.read_text(), victim.read_text(), conf.stat().st_mode & 0o777), ("new", "data", 0o600))

    def test_swift_link_is_locked(self):
        shim = pathlib.Path(self.tmp.name) / "swift"; shim.symlink_to(self.lib)
        with mock.patch.object(g, "SHIM", shim): self.assertIn(os.path.realpath(shim.parent) + "/swift", g.links())

    def test_api_editor_runs_inside_the_same_guard_as_codex(self):
        # Issue 15: the editor writes in the client itself, outside a shell-only sandbox.
        config, edit = self.codex_editor()
        api = config.parent.parent / ".codex-api"
        api.mkdir()
        (api / "config.toml").write_text("")
        edit("install")
        script = self.here / "guard.py"
        editor = api / "editor"
        editor.write_text("""#!/usr/bin/python3 -IB
import pathlib, sys
work, data = map(pathlib.Path, sys.argv[-2:])
assert (data / 'original').read_text() == 'ok'
(work / 'edit').write_text('control')
try:
    (data / 'edit').write_text('unexpected')
except PermissionError:
    print('denied')
""")
        editor.chmod(0o700)
        (self.lib / "original").write_text("ok")
        # Replace only the external CLI. The real entry point chooses and execs
        # the sandbox, so an editor that reaches the protected copy fails here.
        driver = """
import runpy, sys
main = runpy.run_path(sys.argv[1])['main']
clients = main.__globals__['CLIENTS']
clients['codex'] = (sys.argv[2], clients['codex'][1])
main(['run', 'codex', *sys.argv[3:]])
"""
        result = subprocess.run(["/usr/bin/python3", "-IB", "-c", driver, str(script), str(editor),
                                 str(self.sup.parent), str(self.lib)], cwd=self.sup.parent,
                                env=dict(os.environ, HOME=str(api.parent.resolve()), CODEX_HOME=str(api.resolve())),
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.sup.parent / "edit").read_text(), "control")
        self.assertFalse((self.lib / "edit").exists(), "API editor created a protected file")
        self.assertEqual(result.stdout.strip(), "denied")

    def test_api_inside_another_sandbox_follows_the_same_rule_as_codex(self):
        config, edit = self.codex_editor(); config = config.resolve()
        api = config.parent.parent / ".codex-api"; api.mkdir(); (api / "config.toml").write_text("")
        edit("install")
        for home in (config.parent, api):
            with self.subTest(home=home.name), mock.patch.dict(os.environ, CODEX_HOME=str(home)), \
                    mock.patch.object(g, "CODEX", [config, api / "config.toml"]), mock.patch.object(g, "sandboxed", return_value=True):
                with mock.patch.object(g, "writable", return_value=[]), self.assertRaisesRegex(AssertionError, "started"): g.run("codex", [])
                self.assertEqual(g.os.execv.call_args[0][1], [str(g.CLIENTS["codex"][0]), "--no-daemon", "-s", "danger-full-access"])
                with mock.patch.object(g, "writable", return_value=["/x"]), self.assertRaises(g.Stop): g.run("codex", [])

    def test_direct_start_of_separate_codex_home_stays_read_only(self):
        t = os.path.realpath(self.tmp.name); conf = f'[projects."{t}/lib"]\ntrust_level = "trusted"\n'
        self.assertEqual(tomllib.loads(g.codex_text(conf, True, False))["default_permissions"], ":read-only")

    def test_separate_codex_home_cannot_write_data_inside_its_workspace(self):
        t = pathlib.Path(os.path.realpath(self.tmp.name)); home = t / "codex"; home.mkdir()
        (home / "config.toml").write_text(g.codex_text("", True, False))
        code = "import os,sys; sys.exit(sum(2 ** i * os.access(p, os.W_OK) for i, p in enumerate(sys.argv[1:])))"
        r = subprocess.run([shutil.which("codex") or str(g.CLIENTS["codex"][0]), "sandbox", "-P", "data-guard", "-C", str(t), "--", "/usr/bin/python3", "-I", "-c", code,
                            str(t), str(self.lib)], env=dict(os.environ, CODEX_HOME=str(home)), capture_output=True, text=True)
        self.assertEqual(r.returncode, 1, r.stderr)  # 1: the workspace is writable, the data folder in it is not

    def codex_editor(self):
        t = pathlib.Path(self.tmp.name)
        config = t / ".codex/config.toml"
        config.parent.mkdir()
        support = t / "Library/Application Support/SpinLab"
        support.parent.mkdir(parents=True)
        support.symlink_to(self.sup)
        script = self.here / "guard.py"
        script.write_bytes((HERE / "guard.py").read_bytes())
        def edit(action):
            if action == "audit":
                return json.loads(subprocess.check_output(["/usr/bin/python3", "-I", "-B", script, action],
                                  env=dict(os.environ, HOME=str(t))))
            subprocess.run(["/usr/bin/python3", "-I", "-B", script, action, "codex"],
                           env=dict(os.environ, HOME=str(t)), check=True, stdout=subprocess.PIPE)
        return config, edit

    def test_codex_reinstall_after_editor_removes_final_newline(self):
        config, edit = self.codex_editor()
        original = 'sandbox_mode = "read-only"\n[profiles.dev]\nmodel = "local"\n'
        config.write_text(original)
        edit("install")
        installed = config.read_text()
        config.write_text(installed.rstrip("\n"))
        edit("install")
        self.assertEqual(config.read_text(), installed)
        config.write_text(installed.rstrip("\n"))
        edit("rollback")
        self.assertEqual(tomllib.loads(config.read_text()), tomllib.loads(original))

    def test_rollback_keeps_user_notes_and_final_setting(self):
        config, edit = self.codex_editor()
        original = '# was: my note\nsandbox_mode = "read-only"'
        config.write_text(original)
        edit("install")
        self.assertEqual(tomllib.loads(config.read_text())["default_permissions"], "data-guard")
        edit("rollback")
        self.assertEqual(config.read_text().strip(), original)

    def test_audit_detects_missing_and_changed_clients_without_writing(self):
        config, edit = self.codex_editor()
        config.write_text('model = "local"\n')
        edit("install")
        report = edit("audit")
        self.assertEqual(report["clients"]["codex"], "match")
        self.assertEqual(report["clients"]["claude"], "missing")
        changed = config.read_text().replace('= "read"', '= "write"')
        config.write_text(changed)
        self.assertEqual(edit("audit")["clients"]["codex"], "drift")
        self.assertEqual(config.read_text(), changed)

    def test_audit_distinguishes_removal_only_locations_from_read_only(self):
        config, edit = self.codex_editor()
        web = config.parent.parent / "web"
        web.mkdir()
        (self.sup / "library_settings.json").write_text(json.dumps({"rootPath": str(self.lib), "webLibraryRepoPath": str(web)}))
        (self.here / "paths.json").write_text(json.dumps({"data": [str(self.lib), str(self.sup)],
            "config": [], "remove": ["~/Library"], "removeSettings": ["rootPath", "webLibraryRepoPath"]}))
        report = edit("audit")
        self.assertEqual(report["deletionOnly"], ["~/Library", "webLibraryRepoPath"])
        self.assertEqual(report["data"], 2)

    def test_removal_hook_keeps_the_project_boundary(self):
        config, _ = self.codex_editor()
        home = config.parent.parent
        (self.here / "paths.json").write_text(json.dumps({"data": [str(self.lib), str(self.sup)],
            "worktreePrefix": "~/example/work-", "config": [], "remove": ["~/project", "~/Library"], "removeSettings": ["rootPath", "webLibraryRepoPath"]}))
        (self.sup / "library_settings.json").write_text(json.dumps({"rootPath": str(self.lib), "webLibraryRepoPath": str(home / "web")}))
        def decision(command):
            event = {"tool_name": "Bash", "cwd": str(home), "tool_input": {"command": command}}
            reply = subprocess.check_output(["/usr/bin/python3", "-IB", self.here / "guard.py", "removal"],
                 input=json.dumps(event), env=dict(os.environ, HOME=str(home)), text=True)
            return json.loads(reply)["hookSpecificOutput"]["permissionDecision"] if reply else None
        for cmd in ("rm project/file", "rm web/file", "rm Library/file", "rm lib/data", "rm -r .", "cd project && rm x"):
            self.assertEqual(decision(cmd), "deny", cmd)
        self.assertEqual(decision("rm /private/tmp/ok && rm 'project/one;two'"), "deny")
        self.assertEqual(decision("rm /private/tmp/ok && rm web/file"), "deny")
        self.assertEqual(decision("rm /private/tmp/ok && rm 'project/unfinished"), "deny")
        self.assertEqual(decision("rm /private/tmp/scratch"), "allow")
        self.assertEqual(decision("cd /private/tmp && rm scratch"), "allow")
        self.assertEqual(decision("rm /private/tmp/scratch # it's temporary"), "allow")
        self.assertEqual(decision("rm /private/tmp/scratch # it's temporary\nrm web/file"), "deny")
        self.assertEqual(decision("rm /private/tmp/scratch#1 && rm web/file"), "deny")
        self.assertIsNone(decision("rm /Users/example/unrelated"))
        self.assertIsNone(decision("echo ok"))
        self.assertEqual(decision("rm ~/example/work-12/scratch"), "allow")
        self.assertIsNone(decision("rm ~/example/work-12/.git"))
        self.assertIsNone(decision("rm ~/example/work-12"))
        self.assertIsNone(decision("rm /private/tmp/x & rm /Users/example/unrelated"))
        self.paths([str(self.lib), str(self.sup)])
        self.assertIsNone(decision("rm ~/example/work-12/scratch"))
        (self.here / "paths.json").unlink()
        self.assertEqual(decision("rm /private/tmp/x"), "deny")

    def test_audit_of_api_home_without_default_home(self):
        config, edit = self.codex_editor()
        api = config.parent.parent / ".codex-api/config.toml"
        api.parent.mkdir()
        api.write_text('model = "local"\n')
        edit("install")
        clients = edit("audit")["clients"]
        self.assertEqual((clients["codex"], clients["codex-api"]), ("missing", "match"))

    def test_edits_are_reversible(self):
        toml = 'a = "x"\nsandbox_mode = "danger-full-access"\nb = 1\n\n[profiles.p]\nsandbox_mode = "read-only"\n'
        for full in (True, False):
            for t in (toml, toml.replace('sandbox_mode = "danger-full-access"\n', ""), "[t]\nk = 1\n", '[profiles.p]\nsandbox_mode = "read-only"\n'):
                n = g.codex_text(t, True, full)
                self.assertEqual(g.codex_text(n, True, full), n)
                self.assertEqual(tomllib.loads(g.codex_text(n, False, full)), tomllib.loads(t))
                self.assertNotIn("sandbox_mode", tomllib.loads(n)); self.assertEqual(tomllib.loads(n).get("profiles"), tomllib.loads(t).get("profiles"))
        self.assertIn("/**/.claude/settings*.json", g.claude_rules()[1]["filesystem"]["denyWrite"])
        for t in ('{\n  "a": 1\n}\n', '{\n  "permissions": {\n    "deny": [\n      "X"\n    ]\n  }\n}\n'):
            n = g.claude_text(t, True); self.assertEqual(g.claude_text(n, True), n); self.assertEqual(g.claude_text(n, False), t)


unittest.main()
