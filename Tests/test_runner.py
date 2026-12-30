"""Public handoff and real local I/O only. Never register services or start a VM."""
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, "Runner")
import agent


class Requests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        (self.home / "inbox").mkdir()

    def test_worker_rejects_root_before_touching_the_inbox(self):
        with patch.object(os, "geteuid", return_value=0), self.assertRaisesRegex(SystemExit, "regular user"):
            agent.work(self.home, {})
        self.assertFalse((self.home / "ready").exists())

    def test_timer_requires_an_executable(self):
        with patch.object(os, "access", side_effect=[False, True]):
            self.assertEqual(agent.timer_path(), "/opt/homebrew/bin/gtimeout")
        with patch.object(os, "access", return_value=False), self.assertRaisesRegex(FileNotFoundError, "coreutils"):
            agent.timer_path()

    def test_fixed_request_is_one_shot_and_cannot_carry_shell_or_paths(self):
        token = agent.submit(self.home)
        self.assertRegex(token, r"^[a-f0-9]{32}$")
        with self.assertRaises(BlockingIOError):
            agent.submit(self.home)
        self.assertEqual(agent.claim(self.home), token)
        self.assertIsNone(agent.claim(self.home))
        pending = self.home / "inbox/request"
        for invalid in ["rm -rf /", "../../some/file", token + " --tart /bin/sh", "f" * 400]:
            pending.write_text(invalid)
            self.assertIsNone(agent.claim(self.home))


    def test_stale_or_indirect_request_cannot_start_a_vm(self):
        pending = self.home / "inbox/request"
        agent.submit(self.home)
        os.utime(pending, (10, 10))
        self.assertIsNone(agent.claim(self.home))
        target = self.home / "target"
        target.write_text("f" * 32)
        pending.symlink_to(target)
        self.assertIsNone(agent.claim(self.home))
        self.assertTrue(target.exists())
        os.mkfifo(pending)
        self.assertIsNone(agent.claim(self.home))

    def test_busy_worker_refuses_new_work_and_keeps_no_backlog(self):
        with agent.exclusive(self.home):
            with self.assertRaises(BlockingIOError):
                agent.submit(self.home)
        self.assertIsNone(agent.claim(self.home))

    def test_approved_files_are_staged_and_changes_fail_closed(self):
        source = self.home / "kit"
        source.mkdir()
        f = source / "guardian"
        f.write_bytes(b"abc")
        approved = {"guardian": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}
        target = self.home / "stage"
        agent.stage(source, target, approved)
        f.write_bytes(b"modified")
        self.assertEqual((target / "guardian").read_bytes(), b"abc")
        with self.assertRaises(ValueError):
            agent.stage(source, self.home / "changed", approved)

    def test_real_local_process_has_deadline_bounded_log_and_no_inherited_secrets(self):
        log = self.home / "result.log"
        os.environ["FAKE_TOKEN"] = "must-not-be-visible"
        code = "import os,time;print(os.getenv('FAKE_TOKEN','clean'),flush=True);print('x'*300000,flush=True);time.sleep(9)"
        rc = agent.run_limited([sys.executable, "-I", "-c", code], log, seconds=1)
        self.assertNotEqual(rc, 0)
        self.assertTrue(log.read_text().startswith("clean"))
        self.assertLessEqual(log.stat().st_size, 131072)

    def test_loaded_job_is_idle_by_default_and_tampering_is_reported_for_its_request(self):
        self.assertIsNone(agent.work(self.home, {}))
        token = agent.submit(self.home)
        (self.home / "kit").mkdir()
        (self.home / "kit/changed").write_bytes(b"oops")
        agent.work(self.home, {"files": {"changed": "bad"}})
        result = agent.status(self.home)
        self.assertEqual(result["request"], token)
        self.assertEqual(result["state"], "failed")
        self.assertIn("unapproved kit", result["detail"])
        self.assertIsNone(agent.claim(self.home))

    def test_success_requires_complete_evidence_from_same_release(self):
        release = "a" * 64
        proof = ("Testing release=" + release + "\nPASS · guest-initiated stop confirmed by Tart\n"
                 "PASS · recovery lock and new work rejected\nVerified release=" + release +
                 "\nPASS · disposable guest drill complete\n")
        self.assertTrue(agent.accepted(0, proof, release))
        self.assertFalse(agent.accepted(0, proof, "b" * 64))
        self.assertFalse(agent.accepted(1, proof, release))
        self.assertFalse(agent.accepted(0, proof.replace("PASS · guest", "guest"), release))
        self.assertFalse(agent.accepted(0, proof + "FAIL · invalid\n", release))

    def test_enrolled_tart_is_checked_before_any_process_launch(self):
        tool = self.home / "tool"
        tool.write_bytes(b"changed")
        token = agent.submit(self.home)
        agent.work(self.home, dict(files={}, tart=str(tool), tool_hash="bad"))
        result = agent.status(self.home)
        self.assertEqual(result["request"], token)
        self.assertIn("Tart changed", result["detail"])
        self.assertFalse((self.home / (token + ".log")).exists())

    def test_third_copy_within_an_hour_is_blocked(self):
        for token in ("a" * 32, "b" * 32):
            (self.home / (token + ".log")).write_bytes(b"failure")
        request = agent.submit(self.home)
        agent.work(self.home, {})
        result = agent.status(self.home)
        self.assertEqual(result["request"], request)
        self.assertIn("budget", result["detail"])

    def test_launchd_recipe_runs_only_an_approved_snapshot_and_records_readiness(self):
        import plistlib
        import subprocess
        import control
        config = plistlib.loads(control.recipe(self.home, {"files": {"bad": "bad"}}))
        self.assertFalse(config.get("KeepAlive"))
        self.assertNotIn("StartInterval", config)
        self.assertEqual(config["WatchPaths"], [str(self.home / "inbox")])
        argv = config["ProgramArguments"]
        self.assertEqual(argv[:5], ["/usr/bin/python3", "-I", "-B", "-u", "-c"])
        subprocess.run(argv, check=True, timeout=6)
        self.assertTrue((self.home / "ready").is_file())
        self.assertEqual(agent.status(self.home)["state"], "idle")
        token = agent.submit(self.home)
        subprocess.run(argv, check=True, timeout=6)
        self.assertEqual(agent.status(self.home)["request"], token)
        self.assertEqual(agent.status(self.home)["state"], "failed")

    def test_prepare_can_never_overwrite_existing_job_or_import_extra_files(self):
        import control
        root = self.home / "enrolled"
        template = self.home / "vm"
        template.mkdir()
        (template / "config.json").write_text("{}")
        tool = self.home / "tart"
        tool.write_bytes(b"fake")
        source = self.home / "batch"
        source.mkdir()
        for name in ("isolation", "machost", "guardian", "other"):
            (source / name).write_text(name)
        control.prepare(root, source, tool, template, self.home)
        self.assertFalse((root / "kit/.build/other").exists())
        self.assertTrue((root / "kit/.build/guardian").is_file())
        self.assertFalse((root / "inbox/request").exists())
        with self.assertRaises(FileExistsError):
            control.prepare(root, source, tool, template, self.home)

    def test_full_handoff_to_real_harness_refuses_writable_template_before_copy(self):
        import control
        import plistlib
        import subprocess
        template = self.home / "template"
        template.mkdir()
        (template / "config.json").write_text("{}")
        binary = self.home / "fake"
        binary.mkdir()
        for name in ("isolation", "machost", "guardian"):
            (binary / name).write_text("placeholder")
        root = self.home / "profile"
        control.prepare(root, binary, Path("/usr/bin/false"), template, self.home)
        config = plistlib.loads((root / (control.LABEL + ".plist")).read_bytes())
        token = agent.submit(root)
        subprocess.run(config["ProgramArguments"], timeout=8, check=True)
        result = agent.status(root)
        self.assertEqual((result["request"], result["state"]), (token, "failed"))
        self.assertIn("template must be read-only", (root / (token + ".log")).read_text())

    def test_scheduled_job_has_its_own_session(self):
        log = self.home / "job.log"
        code = "import os;print(os.getsid(0))"
        self.assertEqual(agent.run_limited([sys.executable, "-I", "-c", code], log, seconds=4), 0)
        self.assertNotEqual(int(log.read_text()), os.getsid(0))

    def test_orphaned_running_result_cannot_be_reported_as_live(self):
        token = "d" * 32
        with agent.exclusive(self.home):
            agent.publish(self.home, token, "running")
            self.assertEqual(agent.status(self.home)["state"], "running")
        result = agent.status(self.home)
        self.assertEqual(result["request"], token)
        self.assertEqual(result["state"], "failed")

    def test_waiting_process_retains_the_single_run_lock_if_worker_dies(self):
        import subprocess
        import time
        code = '''
import sys
sys.path.insert(0, "Runner")
import agent
from pathlib import Path
home = Path(sys.argv[1])
with agent.exclusive(home) as lease:
    agent.run_limited([sys.executable,"-I","-c","import time;print('ready',flush=True);time.sleep(1.5)"],
                      home/"lease.log", seconds=4, lease=lease)
'''
        with subprocess.Popen([sys.executable, "-I", "-B", "-c", code, self.home]) as worker:
            log = self.home / "lease.log"
            for _ in range(60):
                if worker.poll() is not None or (log.exists() and log.stat().st_size):
                    break
                time.sleep(0.05)
            self.assertTrue(log.exists() and log.stat().st_size)
            worker.kill()
            worker.wait(timeout=2)
            with self.assertRaises(BlockingIOError):
                agent.submit(self.home)
        for _ in range(75):
            try:
                with agent.exclusive(self.home):
                    return
            except BlockingIOError:
                time.sleep(0.05)
        self.fail("lease remained locked after child exit")

    def test_temporary_session_accepts_one_fixed_request_and_goes_offline(self):
        import control
        import threading
        import time
        root = self.home / "session"
        (self.home / "config.json").write_text("{}")
        for name in ("isolation", "machost", "guardian"):
            (self.home / name).write_text(name)
        fingerprint = control.prepare(root, self.home, Path("/usr/bin/false"), self.home, self.home)
        with self.assertRaises(ValueError):
            control.session(root, "0" * 64, seconds=1)
        self.assertFalse((root / "ready").exists())
        (root / "kit/.build/machost").write_bytes(b"tamper")
        tokens = []
        def client():
            for _ in range(60):
                if (root / "ready").exists():
                    tokens.append(agent.submit(root))
                    return
                time.sleep(0.02)
        thread = threading.Thread(target=client)
        thread.start()
        control.session(root, fingerprint, seconds=2)
        thread.join(timeout=2)
        self.assertEqual(agent.status(root)["request"], tokens[0])
        self.assertIn("unapproved kit", agent.status(root)["detail"])
        self.assertFalse((root / "ready").exists())

    def test_session_restart_rejects_old_request_and_clears_stale_marker(self):
        import control
        root = self.home / "temp"
        (self.home / "config.json").write_text("{}")
        for name in ("isolation", "machost", "guardian"):
            (self.home / name).write_text(name)
        fingerprint = control.prepare(root, self.home, Path("/usr/bin/false"), self.home, self.home)
        (root / "ready").write_text("stale")
        token = agent.submit(root)
        control.session(root, fingerprint, seconds=0)
        self.assertEqual(agent.status(root)["request"], token)
        self.assertIn("predates", agent.status(root)["detail"])
        self.assertFalse((root / "ready").exists())
        self.assertFalse(list(root.glob("*.log")))

if __name__ == "__main__":
    unittest.main()
