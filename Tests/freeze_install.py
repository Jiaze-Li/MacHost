"""Exercise the public program and launchd only on a disposable hosted Mac."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

if os.environ.get('FIXTURE_RUNNER') != 'github-hosted':
    raise SystemExit(77)

base = Path(tempfile.mkdtemp()).resolve()
tool = Path('/Library/ArchiveLock/archive-lock')
build = Path('.build/archive-lock').resolve()
archive = base / 'archive'
parent = base / 'parent'
frozen = parent / 'vault'
second = base / 'separate'
archive.mkdir()
parent.mkdir()
source = base / 'source'
record = base / 'manifest'
source.write_bytes(b'bytes')
record.write_bytes(b'version')


def run(*args, data=None, ok=True):
    result = subprocess.run(list(map(str, args)), input=data, capture_output=True, timeout=180)
    if (result.returncode == 0) != ok:
        print(result.stdout, result.stderr)
        subprocess.run(['sudo', 'tail', '/Library/ArchiveLock/freeze.log'], check=False)
        raise AssertionError((args, result.returncode))
    return result


def item(path, name):
    return dict(source=str(path), name=name, sha256=hashlib.sha256(path.read_bytes()).hexdigest())


def freeze(root, *items, ok=True):
    run(tool, 'freeze', root, data=json.dumps(items).encode(), ok=ok)


def register(path):
    run('sudo', build, 'register-freeze', path)
    for _ in range(100):
        if (tool.parent / 'freeze.sock').is_socket():
            # A second registration restarts the service. Wait until it accepts connections.
            import socket
            with socket.socket(socket.AF_UNIX) as client:
                try:
                    client.connect(str(tool.parent / 'freeze.sock'))
                    return
                except OSError:
                    pass
        time.sleep(0.1)
    raise AssertionError('no socket')


run('sudo', build, 'install', archive)
previous = (tool.parent / 'folders.json').read_bytes()
run('sudo', build, 'install-freeze')
installed = tool.stat().st_ino
run(tool, 'status')
run('sudo', build, 'register-freeze', archive / 'child', ok=False)
run('sudo', build, 'register-freeze', parent, ok=False)
register(frozen)
registry = tool.parent / 'frozen.json'
first = registry.read_bytes()
register(second)
both = json.loads(registry.read_bytes())
# The administrator can regenerate the public list without adopting an arbitrary existing directory.
for stale in (first, b'not-json', None):
    if stale is None:
        run('sudo', 'rm', registry)
    else:
        run('sudo', 'tee', registry, data=stale)
    run(tool, 'verify', second, ok=False)
    run('sudo', tool, 'register-freeze', second, ok=False)
    run('sudo', tool, 'recover-freeze', data=json.dumps([both[0], {**both[1], 'inode': 1}]).encode(), ok=False)
    run('sudo', tool, 'recover-freeze', data=json.dumps(both).encode())
    assert json.loads(registry.read_bytes()) == both
    run('sudo', tool, 'recover-freeze', data=first, ok=False)
    run(tool, 'verify', frozen)
    run(tool, 'verify', second)
run('sudo', tool, 'register-freeze', parent, ok=False)
assert (tool.parent / 'folders.json').read_bytes() == previous
assert tool.stat().st_ino == installed
run(tool, 'verify', frozen)
run(tool, 'verify', second)
run(tool, 'verify', parent, ok=False)

obj = item(source, 'obj-' + hashlib.sha256(source.read_bytes()).hexdigest())
snap = item(record, 'snap-20261231T123456123Z-' + hashlib.sha256(record.read_bytes()).hexdigest() + '.zlib')
file = frozen / obj['name']
last = frozen / snap['name']
run('touch', frozen / 'untrusted', ok=False)
run('mv', frozen, parent / 'renamed', ok=False)
freeze(parent, obj, ok=False)
freeze(frozen, {**obj, 'sha256': '0'*64}, snap, ok=False)
assert not file.exists() and not last.exists()
with source.open('r+b', buffering=0) as f:
    freeze(frozen, obj, snap)
    original = file.stat().st_ino
    freeze(frozen, obj, snap)
    f.write(b'xxxxx')
assert file.stat().st_ino == original and file.read_bytes() == b'bytes'
assert last.read_bytes() == b'version'
assert not list(second.iterdir())
assert file.stat().st_uid == last.stat().st_uid == 0
assert not os.access(file, os.W_OK) and not os.access(last, os.W_OK)
run('rm', file, ok=False)
run('mv', last, frozen / 'new', ok=False)
run('cp', source, file, ok=False)
freeze(frozen, item(source, file.name), item(record, 'later'), ok=False)
assert not (frozen / 'later').exists()
assert file.read_bytes() == b'bytes'
run('sudo', tool, 'unlock', file, ok=False)
run('sudo', tool, 'unlock', base, ok=False)
run('sudo', tool, 'uninstall', ok=False)
run('sudo', tool, 'lock', '--now')
run(tool, 'verify', frozen)
run('sudo', 'chmod', '0644', last)
run(tool, 'verify', frozen, ok=False)
run('sudo', 'chmod', '0444', last)
run(tool, 'verify', frozen)

# The parent moved and the caller provided a substitute. Neither is accepted as the registered root.
moved = base / 'moved'
parent.rename(moved)
frozen.mkdir(parents=True)
run(tool, 'verify', frozen, ok=False)
freeze(frozen, snap, ok=False)
run(tool, 'verify', moved / frozen.name, ok=False)
assert not list(frozen.iterdir())
# A moved root must not stop the old daily task or expose its contents to that task.
new = archive / 'new'
new.write_bytes(b'pending')
run('sudo', tool, 'lock', '--now')
assert new.stat().st_uid == 0
custom = base / 'custom.json'
custom.write_text(json.dumps([str(moved / frozen.name)]))
run('sudo', tool, 'lock', '--now', '--list', custom, ok=False)
run('sudo', tool, 'unlock', moved / frozen.name, ok=False)
assert not os.access(moved / frozen.name, os.W_OK)
assert (moved / frozen.name / file.name).read_bytes() == b'bytes'
run(tool, 'verify', second)
freeze(second, *[item(source, 'entry-%05d' % i) for i in range(10000)], snap)
assert len(list(second.iterdir())) == 10001
run(tool, 'verify', second)
print('verified launchd, two independent roots, existing archives, 10001-file batch and replacement refusal')
