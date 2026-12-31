#!/bin/sh
# Check the packaged entry points. Never start or change a job.
set -eu
bin=.build/machost
dir=$(mktemp -d)
trap 'rm -r "$dir"' EXIT
for name in automation development migration; do
    "$bin" "$name" > "$dir/$name" || { echo "FAIL missing $name"; exit 1; }
    /usr/bin/python3 -I -B -c 'import sys,json
d=json.load(open(sys.argv[1]))
assert isinstance(d["rows"],list) and isinstance(d["warnings"],list)
assert all("detail" in r for r in d["rows"])' "$dir/$name"
done
"$bin" migration-check "$dir/migration" > "$dir/diff"
/usr/bin/python3 -I -B -c 'import sys,json
d=json.load(open(sys.argv[1]))
assert any(r["state"]=="待核实" for r in d["rows"])
assert not any("token" in r for r in d["rows"])' "$dir/diff"
if "$bin" migration-check "$dir/diff"; then exit 1; fi
