#!/bin/zsh
# Install or remove the BlackHole-derived DS4 audio device.
set -e
here=${0:A:h}
hal=/Library/Audio/Plug-Ins/HAL
bundle=DualShock4Out.driver

if [ "$(id -u)" != 0 ]; then
    echo "Needs sudo: sudo $0 ${1:-install}"
    exit 1
fi

if [ "$1" = remove ]; then
    rm -rf "$hal/$bundle"
else
    [ -d "$here/build/$bundle" ] || {
        echo "Build first: driver/build.sh"
        exit 1
    }
    rm -rf "$hal/$bundle"
    ditto "$here/build/$bundle" "$hal/$bundle"
    chown -R root:wheel "$hal/$bundle"
fi

killall coreaudiod
echo "Done. Core Audio restarted."
