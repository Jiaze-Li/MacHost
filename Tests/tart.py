"""Offline disposable Tart acceptance. --check does not launch or copy a VM."""
import argparse
import threading
import io
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import socket
import signal
import subprocess as sp
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
NAME = "machost-drill"
SHARE = "/Volumes/My Shared Files/kit"


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def require_guest_target(name, report):
    versions = re.findall(r"^\s*minos\s+(\S+)", report, re.M)
    platforms = re.findall(r"^\s*platform\s+(\S+)", report, re.M)
    require("cmd LC_BUILD_VERSION" in report and platforms in (["1"], ["MACOS"])
            and versions in (["15.0"], ["15.0.0"]),
            f"{name}: incompatible guest target {versions} {platforms}; rebuild with make pressure-kit or make vm-kit")


def check_kit(files):
    for binary in files:
        if binary.name not in {"isolation", "machost", "guardian", "vm-guardian", "runaway"}:
            continue
        report = sp.run(["/usr/bin/otool", "-arch", "arm64", "-hv", "-l", binary],
                        capture_output=True, text=True, check=True, timeout=10).stdout
        require(os.access(binary, os.X_OK) and re.search(r"^MH_MAGIC_64\s+ARM64\s+.*\bEXECUTE\b", report, re.M),
                f"{binary.name}: expected arm64 executable")
        require_guest_target(binary.name, report)
        print(f"PASS · {binary.name} arm64 macOS 15.0", flush=True)


def copy_budget(size):
    # Decimal bytes at 10 MB/s plus five minutes, with an absolute upper limit.
    return min(7200, max(900, size / 10_000_000 + 300))


def copy_guest(source, disk, size, *, idle=180):
    # dd writes sequentially to a new file. Parent and child share its open file
    # offset, independent of space preallocated by the external filesystem.
    with source.open("rb") as src, disk.open("xb", buffering=0) as out:
        start = advanced = time.monotonic()
        deadline = start + copy_budget(size)
        previous = 0
        proc = sp.Popen(["/bin/dd", "bs=4m"], stdin=src, stdout=out)
        try:
            while True:
                try:
                    proc.wait(timeout=max(0, min(15, idle, deadline - time.monotonic())))
                except sp.TimeoutExpired:
                    pass
                now = time.monotonic()
                count = out.tell()
                print(f"Guest copy: {count}/{size} bytes ({count / size:.1%}, {now-start:.0f}s)", flush=True)
                if proc.returncode is not None:
                    if proc.returncode:
                        raise sp.CalledProcessError(proc.returncode, proc.args)
                    if count != size or os.fstat(out.fileno()).st_size != size:
                        raise OSError(f"incomplete copy: {count}/{size} bytes")
                    return
                if count > previous:
                    previous, advanced = count, now
                if now - advanced >= idle:
                    raise TimeoutError(f"copy stalled at {count}/{size} bytes")
                if now >= deadline:
                    raise TimeoutError(f"copy deadline at {count}/{size} bytes")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=10)


def confirmed_stop(code, output):
    return code == 0 and b"guest has stopped the virtual machine" in output.read(65536).splitlines()


def observed_pressure(output):
    # After writing starts, Tart can disconnect silently or with different errors.
    # This only permits waiting. Independent stop and reboot evidence remain mandatory.
    return any(re.fullmatch(rb"written MiB=[1-9][0-9]* free-before KiB=[0-9]+", line)
               for line in output.splitlines())


def capture_output(stream, transcript):
    # Each process has its own capture. Drain even after the cap.
    with stream:
        while True:
            data = stream.read1(4096)
            if not data:
                return
            transcript.write(data[:65536 - transcript.tell()])
            print(data.decode("utf-8", "replace"), end="", flush=True)


def run_writer(command, timeout=150):
    transcript = io.BytesIO()
    proc = sp.Popen(command, stdout=sp.PIPE, stderr=sp.STDOUT)
    try:
        reader = threading.Thread(target=capture_output, args=(proc.stdout, transcript), daemon=True)
        reader.start()
        code = proc.wait(timeout=timeout)
        reader.join(timeout=5)
        require(not reader.is_alive(), "pressure command output unavailable")
        if code:
            if not observed_pressure(transcript.getvalue()):
                raise sp.CalledProcessError(code, command)
            print(f"Writer exited {code} after pressure began. Checking independent evidence", flush=True)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


def probe(guest, script):
    command = 'echo agent-ready; test -r "$1" && echo share-ready'
    try:
        reply = sp.run(guest + ["/bin/sh", "-c", command, "probe", str(script)],
                       stdout=sp.PIPE, stderr=sp.DEVNULL, timeout=8)
    except sp.TimeoutExpired:
        return "agent timeout"
    lines = reply.stdout.splitlines()
    if b"agent-ready" not in lines:
        return f"agent unavailable (exit {reply.returncode})"
    if reply.returncode or b"share-ready" not in lines:
        return "agent ready, share unavailable"
    return "ready"


def cycle(tart, kit, phase, script, pressure, prior_stop=False, writer_seconds=150):
    require((kit / Path(script).name).is_file(), "guest entry missing from staged kit")
    # No bridge, NAT or host-only interface. The peer never forwards packets.
    link, peer = socket.socketpair(type=socket.SOCK_DGRAM)
    with link, peer:
        cmd = [tart, "run", "--no-graphics", "--no-clipboard", "--no-audio",
               "--net-fd", str(link.fileno()), "--dir", f"kit:{kit}:ro", NAME]
        capture = pressure and phase == "first"
        pipes = dict(stdout=sp.PIPE, stderr=sp.STDOUT) if capture else {}
        vm = sp.Popen(cmd, pass_fds=(link.fileno(),), **pipes)
        try:
            if capture:
                transcript = io.BytesIO()
                drain = threading.Thread(target=capture_output, args=(vm.stdout, transcript), daemon=True)
                drain.start()
            guest = [tart, "exec", NAME]
            start = report = time.monotonic()
            end = start + (420 if phase == "second" else 240)
            last = "unavailable"
            while time.monotonic() < end:
                require(vm.poll() is None, "Tart exited before the guest agent became ready")
                state = probe(guest, script)
                now = time.monotonic()
                if state != last or now >= report:
                    print(f"Guest {phase} +{now-start:.0f}s: {state}", flush=True)
                    report = now + 30
                last = state
                if state == "ready":
                    break
                time.sleep(2)
            else:
                raise SystemExit(f"guest {phase} readiness timeout: {last}")
            args = ["/bin/sh", script, phase]
            if pressure and phase == "second":
                require(prior_stop, "missing independent first boot evidence")
                args.append("guest-stop-confirmed")
            if capture:
                run_writer(guest + args, writer_seconds)
            else:
                sp.run(guest + args, timeout=150 if pressure else 70, check=True)
            if phase == "first":
                code = vm.wait(timeout=80)
                require(code == 0, "unclean Tart exit")
                if capture:
                    drain.join(timeout=5)
                    require(not drain.is_alive(), "Tart output unavailable")
                    transcript.seek(0)
                    require(confirmed_stop(code, transcript), "no independent guest stop marker")
                    print("PASS · guest-initiated stop confirmed by Tart", flush=True)
                print("PASS · Tart guest exited", flush=True)
                return capture
            else:
                require(vm.poll() is None, "unexpected reboot loop")
        finally:
            if vm.poll() is None:
                try:
                    sp.run([tart, "stop", NAME], timeout=15)
                except sp.TimeoutExpired:
                    pass
                if vm.poll() is None:
                    vm.terminate()
                    try:
                        vm.wait(timeout=10)
                    except sp.TimeoutExpired:
                        vm.kill()
                        vm.wait(timeout=5)


def release(binary, job):
    # Same format as "shasum -a 256 < file" for the two inputs in manage.sh.
    lines = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  -\n" for p in (binary, job))
    return hashlib.sha256(lines.encode("ascii")).hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pressure", action="store_true")
    parser.add_argument("--runaway", action="store_true",
                        help="targeted stops first, then the pressure acceptance")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--tart", type=Path)
    parser.add_argument("--template", type=Path)
    parser.add_argument("--scratch", type=Path)
    opts = parser.parse_args()
    opts.pressure = opts.pressure or opts.runaway
    entry = ROOT / "Tests" / ("runaway.sh" if opts.runaway else "pressure.sh" if opts.pressure else "guest.sh")
    script = f"{SHARE}/{entry.name}"
    files = [entry, ROOT / ".build/machost", ROOT / ".build/isolation"]
    if opts.runaway:
        files += [ROOT / "Tests/pressure.sh", ROOT / ".build/runaway"]
    if opts.pressure:
        files += [ROOT / "Tests/power.awk", ROOT / ".build/guardian", ROOT / "Service/local.machost.guardian.plist"]
    else:
        files += [ROOT / ".build/vm-guardian", ROOT / "Tests/job.plist"]
    require(all(p.is_file() for p in files), "build with make vm-kit")
    if opts.check:
        check_kit(files)
        if opts.pressure:
            print("release=" + release(files[-2], files[-1]))
        print("PASS · kit inventory only", script)
        return
    require(os.getuid() != 0 and all((opts.tart, opts.template, opts.scratch)), "missing user or paths")
    source, external = opts.template.resolve(strict=True), opts.scratch.resolve(strict=True)
    require(os.statvfs(source).f_flag & os.ST_RDONLY, "template must be read-only")
    require(external.is_mount() and external.parent == Path("/Volumes") and
            external.stat().st_dev not in (source.stat().st_dev, Path.home().stat().st_dev),
            "dedicated external scratch volume required")
    for item in ("config.json", "nvram.bin", "disk.img"):
        require((source / item).is_file() and not (source / item).is_symlink(), "invalid source")
    config = json.loads((source / "config.json").read_text())
    require(config["os"] == "darwin" and config["cpuCount"] <= 2 and
            config["memorySize"] <= 4 * 1024**3, "VM exceeds resource budget")
    size = (source / "disk.img").stat().st_size
    require(0 < size <= 60 * 10**9 and shutil.disk_usage(external).free > size + 30 * 10**9,
            "insufficient external space or oversized image")
    require(shutil.disk_usage(Path.home()).free > 45 * 10**9, "host space low")
    tart = str(opts.tart.resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix="mh-", dir="/private/tmp") as tmp, \
            tempfile.TemporaryDirectory(prefix="machost-", dir=external) as store:
        os.environ["TART_HOME"] = tmp
        vm = Path(tmp) / "vms" / NAME
        vm.mkdir(parents=True)
        kit = Path(tmp) / "kit"
        kit.mkdir()
        for item in files:
            shutil.copy(item, kit / item.name)
        # Check the exact bytes shared with the guest before allocating its disk.
        check_kit([kit / item.name for item in files])
        if opts.pressure:
            tested = release(kit / "guardian", kit / "local.machost.guardian.plist")
            print("Testing release=" + tested, flush=True)
        (kit / "acceptance").touch()
        for item in ("config.json", "nvram.bin"):
            shutil.copyfile(source / item, vm / item)
        disk = Path(store) / "disk.img"
        print("Copying disposable guest to external storage", flush=True)
        copy_guest(source / "disk.img", disk, size)
        require(disk.stat().st_size == size and not disk.samefile(source / "disk.img"), "copy failed")
        (vm / "disk.img").symlink_to(disk)
        prior_stop = False
        for phase in ("first", "second"):
            print("Guest boot:", phase, flush=True)
            prior_stop = cycle(tart, kit, phase, script, opts.pressure, prior_stop,
                               660 if opts.runaway else 150)
    if opts.pressure:
        print("Verified release=" + tested, flush=True)
    print("PASS · disposable guest drill complete")


def cleanup_on_term():
    # Allow normal finally blocks to stop the guest and remove this run's copy.
    def terminate(signum, frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)


if __name__ == "__main__":
    cleanup_on_term()
    main()
