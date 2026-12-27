#!/bin/zsh
# Install or remove the BlackHole-derived DS4 audio device.
set -e
here=${0:A:h}
hal=/Library/Audio/Plug-Ins/HAL
bundles=(DualShock4Out.driver DualShock4Mic.driver)

if [ "$(id -u)" != 0 ]; then
    echo "Needs sudo: sudo $0 ${1:-install}"
    exit 1
fi

if [ "$1" = remove ]; then
    for bundle in $bundles; do
        rm -rf "$hal/$bundle"
    done
else
    for bundle in $bundles; do
        [ -d "$here/build/$bundle" ] || {
            echo "Build first: driver/build.sh"
            exit 1
        }
    done
    for bundle in $bundles; do
        rm -rf "$hal/$bundle"
        ditto "$here/build/$bundle" "$hal/$bundle"
        chown -R root:wheel "$hal/$bundle"
    done
fi

killall coreaudiod
echo "Done. Core Audio restarted."
