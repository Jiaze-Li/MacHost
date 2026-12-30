"""Small fixtures only. No Tart, external drives or privileged operations."""
import contextlib
import io
from pathlib import Path
import tempfile
import unittest

import tart


class GuestCopy(unittest.TestCase):
    def test_progress_uses_transferred_bytes_including_short_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "original"
            target = Path(tmp) / "copy"
            data = b"x" * (4 * 1024 * 1024) + b"tail"
            source.write_bytes(data)
            log = io.StringIO()
            with contextlib.redirect_stdout(log):
                tart.copy_guest(source, target, len(data))
            self.assertEqual(data, target.read_bytes())
            self.assertIn("4194308/4194308", log.getvalue())

    def test_stall_is_reported_before_the_total_deadline(self):
        import os
        with tempfile.TemporaryDirectory() as tmp:
            pipe = Path(tmp) / "silent"
            os.mkfifo(pipe)
            fd = os.open(pipe, os.O_RDWR | os.O_NONBLOCK)
            try:
                with self.assertRaisesRegex(TimeoutError, "stalled.*0/12"):
                    tart.copy_guest(pipe, Path(tmp) / "copy", 12, idle=0.25)
            finally:
                os.close(fd)

    def test_room_for_a_50_gb_copy_at_10_mb_per_second(self):
        # A slow but moving external drive must survive the old 900 s cutoff.
        self.assertGreater(tart.copy_budget(50_000_000_000), 5000)
        self.assertLessEqual(tart.copy_budget(60_000_000_000), 7200)

    def test_short_copy_cannot_be_accepted(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "truncated"
            src.write_bytes(b"short")
            with self.assertRaisesRegex(OSError, "incomplete"):
                tart.copy_guest(src, Path(tmp) / "copy", 12)

    def test_tart_stop_requires_vm_process_success_and_its_own_marker(self):
        marker = b"guest has stopped the virtual machine\n"
        self.assertTrue(tart.confirmed_stop(0, io.BytesIO(marker)))
        self.assertFalse(tart.confirmed_stop(1, io.BytesIO(marker)))
        self.assertFalse(tart.confirmed_stop(0, io.BytesIO(b"Stopping VM...\n")))
        self.assertFalse(tart.confirmed_stop(0, io.BytesIO(b"noise " + marker)))

    def test_rejects_incompatible_guest_even_when_sdk_is_identical(self):
        # Load-command fields observed on the affected Mac before and after rebuilding.
        report = "      cmd LC_BUILD_VERSION\n  cmdsize 32\n platform 1\n    minos 27.2\n      sdk 27.3\n"
        with self.assertRaisesRegex(SystemExit, "isolation.*27.2"):
            tart.require_guest_target("isolation", report)
        tart.require_guest_target("isolation", report.replace("27.2", "15.0"))
        for invalid in ("", report.replace("27.2", "15.0").replace("platform 1", "platform 2")):
            with self.assertRaises(SystemExit):
                tart.require_guest_target("isolation", invalid)

    def test_only_observed_pressure_can_continue_to_wait_for_shutdown(self):
        disconnect = b"Error: unavailable (14): Transport became inactive\n"
        writing = b"written MiB=64 free-before KiB=16866384\n"
        self.assertFalse(tart.observed_pressure(b"dyld: Symbol not found\nAbort trap: 6\n"))
        self.assertFalse(tart.observed_pressure(disconnect))
        self.assertFalse(tart.observed_pressure(b"written MiB=0 free-before KiB=16866384\n"))
        self.assertTrue(tart.observed_pressure(writing))
        self.assertTrue(tart.observed_pressure(writing + b"rpc error: EOF\nextra diagnostics\n"))
        self.assertTrue(tart.observed_pressure(writing + disconnect))


    def test_probe_distinguishes_agent_from_share_with_real_shell(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "path with spaces"
            self.assertEqual(tart.probe([], script), "agent ready, share unavailable")
            script.touch()
            self.assertEqual(tart.probe([], script), "ready")
            self.assertEqual(tart.probe(["/usr/bin/false"], script), "agent unavailable (exit 1)")

    def test_termination_unwinds_disposable_directory(self):
        import subprocess
        import sys
        with tempfile.TemporaryDirectory() as folder:
            code = """
import tempfile, time, tart, sys
tart.cleanup_on_term()
with tempfile.TemporaryDirectory(dir=sys.argv[1]) as d:
    print(d, flush=True)
    time.sleep(10)
"""
            p = subprocess.Popen([sys.executable, "-B", "-c", code, folder], cwd="Tests",
                                 stdout=subprocess.PIPE, text=True)
            with p:
                directory = p.stdout.readline().strip()
                self.assertTrue(directory)
                p.terminate()
                self.assertNotEqual(p.wait(timeout=4), 0)
                self.assertFalse(Path(directory).exists())

if __name__ == "__main__":
    unittest.main()
