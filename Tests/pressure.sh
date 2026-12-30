#!/bin/sh
# Run via Tart Guest Agent only. No test offsets, fabricated free space or host writes.
set -eu
case "$(/usr/sbin/sysctl -n hw.model)" in VirtualMac*) ;; *) exit 77 ;; esac
test "$(/usr/bin/id -u)" != 0
kit='/Volumes/My Shared Files/kit'
test -f "$kit/acceptance"
db=/private/var/db/machost
job=/Library/LaunchDaemons/local.machost.guardian.plist
bin="$kit/machost"

check_job() {
    job_status=$(/bin/launchctl print system/local.machost.guardian)
    printf '%s\n' "$job_status" | grep -F "program = $db/guardian"
    printf '%s\n' "$job_status" | grep -F 'state = running'
    printf '%s\n' "$job_status" | grep -E 'pid = [1-9][0-9]*'
}
case "$1" in
  first)
    test ! -e "$db" && test ! -e "$job" || exit 77
    "$kit/isolation"
    # Decimal GB. The copy has a dedicated 50 GB disk, never the host's shared folder.
    scratch=$(mktemp -d /private/var/tmp/machost-pressure.XXXXXXXX)
    test "$(stat -f %d "$scratch")" = "$(stat -f %d /System/Volumes/Data)"
    test "$(stat -f %d "$scratch")" != "$(stat -f %d "$kit")"
    available() { /bin/df -k "$scratch" | /usr/bin/awk 'NR==2 {print $4}'; }
    start=$(available)
    test "$start" -ge 14648438 && test "$start" -lt 17578125 || { echo "outside 15–18 GB guard: $start KiB"; exit 78; }
    echo "initial free KiB: $start"
    sudo -n /bin/mkdir "$db"
    sudo -n /usr/bin/install -o root -g wheel -m 755 "$kit/guardian" "$db/guardian"
    sudo -n /usr/bin/install -o root -g wheel -m 644 "$kit/local.machost.guardian.plist" "$job"
    sudo -n /bin/launchctl bootstrap system "$job"
    for i in $(seq 1 25); do
        "$bin" protection | grep -Eq 'level=restricted .*action=stop .*locked=true' && break
        sleep 1
    done
    check_job
    "$bin" protection
    "$bin" protection | grep -Eq 'level=restricted .*action=stop .*locked=true'
    # Same unprivileged account as the alert reader. No sudo or private events.
    for i in $(seq 1 10); do
        test -s "$db/minutes" && break
        sleep 1
    done
    test "$(/usr/bin/stat -f '%u:%Lp' "$db/minutes")" = 0:644
    grep -Eq '^[0-9]+,[0-9]+$' "$db/minutes"
    echo 'PASS · user can read root-owned APFS minute history'
    echo 'PASS · service stopped admission before pressure'
    # Independent, bounded writer. Stop below 14.7 GB or after at most 3.5 GiB.
    for i in $(seq 1 56); do
        free=$(available)
        test "$free" -ge 14355469 || break
        /bin/dd if=/dev/urandom of="$scratch/block-$i" bs=1m count=64 2>/dev/null
        if test "$i" -eq 1; then sudo -n /usr/bin/touch "$db/pressure-started"; fi
        echo "written MiB=$((i*64)) free-before KiB=$free"
        sleep 1
    done
    ;;
  second)
    test "${2:-}" = guest-stop-confirmed || exit 1
    test -f "$db/pressure-started" && test -f "$db/incident" || exit 1
    prior=$(sudo -n /bin/cat "$db/incident")
    current=$(/usr/sbin/sysctl -n kern.bootsessionuuid)
    test -n "$prior" && test -n "$current" && test "$prior" != "$current" || exit 1
    # Deliberately no bootstrap: launchd must have loaded the installed job itself.
    for i in $(seq 1 25); do
        "$bin" protection | grep -Eq 'action=hold .*mode=recovery locked=true' && break
        sleep 1
    done
    check_job
    "$bin" protection
    set -- "$db/events"
    if test -f "$db/events.previous"; then set -- "$db/events.previous" "$@"; fi
    verdict=0
    if ! records=$(sudo -n /bin/cat "$@") ||
       ! printf '%s\n' "$records" | /usr/bin/awk -v prior="$prior" -v host_stop=1 -f "$kit/power.awk"; then
        echo 'FAIL · missing or inconsistent prior shutdown evidence'
        verdict=1
    fi
    sleep 16
    "$bin" protection
    "$bin" protection | grep -Eq 'action=hold .*mode=recovery locked=true'
    if "$bin" run light 1 2 -- /usr/bin/true; then exit 1; else test "$?" = 75; fi
    echo 'PASS · recovery lock and new work rejected'
    test "$verdict" = 0 || exit 1
    echo 'PASS · physical free-space sample / guest shutdown / launchd recovery'
    ;;
  *) exit 64 ;;
esac
