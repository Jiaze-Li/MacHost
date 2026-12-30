#!/bin/sh
# Executed only through Tart Guest Agent in the disposable copy.
set -eu
case "$(/usr/sbin/sysctl -n hw.model)" in VirtualMac*) ;; *) exit 77 ;; esac
kit='/Volumes/My Shared Files/kit'
db=/private/var/db/machost
test -f "$kit/acceptance"
test "$(/usr/bin/id -u)" != 0
case "$1" in
  first)
    test ! -e "$db"
    "$kit/isolation"
    sudo -n /bin/mkdir "$db"
    sudo -n /usr/bin/install -o root -g wheel -m 755 "$kit/vm-guardian" "$db/guardian"
    sudo -n /usr/bin/install -o root -g wheel -m 644 "$kit/job.plist" "$db/job.plist"
    sudo -n /bin/launchctl bootstrap system "$db/job.plist"
    for i in $(seq 1 20); do test ! -f "$db/measured" || break; sleep 1; done
    test -f "$db/measured" || {
        echo '采样未通过'
        /bin/launchctl print system/local.machost.drill | grep -E 'state =|last exit code' || true
        /usr/sbin/diskutil apfs list -plist | grep -E '<key>Capacity' | head -8
        "$kit/machost" status | head -3
        exit 1
    }
    cat "$db/measured"
    test ! -e "$db/incident"
    sudo -n /usr/bin/touch "$db/drill"
    for i in $(seq 1 15); do test ! -f "$db/incident" || break; sleep 1; done
    test -f "$db/incident"
    echo 'PASS · stop / incident'
    ;;
  second)
    test -f "$db/incident" && test -f "$db/ordered" || exit 1
    prior=$(sudo -n /bin/cat "$db/incident")
    current=$(/usr/sbin/sysctl -n kern.bootsessionuuid)
    test -n "$prior" && test -n "$current" && test "$prior" != "$current" || exit 1
    sudo -n /bin/launchctl bootstrap system "$db/job.plist"
    sleep 12
    grep -q " hold $current\$" "$db/heartbeat"
    if "$kit/machost" run light 1 2 -- /usr/bin/true; then exit 1; else test "$?" = 75; fi
    echo 'PASS · reboot / hold'
    ;;
  *) exit 64 ;;
esac
