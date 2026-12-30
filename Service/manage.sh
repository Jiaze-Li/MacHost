#!/bin/sh
# Interactive administrator workflow. Never run this script as root.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
unset PERL5LIB PERL5OPT DYLD_LIBRARY_PATH DYLD_INSERT_LIBRARIES
case "${1:-}" in
    install|resume|recover) test "$#" = 2 || exit 64 ;;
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
    check|install)
        /usr/bin/codesign --verify --strict .build/guardian
        /usr/bin/plutil -lint Service/$label.plist
        hash=$(digest .build/guardian Service/$label.plist)
        echo "guardian + plist SHA256 $hash"
        if test "$1" = check; then exec .build/machost clearance; fi
        test ! -e "$db" && test ! -L "$db" && test ! -e "$job" && test ! -L "$job" || exit 73
        ;;
    pause|recover|resume)
        test -d "$db" && test ! -L "$db" && test "$(stat -f %u "$db")" = 0 || exit 77
        hash=$(digest "$db/guardian" "$job")
        ;;
esac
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
if test "$1" != install; then
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then echo 'Pause first.' >&2; exit 75; fi
fi
test ! -e "$HOME/.machost-busy" || { echo 'Unverified work remains.' >&2; exit 75; }
.build/machost clearance
case "$1" in
    install)
        sudo /bin/mkdir -m 755 "$db"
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
for i in $(seq 1 20); do
    if .build/machost protection | grep -q 'level=normal .*action=allow .*locked=false'; then
        .build/machost protection
        exit 0
    fi
    sleep 1
done
echo 'Service loaded but no healthy heartbeat. Inspect before running work.' >&2
.build/machost protection
exit 75
