"""Compare the same ordinary child process with and without file protection."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "data-guard"))
sys.path.insert(0, str(ROOT / "Sources"))
import guard
import spinlab

# Use a separate interpreter so only the sandbox case inherits the generated profile.
CHILD = r"""
import os, sqlite3, sys
from pathlib import Path
archive, work = map(Path, sys.argv[1:3])
protected = sys.argv[3] != "plain"
sample = archive / "sample"
replacement = work / "replacement"
replacement.write_bytes(b"new")
with sqlite3.connect(work / "active.sqlite") as db:
    db.execute("CREATE TABLE readings(value INTEGER)")
    db.execute("INSERT INTO readings VALUES(42)")
db.close()
with sqlite3.connect(work / "active.sqlite") as db:
    if db.execute("SELECT value FROM readings").fetchall() != [(42,)]:
        raise RuntimeError("workspace edit failed")
db.close()
if sample.read_bytes() != b"sample":
    raise RuntimeError("unexpected fixture")
def overwrite():
    with sample.open("r+b") as f:
        f.write(b"changed")

checks = {
    "overwrite": overwrite,
    "truncate": lambda: os.truncate(sample, 0),
    "replace": lambda: replacement.replace(sample),
    "rename": lambda: sample.rename(work / "renamed"),
    "create": lambda: (archive / "new").write_bytes(b"new"),
    "delete": sample.unlink,
    "move directory": lambda: archive.rename(work / "moved"),
}
for label, change in checks.items():
    try:
        change()
    except PermissionError:
        if not protected:
            raise
    else:
        if protected:
            raise RuntimeError("unexpectedly allowed " + label)
        if archive.exists():
            sample.write_bytes(b"sample")
print(sys.argv[3], len(checks), "denied" if protected else "allowed", "workspace OK")
"""


def run(mode, archive=None):
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        work = Path(tmp)
        source = work / "input"
        source.mkdir()
        (source / "sample").write_bytes(b"sample")
        if archive is None:
            archive = work / "archive"
            archive.mkdir()
            (archive / "sample").write_bytes(b"sample")
        status = subprocess.run([".build/machost", "file-protection", str(archive)], timeout=10)
        if status.returncode != (0 if mode == "native" else 75):
            raise RuntimeError("unexpected native file protection status")
        if mode == "native":
            # The sticky parent is writable, but only the protected child passes.
            for path, code in [(archive.parent, 75), (archive / "sample", 0)]:
                probe = subprocess.run([".build/machost", "file-protection", str(path)], timeout=10)
                if probe.returncode != code:
                    raise RuntimeError("incorrect sticky ancestor handling")
        prefix = []
        if mode == "sandbox":
            guard.HERE = work
            guard.SHIM = work / "swift"
            (work / "paths.json").write_text(json.dumps({"data": [str(archive)], "config": []}))
            prefix = ["/usr/bin/sandbox-exec", "-p", guard.profile([str(archive)])]
        if mode == "native" and spinlab.batch(str(source), str(archive)) != (True, True):
            raise RuntimeError("missing independent, anchored root fixture")
        subprocess.run([*prefix, "/usr/bin/python3", "-IB", "-c", CHILD, archive, work, mode],
                       check=True, timeout=20)
        if mode != "plain":
            # batch also checks equality of the complete trees, including extra files.
            locked, anchored = spinlab.batch(str(source), str(archive))
            if (locked and anchored) != (mode == "native"):
                raise RuntimeError("unexpected archive ownership")
            recovered = work / "recovered"
            recovered.write_bytes((archive / "sample").read_bytes())
            if recovered.read_bytes() != b"sample":
                raise RuntimeError("recovery failed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["plain", "sandbox", "native"])
    mode = parser.parse_args().mode
    if os.geteuid() == 0:
        parser.error("run as ordinary user only")
    fixture = None
    if mode == "native":
        name = os.environ.get("NATIVE_FIXTURE", "")
        if os.getenv("FIXTURE_RUNNER") != "github-hosted" or not re.fullmatch(
                r"/private/tmp/machost-native\.[a-zA-Z0-9]{10}", name):
            parser.error("native requires the disposable hosted runner fixture")
        fixture = Path(name)
    run(mode, fixture)
