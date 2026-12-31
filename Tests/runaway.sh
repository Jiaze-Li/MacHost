#!/bin/sh
# Run via Tart Guest Agent only. The installed service sees ordinary programs and gets no hint from this script.
set -eu
case "$(/usr/sbin/sysctl -n hw.model)" in VirtualMac*) ;; *) exit 77 ;; esac
test "$(/usr/bin/id -u)" != 0
kit='/Volumes/My Shared Files/kit'
test -f "$kit/acceptance"
cd /
db=/private/var/db/machost
job=/Library/LaunchDaemons/local.machost.guardian.plist

events() {
    set -- "$db/events"
    if test -f "$db/events.previous"; then set -- "$db/events.previous" "$@"; fi
    sudo -n /bin/cat "$@"
}
fail() {
    echo "FAIL · $1"
    events | tail -n 40
    exit 1
}

if test "$1" = second; then
    test "${2:-}" = guest-stop-confirmed || exit 1
    # Whatever the stage, only the three runaways may ever have been signalled.
    events | sed -nE 's/.* stop=(term|kill|refused|alive|waiting) pid=([0-9]+).*/\2/p' | sort -u > /private/var/tmp/machost-seen
    sort -u "$db/expected" > /private/var/tmp/machost-expected
    test "$(wc -l < /private/var/tmp/machost-expected)" -eq 3 || fail 'incomplete first phase'
    diff /private/var/tmp/machost-expected /private/var/tmp/machost-seen || fail 'unexpected signal in the previous boot'
    echo 'PASS · no process stopped while the writer could not be identified, shutdown took over'
    exec /bin/sh "$kit/pressure.sh" "$@"
fi
test "$1" = first || exit 64

test ! -e "$db" && test ! -e "$job" || exit 77
sudo -n "$kit/runaway" identity
work=$(mktemp -d /private/var/tmp/machost-runaway.XXXXXXXX)
test "$(stat -f %d "$work")" = "$(stat -f %d /System/Volumes/Data)"
test "$(stat -f %d "$work")" != "$(stat -f %d "$kit")"
cp "$kit/runaway" "$work/runaway"
available() { /bin/df -k "$work" | /usr/bin/awk 'NR==2 {print $4}'; }
start=$(available)
test "$start" -ge 15820313 && test "$start" -lt 17578125 || { echo "outside 16.2–18 GB guard: $start KiB"; exit 78; }
echo "initial free KiB: $start"

# Normal neighbours for the whole drill: one rewrites a file faster than most runaways write, one keeps a small log.
mkdir "$work/normal"
"$work/runaway" overwrite "$work/normal" 30 & busy=$!
"$work/runaway" append "$work/normal" 0.2 & log=$!
neighbours() { kill -0 "$busy" 2>/dev/null && kill -0 "$log" 2>/dev/null || fail 'a normal process was stopped'; }
sleep 2

sudo -n /bin/mkdir "$db"
sudo -n /usr/bin/install -o root -g wheel -m 755 "$kit/guardian" "$db/guardian"
sudo -n /usr/bin/install -o root -g wheel -m 644 "$kit/local.machost.guardian.plist" "$job"
sudo -n /bin/launchctl bootstrap system "$job"
for i in $(seq 1 25); do
    "$kit/machost" protection | grep -Eq 'level=restricted .*action=stop .*locked=true' && break
    sleep 1
done
"$kit/machost" protection | grep -Eq 'level=restricted .*action=stop .*locked=true' || fail 'service not ready'
sleep 15
neighbours
if events | grep -q ' stop='; then fail 'a signal without any runaway'; fi
echo 'PASS · low but stable space with busy neighbours: nothing stopped'

# mode, MB/s, seconds allowed, extra argument
scenario() {
    folder="$work/$1-$2"
    mkdir "$folder"
    before=$(available)
    "$work/runaway" "$1" "$folder" "$2" ${4:+"$4"} & bad=$!
    began=$(date +%s)
    while kill -0 "$bad" 2>/dev/null; do
        test $(($(date +%s) - began)) -lt "$3" || fail "$1 at $2 MB/s was not stopped"
        sleep 1
    done
    took=$(($(date +%s) - began))
    code=0; wait "$bad" || code=$?
    at=$(available)
    neighbours
    echo "$bad" | sudo -n /usr/bin/tee -a "$db/expected" >/dev/null
    if test "${4:-}" = stubborn; then
        test "$code" = 137 || fail "stubborn writer ended with $code"
        events | grep -q " stop=kill pid=$bad" || fail 'missing forced stop'
    else
        test "$code" = 143 || fail "writer ended with $code"
    fi
    sleep 14
    after=$(available)
    neighbours
    events | grep -E " stop=[a-z]+ pid=$bad" || fail 'missing record'
    events | grep -Eq " stop=exited pid=$bad" || fail 'exit not verified'
    events | grep -Eq " stop=review pid=$bad .*falling=false" || fail 'host recovery not verified'
    test $((at - after)) -lt 20000 || fail "space kept falling: $at -> $after KiB"
    # Guardian never removes files. Everything the writer made is still there.
    test "$(/usr/bin/du -sk "$folder" | /usr/bin/awk '{print $1}')" -gt 60000 || fail 'files are missing'
    echo "PASS · $1 $2 MB/s ${4:-} stopped after ${took}s, free KiB $before -> $at, 14s later $after"
}

scenario small 40 90
scenario append 60 90 stubborn

# The incident's own pace. Fill down with short-lived writers first: they must not be blamed for anything.
mkdir "$work/ballast"
for i in $(seq 1 60); do
    test "$(available)" -ge 15185547 || break
    /bin/dd if=/dev/urandom of="$work/ballast/$i" bs=1m count=32 2>/dev/null
done
sleep 12
echo "ballast free KiB: $(available)"
scenario small 5 170

# No single process can be blamed here. Nothing may be stopped and shutdown must still arrive.
sudo -n /usr/bin/touch "$db/pressure-started"
echo "PASS · targeted stops complete, starting the unattributable writer"
for i in $(seq 1 40); do
    free=$(available)
    test "$free" -ge 14355469 || break
    neighbours
    /bin/dd if=/dev/urandom of="$work/ballast/last-$i" bs=1m count=32 2>/dev/null
    echo "written MiB=$((i*32)) free-before KiB=$free"
    sleep 1
done
