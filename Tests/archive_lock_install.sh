#!/bin/sh
# Real installation with its launchd jobs. Only for a disposable hosted runner.
set -eu
test "${FIXTURE_RUNNER:-}" = github-hosted || { echo "只能在一次性的托管机器上运行"; exit 77; }
base=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$base/archive/PN1"
echo raw > "$base/archive/PN1/a.dat"
tool=/Library/ArchiveLock/archive-lock
no() { if "$@" 2>/dev/null; then echo "不该成功：$*"; exit 1; fi; }

no sudo .build/archive-lock install "$HOME"
sudo .build/archive-lock install "$base/archive"
"$tool" status
for path in /Library/ArchiveLock "$tool" /Library/ArchiveLock/folders.json /Library/LaunchDaemons/local.archive-lock.plist; do
    test "$(stat -f %Su "$path")" = root
    test ! -w "$path"
done
sudo launchctl print system/local.archive-lock >/dev/null
no rm -f "$base/archive/PN1/a.dat"

# The daily job itself, started by launchd as root.
sudo "$tool" unlock "$base/archive/PN1/a.dat"
echo edited > "$base/archive/PN1/a.dat"
sudo rm -f /Library/ArchiveLock/lock.log
sudo launchctl kickstart -k system/local.archive-lock
sleep 5
cat /Library/ArchiveLock/lock.log
grep -q 'a.dat' /Library/ArchiveLock/lock.log

sudo "$tool" uninstall
for path in /Library/ArchiveLock /Library/LaunchDaemons/local.archive-lock.plist; do
    test ! -e "$path"
done
no sudo launchctl print system/local.archive-lock >/dev/null
test -z "$(find "$base" ! -user "$(id -un)")"
rm -r "$base"
echo 通过
