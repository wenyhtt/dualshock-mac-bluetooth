#!/bin/zsh
# Optional workaround for macOS putting DS4 Bluetooth links into sniff mode.
# This changes only the cached Bluetooth name, not the HID identity.
set -e

REAL="DUALSHOCK 4 Wireless Controller"
TRICK="Car Kit"
PREFS=${LINK_TEST_PREFS:-/Library/Bluetooth/Library/Preferences/com.apple.MobileBluetooth.devices}
STATE=${LINK_TEST_STATE:-/Library/Application Support/dualshock-mac-bluetooth}

status() {
    local kind
    kind=$(system_profiler SPBluetoothDataType 2>/dev/null |
        grep -A10 -E "^ *($REAL|$TRICK):" |
        sed -n 's/.*Minor Type: //p' | head -1)
    case "$kind" in
        "Car Stereo") echo "Bluetooth link workaround is on; macOS should keep the DS4 link active.";;
        Gamepad) echo "DS4 is still treated as a gamepad; optional workaround is off. Run: sudo ./link.sh on";;
        "") echo "No paired DS4 found (or its cached name differs).";;
        *) echo "Unexpected Bluetooth device type: $kind";;
    esac
}

keys_named() {
    /usr/bin/python3 -I -c '
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
print("\n".join(k for k, v in d.items()
               if isinstance(v, dict) and v.get("Name") == sys.argv[2]))' "$1" "$2"
}

restart_bluetooth() {
    [ -n "$LINK_TEST_PREFS" ] && return 0
    local old new
    old=$(pgrep -x bluetoothd)
    [ -n "$old" ] || { echo "Could not find bluetoothd."; return 1; }
    kill -TERM $old || { echo "Could not restart Bluetooth. Restart the Mac."; return 1; }
    for i in {1..15}; do
        sleep 1
        new=$(pgrep -x bluetoothd)
        [ -n "$new" ] && [ "$new" != "$old" ] && {
            echo "Bluetooth restarted. Press the DS4 PS button to reconnect."
            return 0
        }
    done
    echo "Bluetooth has not come back yet. Restart the Mac if it stays off."
    return 1
}

[ "$1" = on ] || [ "$1" = off ] || { status; exit 0; }
[ "$(id -u)" = 0 ] || [ -n "$LINK_TEST_PREFS" ] || {
    echo "Needs sudo: sudo $0 $1"
    exit 1
}

snapshot=$(mktemp) || exit 1
trap 'rm -f "$snapshot"' EXIT
defaults export "$PREFS" "$snapshot" 2>/dev/null && [ -s "$snapshot" ] || {
    echo "Could not read the Bluetooth device list. Nothing changed."
    exit 1
}
umask 077
mkdir -p "$STATE" || exit 1

if [ "$1" = on ]; then
    keys=(${(f)"$(keys_named "$snapshot" "$REAL")"})
    if [ ${#keys} = 0 ]; then
        [ -s "$STATE/pads" ] && echo "Already on." || {
            echo "No paired \"$REAL\" found. Nothing changed."
        }
        status
        exit 0
    fi
    cp "$snapshot" "$STATE/devices-before.plist"
    for key in $keys; do
        grep -qxF -- "$key" "$STATE/pads" 2>/dev/null ||
            print -r -- "$key" >> "$STATE/pads"
        defaults write "$PREFS" "$key" -dict-add Name -string "$TRICK" ||
            { echo "Could not write the Bluetooth device list."; exit 1; }
    done
else
    [ -s "$STATE/pads" ] || { echo "Nothing to undo."; exit 0; }
    tricked=(${(f)"$(keys_named "$snapshot" "$TRICK")"})
    for key in ${(f)"$(<"$STATE/pads")"}; do
        (( ${tricked[(Ie)$key]} )) || continue
        defaults write "$PREFS" "$key" -dict-add Name -string "$REAL" ||
            { echo "Could not restore the Bluetooth device name."; exit 1; }
    done
    rm -f "$STATE/pads"
fi

restart_bluetooth
