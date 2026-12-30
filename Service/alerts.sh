#!/bin/sh
# User-domain job only. Explicit cutover, never called by the build.
set -eu
label=local.machost.space-alerts
job="$HOME/Library/LaunchAgents/$label.plist"
bin="$HOME/Applications/MacHost.app/Contents/MacOS/MacHost"
render() {
    /usr/bin/python3 -I -B - "$label" "$bin" <<'PY'
import plistlib, sys
plistlib.dump(dict(Label=sys.argv[1], ProgramArguments=[sys.argv[2], "space-alerts"],
                   StartInterval=60, RunAtLoad=True, ProcessType="Background"), sys.stdout.buffer)
PY
}
case "${1:-}" in
    print) render ;;
    install)
        test "$(id -u)" != 0 && test -x "$bin" || exit 77
        test ! -e "$job" && test ! -L "$job" || exit 73
        /usr/bin/codesign --verify --strict "$HOME/Applications/MacHost.app"
        (umask 077; set -C; render > "$job")
        /bin/launchctl bootstrap "gui/$(id -u)" "$job"
        ;;
    *) exit 64 ;;
esac
