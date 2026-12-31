#!/bin/sh
set -eu
bin=.build/machost
result=$("$bin" replay 0:20000 60:19000 120:18000 180:17000 240:16000 300:15000)
test "$result" = 'SIMULATION
0 hold
60 stop
120 stop
180 stop
240 stop
300 shutdown'
if "$bin" replay 0:50000 0:1000; then exit 1; else test "$?" = 64; fi
if "$bin" gate heavy; then exit 1; else test "$?" = 75; fi
if "$bin" gate light 0; then exit 1; else test "$?" = 64; fi
if "$bin" gate light 9000000000000; then exit 1; else test "$?" = 75; fi
"$bin" status | grep 'APFS .*对象 .*swap .*内存压力' >/dev/null
printf '%s' '[{"entry":"old"}]' | "$bin" catalog | grep -F '未知 | 未知 | old | 未知 | 未知' >/dev/null
if "$bin" run light 9000000000000 3 -- /usr/bin/true; then exit 1; else test "$?" = 75; fi
# The test driver must never arm on a physical Mac or in an ordinary user session.
if .build/vm-guardian; then exit 1; else test "$?" = 77; fi
"$bin" protection | grep -E '^(stale|level=)' >/dev/null
# Generate without loading the job or sending a real notification.
job=$(mktemp)
trap 'rm "$job"' EXIT
/bin/sh Service/alerts.sh print > "$job"
plutil -lint "$job"
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$job")" = "$HOME/Applications/MacHost.app/Contents/MacOS/MacHost"
test "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:1' "$job")" = space-alerts
test "$(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$job")" = 60

fixture=$(mktemp -d)
trap 'rm -f "$job"; rm -rf "$fixture"' EXIT
# A signed viewer and scheduled checks use the same resource inventory.
mkdir -p "$fixture/skills/one"
echo "shared" > "$fixture/skills/one/SKILL.md"
ln -s one "$fixture/skills/two"
ln -s missing "$fixture/skills/stale"
printf '{"roots":{"client":"%s/skills"}}' "$fixture" > "$fixture/policy.json"
HOME="$fixture" "$bin" skill-catalog "$fixture/policy.json" > "$fixture/report.json"
/usr/bin/python3 -I -B -c 'import json,sys
r=json.load(open(sys.argv[1]))
assert r["definitions"]==2 and len(r["skills"])==2 and "dangling client/stale" in r["alerts"]' "$fixture/report.json"

# Repair requires physical destinations. macOS temporary paths may use /var.
fixture=$(cd "$fixture" && pwd -P)
mkdir -p "$fixture/repo/demo"
echo body > "$fixture/repo/demo/SKILL.md"
printf '{"roots":{"client":"%s/skills"},"sources":{"mine":"%s/repo"},"links":{"mine/demo":["client"]}}' "$fixture" "$fixture" > "$fixture/links.json"
"$bin" skill-links "$fixture/links.json"
test -L "$fixture/skills/demo"
test "$fixture/skills/demo" -ef "$fixture/repo/demo"
