#!/bin/sh
set -eu
# Always refuse direct execution from the build directory.
if .build/guardian; then exit 1; else test "$?" = 77; fi
if .build/guardian --force; then exit 1; else test "$?" = 77; fi
job=Service/local.machost.guardian.plist
/usr/bin/plutil -lint "$job"
test "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$job")" = local.machost.guardian
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$job")" = /private/var/db/machost/guardian
test "$(/usr/libexec/PlistBuddy -c 'Print :KeepAlive' "$job")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :RunAtLoad' "$job")" = true
# The default launchd policy throttles both the monitor and its time-critical disk query.
test "$(/usr/libexec/PlistBuddy -c 'Print :ProcessType' "$job")" = Interactive || {
    echo 'FAIL · Guardian sampling must not inherit default launchd throttling'; exit 1
}
inventory=$(/usr/bin/python3 -B Tests/tart.py --pressure --check)
printf '%s\n' "$inventory"
# A normal service build must also target the older guest.
for program in guardian isolation machost; do
    printf '%s\n' "$inventory" | grep -Fx "PASS · $program arm64 macOS 15.0" >/dev/null
done
if .build/machost clearance --force; then exit 1; else test "$?" = 64; fi
if /bin/sh Service/manage.sh install bad-signature; then exit 1; else test "$?" = 64; fi
printf '%s\n' "$inventory" | grep -F '/Volumes/My Shared Files/kit/pressure.sh' >/dev/null
printf '%s\n' "$inventory" | grep -Eq 'release=[0-9a-f]{64}'

check_power() {
    /usr/bin/awk -v prior=first -f Tests/power.awk >/dev/null
}
row='utc=10 boot=first tick=22 level=critical action=shutdown'
reading='free=14999999000 data=15500000000 apfs=14999999000'
sent="$row power=dispatched $reading"
ok="$row power=accepted $reading"
printf '%s\n' "$sent" "$ok" | check_power
if printf '%s\n' "$ok" | check_power; then echo "FAIL no launch"; exit 1; fi
if printf '%s\n' "$sent" | check_power; then echo "FAIL launch only"; exit 1; fi
if printf '%s\n' "$sent" "$ok" | sed 's/14999999000/15000000001/g' | check_power; then echo "FAIL high free"; exit 1; fi
if printf '%s\n' "$sent" "$ok" | sed 's/boot=first/boot=other/g' | check_power; then echo "FAIL wrong boot"; exit 1; fi
if printf '%s\n' "$sent" "$ok" | sed '2s/tick=22/tick=23/' | check_power; then echo "FAIL wrong sample"; exit 1; fi
if printf '%s\n' "$sent" "$ok" | sed 's/power=accepted/power=rejected/' | check_power; then echo "FAIL rejected"; exit 1; fi
# This alternative requires a verified first-cycle Tart exit and subsequent reboot.
after_stop() {
    /usr/bin/awk -v prior=first -v host_stop=1 -f Tests/power.awk
}
printf '%s\n' "$sent" | after_stop
refuse_after_stop() {
    if after_stop >/dev/null; then echo 'FAIL invalid evidence after stop'; exit 1; fi
}
printf '%s\n' "$ok" | refuse_after_stop
printf '%s\n' "$sent" "$ok" | sed '2s/power=accepted/power=rejected/' | refuse_after_stop
printf '%s\n' "$sent" "$ok" | sed '2s/tick=22/tick=23/' | refuse_after_stop
printf '%s\n' "$sent" | sed 's/14999999000/15000000001/g' | refuse_after_stop
printf '%s\n' "$sent" | sed 's/apfs=14999999000/apfs=12000000000/' | refuse_after_stop
printf '%s\n' "$sent" | sed 's/boot=first/boot=other/' | refuse_after_stop
printf '%s\n' "$sent" "$sent" | refuse_after_stop
