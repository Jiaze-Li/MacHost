"""Prepare a pinned user LaunchAgent, submit a single fixed job or inspect it."""
import argparse
import json
import hashlib
import time
import signal
import os
from pathlib import Path
import plistlib
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import agent

LABEL = "local.machost.tart-pressure"
HOME = Path.home() / "Library/Application Support/MacHost/Tart"


def recipe(home, profile):
    # launchd keeps this snapshot. No import from a mutable checkout on activation.
    code = (HERE / "agent.py").read_text()
    code += f"\nwork(Path({str(home)!r}), {profile!r})\n"
    return plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/python3", "-I", "-B", "-u", "-c", code],
        "RunAtLoad": True, "WatchPaths": [str(home / "inbox")],
        "LimitLoadToSessionType": "Aqua", "ThrottleInterval": 5,
        "ProcessType": "Background", "ExitTimeOut": 25,
    })


def prepare(home, binaries, tool, template, scratch):
    """Build an inactive profile. The installer never follows repository changes."""
    sys.path.insert(0, str(HERE.parent / "Tests"))
    import tart
    inputs = {".build/" + name: binaries / name for name in ("machost", "isolation", "guardian")}
    job = "Service/local.machost.guardian.plist"
    for name in ("Tests/tart.py", "Tests/power.awk", "Tests/pressure.sh", job):
        inputs[name] = HERE.parent / name
    profile = dict(tart=str(tool), template=str(template), scratch=str(scratch),
                   tool_hash=agent.digest(tool)[0],
                   config_hash=agent.digest(template / "config.json", 65536)[0], files={})
    home.mkdir(mode=0o700, parents=True, exist_ok=False)
    (home / "inbox").mkdir(mode=0o700)
    kit = home / "kit"
    for name, path in inputs.items():
        fingerprint, data = agent.digest(path, 8_000_000)
        profile["files"][name] = fingerprint
        target = kit / name
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as output:
            output.write(data)
        if name.startswith(".build/"):
            target.chmod(0o700)
    profile["release"] = tart.release(kit / ".build/guardian", kit / job)
    with (home / "profile.json").open("x") as config:
        json.dump(profile, config)
    candidate = home / (LABEL + ".plist")
    with candidate.open("xb") as file:
        file.write(recipe(home, profile))
    return agent.digest(candidate)[0]


def session(home, expected, seconds=3600):
    """Foreground only. No launchctl, login item, shell or arbitrary task argument."""
    profile = json.loads(agent.digest(home / "profile.json", 16384)[1])
    if hashlib.sha256(recipe(home, profile)).hexdigest() != expected:
        raise ValueError("Unapproved session profile")
    inbox = home / "inbox"
    marker = home / "ready"
    until = time.monotonic() + seconds

    def stop(signum, frame):
        # Finish any in-flight job with its normal deadline and cleanup.
        nonlocal until
        until = 0

    with agent.exclusive(inbox):
        with agent.exclusive(home):
            stale = agent.claim(home)
            if stale:
                agent.publish(home, stale, "failed", "request predates session")
            marker.unlink(missing_ok=True)
            with marker.open("x") as f:
                f.write("session")
        old = {sig: signal.signal(sig, stop) for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM)}
        try:
            print("MacHost Tart ready. Temporary session. Ctrl-C when idle.", flush=True)
            while time.monotonic() < until:
                if (inbox / "request").exists():
                    agent.work(home, profile)
                    print(agent.status(home), flush=True)
                time.sleep(0.5)
        finally:
            marker.unlink(missing_ok=True)
            for sig, handler in old.items():
                signal.signal(sig, handler)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(allow_abbrev=False)
    commands = parser.add_subparsers(dest="action", required=True)
    setup = commands.add_parser("prepare", allow_abbrev=False)
    for flag in ("binaries", "tart", "template", "scratch"):
        setup.add_argument("--" + flag, type=Path, required=True)
    commands.add_parser("session").add_argument("fingerprint")
    commands.add_parser("submit")
    commands.add_parser("status")
    args = parser.parse_args()
    if os.getuid() == 0:
        sys.exit("Only a regular user can use this tool")
    if args.action == "prepare":
        print(prepare(HOME, *(path.resolve(strict=True) for path in
                              (args.binaries, args.tart, args.template, args.scratch))))
    elif args.action == "session":
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            sys.exit("Run in an interactive terminal")
        if (Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")).exists():
            sys.exit("Already enrolled")
        try:
            session(HOME, args.fingerprint)
        except KeyboardInterrupt:
            print("Session ended")
    elif args.action == "submit":
        if not (HOME / "ready").is_file():
            sys.exit("Not enrolled. No request submitted.")
        try:
            print(agent.submit(HOME))
        except BlockingIOError:
            sys.exit("Busy. No request queued.")
    else:
        if not (HOME / "ready").is_file():
            print("No readiness record; last known result follows")
        print(json.dumps(agent.status(HOME)))
        if (HOME / "inbox/request").exists():
            print("Request pending; expires after 90 seconds")


if __name__ == "__main__":
    main()
