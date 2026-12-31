#!/bin/sh
# Interactive administrator workflow. Never run this script as root.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
unset PERL5LIB PERL5OPT DYLD_LIBRARY_PATH DYLD_INSERT_LIBRARIES
case "${1:-}" in
    install|update|resume|recover|uninstall) test "$#" = 2 || exit 64 ;;
    pause|check) test "$#" = 1 || exit 64 ;;
    *) exit 64 ;;
esac
case "${2:-}" in
    *[!0-9a-f]*) exit 64 ;;
esac
if test "$#" = 2; then test "${#2}" = 64 || exit 64; fi
test "$(id -u)" != 0 || exit 77
cd "$(dirname "$0")/.."
db=/private/var/db/machost
label=local.machost.guardian
job=/Library/LaunchDaemons/$label.plist
digest() {
    test -f "$1" && test ! -L "$1" && test -f "$2" && test ! -L "$2" || return 1
    a=$(/usr/bin/shasum -a 256 < "$1") || return 1
    b=$(/usr/bin/shasum -a 256 < "$2") || return 1
    printf '%s\n%s\n' "$a" "$b" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
case "$1" in
    check|install|update)
        /usr/bin/codesign --verify --strict .build/guardian
        /usr/bin/plutil -lint Service/$label.plist
        hash=$(digest .build/guardian Service/$label.plist)
        echo "guardian + plist SHA256 $hash"
        if test "$1" = check; then exec .build/machost clearance; fi
        if test "$1" = install; then
            for file in "$job" "$db/guardian" "$db/job.plist" "$db/guardian.old" "$db/guardian.next" "$db/incident"; do
                test ! -e "$file" && test ! -L "$file" || exit 73
            done
            test ! -L "$db" || exit 73
            if test -e "$db"; then
                test -d "$db" && test "$(stat -f %u "$db")" = 0 && test "$(stat -f %Lp "$db")" = 755 || exit 77
            fi
        else
            test -d "$db" && test ! -L "$db" && test "$(stat -f %u "$db")" = 0 || exit 77
            /usr/bin/cmp -s "Service/$label.plist" "$job" || { echo 'The job file differs. update replaces only the program.' >&2; exit 78; }
        fi
        ;;
    pause|recover|resume|uninstall)
        test -d "$db" && test ! -L "$db" && test "$(stat -f %u "$db")" = 0 || exit 77
        hash=$(digest "$db/guardian" "$job")
        ;;
esac
# A heartbeat written after the given second, and a healthy protection report.
# The guardian writes at least every 5 seconds or so; 20 tries cover several writes.
healthy() {
    for i in $(seq 1 20); do
        if test "$(stat -f %m "$db/heartbeat" 2>/dev/null || echo 0)" -gt "$1" &&
            .build/machost protection | grep -q 'level=normal .*action=allow .*locked=false'; then return 0; fi
        sleep 1
    done
    return 1
}
restart() { sudo /bin/launchctl kickstart -k "system/$label"; }
# While guardian.old exists, the program beside it is unproven. Put the old one back and leave no other file.
undo() {
    trap - EXIT
    trap '' HUP INT TERM
    if test -e "$db/guardian.old"; then
        # Renaming between two links to one file keeps both, so the second name goes separately.
        if sudo /bin/mv -f "$db/guardian.old" "$db/guardian"; then sudo /bin/rm -f "$db/guardian.old" || true
        else echo 'Could not put the old version back. Run update again.' >&2; fi
        restart || echo 'Could not restart the old version.' >&2
    fi
    sudo /bin/rm -f "$db/guardian.next" || true
}
test -t 0 || exit 77
if test "$1" = pause; then
    sudo /bin/launchctl disable "system/$label"
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
        sudo /bin/launchctl bootout "system/$label"
    fi
    echo 'Paused. No automatic protection until resumed.'
    exit 0
fi
test "$hash" = "$2" || { echo 'Release digest mismatch.' >&2; exit 78; }
if test "$1" = update; then
    /bin/launchctl print "system/$label" >/dev/null 2>&1 || { echo 'Resume first.' >&2; exit 75; }
elif test "$1" != install; then
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then echo 'Pause first.' >&2; exit 75; fi
fi
test ! -e "$HOME/.machost-busy" || { echo 'Unverified work remains.' >&2; exit 75; }
if test "$1" = uninstall; then
    test "$job" -ef "$db/job.plist" && test ! -L "$db/job.plist" || exit 78
    for file in "$db/incident" "$db/guardian.old" "$db/guardian.next"; do
        test ! -e "$file" && test ! -L "$file" || exit 75
    done
    sudo /bin/rm "$job" "$db/job.plist" "$db/guardian"
    exit 0
fi
if test "$1" = update; then
    # With only guardian.next left, the installed program was never touched and undo just removes that file.
    if test -e "$db/guardian.old" || test -e "$db/guardian.next"; then echo 'Clearing an interrupted update.'; undo; fi
    test ! -e "$db/guardian.old" || exit 75
    if test "$(digest "$db/guardian" "$job")" = "$2"; then echo 'This version is already installed.'; exit 0; fi
    test ! -e "$db/incident" && test ! -L "$db/incident" || exit 75
    .build/machost clearance
    trap undo EXIT
    trap 'exit 130' HUP INT TERM
    sudo /usr/bin/install -o root -g wheel -m 755 .build/guardian "$db/guardian.next"
    test "$(digest "$db/guardian.next" "$job")" = "$2" || exit 78
    sudo /bin/ln "$db/guardian" "$db/guardian.old"
    sudo /bin/mv -f "$db/guardian.next" "$db/guardian"
    restart
    if healthy "$(date +%s)"; then
        sudo /bin/rm -f "$db/guardian.old"
        trap - EXIT
        echo 'Updated. The old version was removed.'
        exit 0
    fi
    undo
    echo 'The new version was not healthy. The old version is back.' >&2
    if ! healthy "$(date +%s)"; then echo 'The old version is not healthy either. Inspect before running work.' >&2; fi
    .build/machost protection
    exit 75
fi
.build/machost clearance
case "$1" in
    install)
        test -d "$db" || sudo /bin/mkdir -m 755 "$db"
        sudo /usr/bin/install -o root -g wheel -m 755 .build/guardian "$db/guardian"
        sudo /usr/bin/install -o root -g wheel -m 644 "Service/$label.plist" "$db/job.plist"
        test "$(digest "$db/guardian" "$db/job.plist")" = "$2" || exit 78
        sudo /bin/ln "$db/job.plist" "$job"
        ;;
    recover)
        test -f "$db/incident" && test ! -L "$db/incident" || exit 75
        sudo /bin/mv -n "$db/incident" "$db/incident.$(/usr/bin/uuidgen)"
        ;;
esac
test ! -e "$db/incident" && test ! -L "$db/incident" || exit 75
test "$(digest "$db/guardian" "$job")" = "$2" || exit 78
sudo /bin/launchctl enable "system/$label"
sudo /bin/launchctl bootstrap system "$job"
if healthy 0; then
    .build/machost protection
    exit 0
fi
echo 'Service loaded but no healthy heartbeat. Inspect before running work.' >&2
.build/machost protection
exit 75
