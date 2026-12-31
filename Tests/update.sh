#!/bin/sh
# Runs a copy of manage.sh with every system path moved into a temporary folder. Never uses sudo.
set -eu
if test "$#" = 0; then
    # Three independent parts, each with its own folder.
    /bin/sh "$0" cases & a=$!
    /bin/sh "$0" HUP & b=$!
    /bin/sh "$0" KILL & c=$!
    bad=0; for part in $a $b $c; do wait "$part" || bad=1; done
    exit "$bad"
fi
top=$(mktemp -d "${TMPDIR:-/tmp}/machost-update.XXXXXX")
trap 'rm -rf "$top"' EXIT
trap 'exit 1' INT TERM HUP
db=$top/db job=$top/daemons/local.machost.guardian.plist
mkdir -p "$top/Service" "$top/.build" "$top/bin" "$top/daemons" "$top/home"
cp Service/local.machost.guardian.plist "$top/Service/"
sed -e "s#^PATH=.*#PATH=$top/bin:/usr/bin:/bin#" -e "s#/private/var/db/machost#$db#" -e "s#/Library/LaunchDaemons#$top/daemons#" \
    -e "s#/bin/launchctl#$top/bin/launchctl#g" -e 's#-o root -g wheel ##g' -e 's#"$(stat -f %u "$db")" = 0#0 = 0#' \
    -e 's#^test -t 0 .*#:#' -e 's#sleep 1$#:#' -e 's#seq 1 20#seq 1 2#' -e 's#/usr/bin/codesign --verify#/usr/bin/true#' Service/manage.sh > "$top/Service/manage.sh"
if grep -nE '/private/var|/Library/LaunchDaemons|[^n]/launchctl' "$top/Service/manage.sh"; then echo 'FAIL system path left'; exit 1; fi

# Fakes. launchctl starts whatever is installed; "stop=N" ends the script like a lost terminal before sudo call N.
cat > "$top/bin/sudo" <<'F'
#!/bin/sh
n=$(($(cat "$TOP/calls") + 1)); echo "$n" > "$TOP/calls"
if test -e "$TOP/stuck" && test "$2 $3" = "-f $TOP/db/guardian.old" && test "$1" = /bin/mv; then exit 1; fi
if test "$n" = "$(cat "$TOP/stop")"; then kill -"$(cat "$TOP/signal")" "$PPID"; sleep 0.1; exit 1; fi
exec "$@"
F
cat > "$top/bin/launchctl" <<'F'
#!/bin/sh
case "$1" in
    print) test -e "$TOP/loaded" ;;
    kickstart) cp "$TOP/db/guardian" "$TOP/running"
        if ! grep -q silent "$TOP/running"; then touch -t 203001010000 "$TOP/db/heartbeat"; fi ;;
    *) echo "$*" >> "$TOP/unexpected" ;;
esac
F
cat > "$top/.build/machost" <<'F'
#!/bin/sh
if test "$1" = clearance; then test ! -e "$TOP/unclear" || exit 75; exit 0; fi
if grep -q broken "$TOP/running"; then echo 'level=unknown action=hold mode=stale locked=false'
else echo 'level=normal age=1 action=allow mode=live locked=false'; fi
F
chmod +x "$top/bin/sudo" "$top/bin/launchctl" "$top/.build/machost"
export TOP="$top" HOME="$top/home"

reset() {  # reset <new program>
    rm -rf "$db" "$job" "$top/unexpected" "$top/unclear" "$top/stuck" "$HOME/.machost-busy"; mkdir "$db"
    echo old > "$db/guardian"; cp "$db/guardian" "$top/running"; echo "$1" > "$top/.build/guardian"
    cp Service/local.machost.guardian.plist "$db/job.plist"; ln "$db/job.plist" "$job"
    touch -t 202601010000 "$db/heartbeat"; touch "$top/loaded"
    echo 0 > "$top/calls"; echo 0 > "$top/stop"; echo KILL > "$top/signal"
    a=$(shasum -a 256 < "$top/.build/guardian"); b=$(shasum -a 256 < "$top/Service/local.machost.guardian.plist")
    hash=$(printf '%s\n%s\n' "$a" "$b" | shasum -a 256 | awk '{print $1}')
}
update() { { /bin/sh "$top/Service/manage.sh" update "$hash" > "$top/out" 2>&1; } 2>/dev/null; }
expect() {  # expect <installed and running program> <case>: and no other file in the folder
    test "$(cat "$db/guardian")" = "$1" && test "$(cat "$top/running")" = "$1" || { echo "FAIL $2: program"; cat "$top/out"; exit 1; }
    test "$(ls "$db" | tr '\n' ' ')" = 'guardian heartbeat job.plist ' || { echo "FAIL $2: files"; ls "$db"; cat "$top/out"; exit 1; }
    test ! -e "$top/unexpected" || { echo "FAIL $2: launchctl"; cat "$top/unexpected"; exit 1; }
}
refuse() { if update; then echo "FAIL $1: accepted"; exit 1; fi; expect old "$1"; }

reset new; update; expect new success
calls=$(cat "$top/calls")
if test "$1" = cases; then
reset old
if /bin/sh "$top/Service/manage.sh" uninstall "$hash"; then echo "FAIL removed running guardian"; exit 1; fi
rm "$top/loaded"
echo audit > "$db/events"
/bin/sh "$top/Service/manage.sh" uninstall "$hash" || { echo "FAIL uninstall paused guardian"; exit 1; }
test ! -e "$job" && test ! -e "$db/job.plist" && test ! -e "$db/guardian" && test "$(cat "$db/events")" = audit || exit 1
reset new; update
update; expect new 'already installed'
test "$(cat "$top/calls")" = "$calls" || { echo 'FAIL repeated update changed something'; exit 1; }
reset broken; refuse 'unhealthy version goes back'
reset silent; refuse 'old heartbeat is not proof of the new version'
reset new; hash=$(printf '%064d' 0); refuse 'wrong digest'
reset new; touch "$top/unclear"; refuse 'no clearance'
reset new; touch "$HOME/.machost-busy"; refuse 'unverified work'
reset new; rm "$top/loaded"; refuse 'service not loaded'
reset new; cp "$db/job.plist" "$job.x"; echo '<!-- -->' >> "$job.x"; mv "$job.x" "$job"; refuse 'different job file'
# The old version must survive when it cannot be put back, and the next run finishes the job.
reset broken; touch "$top/stuck"
if update; then echo 'FAIL stuck return accepted'; exit 1; fi
test "$(cat "$db/guardian.old")" = old || { echo 'FAIL old version lost'; exit 1; }
if update; then echo 'FAIL an unproven version was reported as installed'; exit 1; fi
test "$(cat "$db/guardian.old")" = old || { echo 'FAIL old version lost on the next run'; exit 1; }
rm "$top/stuck"; refuse 'next run after a stuck return'
echo 'PASS update: success, refusals and return to the old version leave no extra file'
else
    # Lost at every step: a signal cleans up at once, a kill is cleaned up by the next run.
    signal=$1 n=1
    while test "$n" -le "$calls"; do
        reset new; echo "$n" > "$top/stop"; echo "$signal" > "$top/signal"
        if update; then echo "FAIL $signal $n: not interrupted"; exit 1; fi
        echo 0 > "$top/stop"
        if test "$signal" = HUP; then expect "$(cat "$db/guardian")" "HUP at step $n"; fi
        update || { echo "FAIL next run after $signal $n"; cat "$top/out"; exit 1; }
        expect new "next run after $signal at step $n"
        n=$((n + 1))
    done
    test "$calls" -ge 5 || { echo 'FAIL too few steps'; exit 1; }
    echo "PASS update: $signal at each of $calls steps leaves no extra file"
fi
