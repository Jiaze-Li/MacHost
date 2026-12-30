"""One local request type: pressure-test the enrolled disposable VM."""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess as sp
import selectors
import time
import tempfile
import uuid


@contextlib.contextmanager
def exclusive(home, *, wait=False):
    fd = os.open(home, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        yield fd
    finally:
        os.close(fd)


def submit(home):
    token = uuid.uuid4().hex
    with exclusive(home), tempfile.NamedTemporaryFile(dir=home) as temp:
        temp.write(token.encode("ascii"))
        temp.flush()
        try:
            os.link(temp.name, home / "inbox/request")
        except FileExistsError:
            raise BlockingIOError("request already pending")
    return token


def claim(home):
    request = home / "inbox/request"
    try:
        info = request.lstat()
    except FileNotFoundError:
        return None
    try:
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or not 0 <= time.time() - info.st_mtime <= 90):
            return None
        fd = os.open(request, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if not os.path.samestat(info, os.fstat(fd)):
                return None
            payload = stream.read(33)
        if re.fullmatch(rb"[a-f0-9]{32}", payload):
            return payload.decode("ascii")
    finally:
        if not stat.S_ISDIR(info.st_mode):
            request.unlink(missing_ok=True)


def digest(path, limit=100_000_000):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(f"not a regular file: {path.name}")
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"oversized file: {path.name}")
    return hashlib.sha256(data).hexdigest(), data


def stage(source, target, approved):
    for name, expected in approved.items():
        actual, data = digest(source / name, 8_000_000)
        if actual != expected:
            raise ValueError(f"unapproved kit: {name}")
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(data)
        if name.startswith(".build/"):
            path.chmod(0o700)


def timer_path():
    for path in ("/usr/bin/timeout", "/opt/homebrew/bin/gtimeout"):
        if os.access(path, os.X_OK):
            return path
    raise FileNotFoundError("No executable timeout. Install Homebrew coreutils.")


def run_limited(command, log, seconds, *, lease=None):
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(Path.home()),
           "LANG": "en_US.UTF-8", "TMPDIR": "/private/tmp"}
    args = [timer_path(), "-k", "15", str(seconds)] + command
    deadline = time.monotonic() + seconds + 20
    with log.open("xb", buffering=0) as output, selectors.DefaultSelector() as ready:
        child = sp.Popen(args, env=env, cwd="/", stdin=sp.DEVNULL, start_new_session=True,
                         pass_fds=() if lease is None else (lease,),
                         stdout=sp.PIPE, stderr=sp.STDOUT)
        try:
            ready.register(child.stdout, selectors.EVENT_READ)
            left = 131072
            while ready.select(max(0, deadline - time.monotonic())):
                data = os.read(child.stdout.fileno(), 8192)
                if not data:
                    break
                left -= output.write(data[:left])
                if time.monotonic() >= deadline:
                    break
            code = child.wait(timeout=max(1, deadline - time.monotonic()))
            return code if left else 74
        finally:
            child.stdout.close()
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def publish(home, token, state, detail=""):
    result = dict(request=token, state=state, detail=detail, updated=int(time.time()))
    with tempfile.NamedTemporaryFile(dir=home, delete=False, mode="w") as f:
        json.dump(result, f)
    os.replace(f.name, home / "status.json")


def status(home):
    try:
        path = home / "status.json"
        result = json.loads(digest(path, 4096)[1])
        if result["state"] == "running":
            try:
                with exclusive(home):
                    # Re-read under the lock: the owner may have just finished.
                    result = json.loads(digest(path, 4096)[1])
                    if result["state"] == "running":
                        result.update(state="failed", detail="worker ended without final result")
            except BlockingIOError:
                pass
        return result
    except FileNotFoundError:
        return {"state": "idle"}


def work(home, profile):
    if os.getuid() == 0 or os.geteuid() != os.getuid():
        raise SystemExit("Run the Tart worker as a regular user")
    os.umask(0o077)
    with exclusive(home, wait=True) as lease:
        with tempfile.NamedTemporaryFile(dir=home, delete=False) as marker:
            marker.write(b"ready")
        os.replace(marker.name, home / "ready")
        token = claim(home)
        if token is None:
            return
        publish(home, token, "running")
        try:
            recent = total = 0
            for log in home.iterdir():
                if re.fullmatch(r"[a-f0-9]{32}\.log", log.name):
                    total += 1
                    recent += time.time() - log.lstat().st_mtime < 3600
                    if total >= 32 or recent >= 2:
                        raise ValueError("copy budget reached (2/hour, 32 retained logs)")
            with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="machost-stage-") as tmp:
                stage(home / "kit", Path(tmp), profile["files"])
                execute(home, token, profile, Path(tmp), lease)
        except (SystemExit, KeyboardInterrupt) as error:
            publish(home, token, "failed", f"worker interrupted: {error}")
            raise
        except Exception as error:
            publish(home, token, "failed", str(error)[:400])


def accepted(code, text, release):
    lines = text.splitlines()
    markers = ["Testing release=" + release, "PASS · guest-initiated stop confirmed by Tart",
               "PASS · recovery lock and new work rejected", "Verified release=" + release,
               "PASS · disposable guest drill complete"]
    if code or not lines or lines[-1] != markers[-1] or "FAIL ·" in text:
        return False
    return [line for line in lines if line in markers or
            line.startswith(("Verified release=", "Testing release="))] == markers


def execute(home, token, profile, kit, lease):
    tool = Path(profile["tart"])
    if digest(tool)[0] != profile["tool_hash"]:
        raise ValueError("Tart changed; inspect before enrolling again")
    source = Path(profile["template"])
    if digest(source / "config.json", 65536)[0] != profile["config_hash"]:
        raise ValueError("template configuration changed")
    log = home / (token + ".log")
    args = ["/usr/bin/python3", "-I", "-B", "-u", str(kit / "Tests/tart.py"),
            "--pressure", "--tart", str(tool), "--template", str(source),
            "--scratch", profile["scratch"]]
    code = run_limited(args, log, 1800, lease=lease)
    text = log.read_bytes().decode("utf-8", "replace")
    if accepted(code, text, profile["release"]):
        publish(home, token, "passed", profile["release"])
    else:
        publish(home, token, "failed", f"exit={code}, inspect {log.name}")
