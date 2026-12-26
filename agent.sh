#!/bin/zsh
# Install or remove the per-user launchd agent for ds4-bt serve.
set -e
here=${0:A:h}
label=local.dualshock-bt
uid=$(id -u)
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
log="$HOME/Library/Logs/dualshock-bt.log"

case "$1" in
    on)
        [ -x "$here/ds4-bt" ] || {
            echo "Build first: make"
            exit 1
        }
        mkdir -p "$agents" "$HOME/Library/Logs"
        /usr/bin/python3 - "$plist" "$here/ds4-bt" "$log" <<'PY'
import plistlib, sys
path, executable, log = sys.argv[1:]
spec = {
    "Label": "local.dualshock-bt",
    "ProgramArguments": [executable, "serve"],
    "RunAtLoad": True,
    "KeepAlive": True,
    "ThrottleInterval": 5,
    "ProcessType": "Interactive",
    "StandardOutPath": log,
    "StandardErrorPath": log,
}
with open(path, "wb") as f:
    plistlib.dump(spec, f)
PY
        launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        launchctl bootstrap "gui/$uid" "$plist"
        launchctl kickstart -k "gui/$uid/$label"
        echo "DS4 audio service is running and will start at login. Log: $log"
        ;;
    off)
        launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
        rm -f "$plist"
        echo "DS4 audio service stopped and removed from login items."
        ;;
    status)
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            echo "DS4 audio service is loaded. Log: $log"
        else
            echo "DS4 audio service is not loaded."
        fi
        ;;
    *)
        echo "Usage: $0 on|off|status"
        exit 2
        ;;
esac
