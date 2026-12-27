#!/bin/zsh
# Build a BlackHole-derived CoreAudio output device and hidden capture tap for DS4 audio.
set -e
here=${0:A:h}
src=$here/../third_party/BlackHole

if [ ! -d "$src" ]; then
    git clone -q https://github.com/ExistentialAudio/BlackHole.git "$src"
fi

# Let this driver use its own stable virtual-device model UID.
if ! grep -q '^#ifndef kDevice_ModelUID' "$src/BlackHole/BlackHole.c"; then
    sed -i '' 's|^#define \( *\)kDevice_ModelUID\( *\)kDriver_Name "_ModelUID"|#ifndef kDevice_ModelUID\
#define\1kDevice_ModelUID\2kDriver_Name "_ModelUID"\
#endif|' "$src/BlackHole/BlackHole.c"
fi
grep -q '^#ifndef kDevice_ModelUID' "$src/BlackHole/BlackHole.c"

name=DualShock4Out
bundle_id=local.dualshock-bt.out
build_dir=$here/build/$name

xcodebuild -quiet -project "$src/BlackHole.xcodeproj" -target BlackHole \
    -configuration Release \
    SYMROOT="$here/build/sym-$name" \
    CONFIGURATION_BUILD_DIR="$build_dir" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" \
    PRODUCT_NAME="$name" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    MACOSX_DEPLOYMENT_TARGET=13.0 \
    GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS
    kDriver_Name=\"DualShock4Out\"
    kPlugIn_BundleID=\"local.dualshock-bt.out\"
    kPlugIn_Icon=\"BlackHole.icns\"
    kHas_Driver_Name_Format=false
    kDevice_Name=\"DualShock\ 4\ Wireless\ Controller\"
    kDevice2_Name=\"DualShock4Out\ Tap\"
    kDevice_ModelUID=\"DualShock\ 4\ Wireless\ Controller:054C:DS4\"
    kManufacturer_Name=\"Sony\ Interactive\ Entertainment\"
    kNumber_Of_Channels=2
    kSampleRates=48000
    kDevice_HasOutput=true kDevice_HasInput=false
    kDevice2_HasOutput=false kDevice2_HasInput=true kDevice2_IsHidden=true
    kCanBeDefaultSystemDevice=false'

rm -rf "$here/build/$name.driver"
mv "$build_dir/$name.driver" "$here/build/"
ls -ld "$here/build/$name.driver"

# The microphone uses a separate BlackHole pair: a hidden output endpoint
# accepts decoded DS4 mic PCM, and its visible input mirror is the macOS mic.
name=DualShock4Mic
bundle_id=local.dualshock-bt.mic
build_dir=$here/build/$name
xcodebuild -quiet -project "$src/BlackHole.xcodeproj" -target BlackHole \
    -configuration Release \
    SYMROOT="$here/build/sym-$name" \
    CONFIGURATION_BUILD_DIR="$build_dir" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" \
    PRODUCT_NAME="$name" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    MACOSX_DEPLOYMENT_TARGET=13.0 \
    GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS
    kDriver_Name=\"DualShock4Mic\"
    kPlugIn_BundleID=\"local.dualshock-bt.mic\"
    kPlugIn_Icon=\"BlackHole.icns\"
    kHas_Driver_Name_Format=false
    kDevice_Name=\"DualShock4Mic\ Source\"
    kDevice2_Name=\"DualShock\ 4\ Microphone\"
    kDevice_ModelUID=\"DualShock\ 4\ Microphone:054C:DS4MIC\"
    kManufacturer_Name=\"Sony\ Interactive\ Entertainment\"
    kNumber_Of_Channels=2
    kSampleRates=48000
    kDevice_IsHidden=true kDevice_HasOutput=true kDevice_HasInput=false
    kDevice2_IsHidden=false kDevice2_HasOutput=false kDevice2_HasInput=true
    kCanBeDefaultSystemDevice=false'

rm -rf "$here/build/$name.driver"
mv "$build_dir/$name.driver" "$here/build/"
ls -ld "$here/build/$name.driver"
