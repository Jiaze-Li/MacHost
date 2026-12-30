# MacHost Core

MacHost monitors macOS resource pressure and reports file protection settings.
Build on Apple silicon with macOS 26, Xcode command line tools and make.
Install Homebrew coreutils if the system lacks /usr/bin/timeout.

    make test
    .build/machost status

Run the file protection suite with Python 3.11+ and the Codex CLI on PATH.
It creates temporary settings and exercises real macOS sandbox enforcement.
Use an ordinary terminal outside an existing sandbox.

    python3 -B data-guard/test_guard.py

## Local policy

No personal policy ships here. Keep data-guard/paths.json private. The
SpinLab adapter checks its local library settings against the protected
directories. The data and config arrays identify write-protected paths.
The remove and removeSettings arrays add deletion checks by path and
settings key. An optional worktreePrefix enables a narrow exception for
files below numbered worktrees. Omit it to disable that exception.

With a configured local policy, compare settings without changing them.

    ./data-guard/guard.py audit | .build/machost permissions diff

This comparison cannot prove runtime enforcement. Review client launch
flags and settings before use. The launcher relies on the outer sandbox
and can disable client prompts. The install and rollback commands modify
local settings. The removal hook only analyzes a subset of shell commands.

## Safety

Building and testing do not install the privileged service. The service
can shut down a machine under pressure. The VM pressure drills are for
disposable guests only. Do not run them on your workstation.
