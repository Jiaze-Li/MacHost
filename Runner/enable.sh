#!/bin/sh
# Explicitly run by the owner in a regular interactive session. No sudo.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
unset PERL5LIB PERL5OPT
test -t 0 && test -t 1 || exit 77
test "$(id -u)" != 0 || exit 64
base="$HOME/Library/Application Support/MacHost"
home="$base/Tart"
other="$base/TartBuilds"
if test "${1:-}" = --rolling; then
    shift
    home="$base/TartBuilds"
    other="$base/Tart"
fi
test "$#" = 1 || exit 64
test ! -e "$other/ready" || { echo "Another Tart profile is active"; exit 75; }
umask 077
label=local.machost.tart-pressure
agents="$HOME/Library/LaunchAgents"
job="$agents/$label.plist"
test -d "$agents" && test ! -L "$agents" || exit 73
test ! -e "$job" && test ! -L "$job" || { echo "Already present. Nothing overwritten."; exit 73; }
test ! -e "$home/inbox/request" && test ! -L "$home/inbox/request" || exit 75
test ! -e "$home/ready" || exit 75
tmp=$(mktemp "$agents/.machost.XXXXXXXX")
trap 'rm -f "$tmp"' EXIT
cat "$home/$label.plist" > "$tmp"
test "$(shasum -a 256 < "$tmp" | awk '{print $1}')" = "$1" || { echo 'Profile mismatch'; exit 78; }
plutil -lint "$tmp"
ln "$tmp" "$job"
launchctl bootstrap "gui/$(id -u)" "$job"
for i in $(seq 1 25); do
    if test -f "$home/ready"; then
        echo 'MacHost Tart ready. No pressure test started by installation.'
        exit 0
    fi
    sleep 1
done
echo 'No readiness record. Inspect the user job before submitting work.'
exit 75
