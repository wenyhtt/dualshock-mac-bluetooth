# DualShock 4 Bluetooth audio for macOS

An experimental macOS project for streaming audio to a DualShock 4 (DS4) over
Bluetooth and capturing its headset microphone back to macOS. It is separate
from the DualSense project. It builds two BlackHole-derived virtual audio
devices: an output device with a hidden capture tap for Mac audio, and a
visible microphone input backed by a hidden output source for decoded DS4
microphone audio.

## Requirements

- macOS and Xcode Command Line Tools
- A paired DualShock 4 connected over Bluetooth
- A headset microphone plugged into the DS4 for microphone input

The project includes the Apache-2.0 Android SBC encoder and decoder under
`third_party/libsbc`; no Homebrew or MacPorts codec package is needed.
`driver/build.sh` fetches BlackHole's GPL-3.0 source and builds the virtual
CoreAudio output device, its hidden capture tap, and the virtual microphone
input device.

## Build and test

```sh
make
make test
driver/build.sh
sudo driver/install.sh
```

`make test` checks the SBC encoder, DS4 Bluetooth speaker and microphone
reports, and SBC/mSBC microphone decoding without connecting to a controller.
The driver build needs Xcode. Installing it restarts Core Audio, briefly
interrupting Mac audio.

## Quick usage

After building and installing the driver, select **DualShock 4 Wireless
Controller** in **System Settings → Sound → Output** and **DualShock 4
Microphone** as the input device.

With the DS4 connected, start a manual speaker stream:

```sh
./ds4-bt stream
```

Or capture the headset microphone manually:

```sh
./ds4-bt mic
```

For automatic operation, install the background service to start at login
and stream whenever the virtual output or microphone input is in use:

```sh
./agent.sh on
```

Use `./agent.sh status` to check it and `./agent.sh off` to stop and remove the
login service. The manual `stream` command uses the stereo headphone-jack route;
use `./ds4-bt stream speaker` for the mono controller speaker.

## Stream Mac audio and capture the microphone

```sh
./ds4-bt stream
```

In **System Settings → Sound → Output**, select **DualShock 4 Wireless
Controller**, then start the stream. It routes to the DS4 combo jack by
default; use `./ds4-bt stream speaker` to choose the built-in speaker. Stop
with Ctrl-C. This streams from the project's BlackHole-derived device; it
does not capture arbitrary audio from another selected output.

For microphone input, select **DualShock 4 Microphone** as the macOS sound
input or in an app such as a game or voice chat, then run `./ds4-bt mic`.
The DS4's headset microphone is decoded from Bluetooth SBC/mSBC reports and
resampled to 48 kHz stereo for the virtual input device. For simultaneous
speaker output and microphone capture, use `./ds4-bt serve` (or the login
service); it switches to full-duplex mode when both virtual devices are active.

To let the app start/stop the Bluetooth audio paths automatically, run
`./ds4-bt serve`. To run that service now and automatically at login:

```sh
./agent.sh on
./agent.sh status
```

The service watches both the virtual output and the virtual microphone input,
starts the hidden speaker capture tap and/or microphone decoder when either
becomes active, keeps the microphone armed with periodic control reports
while mic-only, and retries after DS4 disconnects. It waits for two continuous
seconds of inactivity before stopping each path, to avoid restarting audio
during brief pauses. Stop and remove the login agent with `./agent.sh off`.
Its log is `~/Library/Logs/dualshock-bt.log`.

The built-in speaker route (`0x02`) is mono. If headphones are plugged in,
the controller may expose that mono route on only one ear. Use the default
headphone route (`0x24`) for stereo audio through the combo jack.

### If Bluetooth audio stutters

macOS may put game controllers into Bluetooth power-save (sniff) mode. This
optional workaround marks the cached DS4 name as `Car Kit`, a macOS exception
that can keep the link active:

```sh
sudo ./link.sh on
```

It restarts Bluetooth, briefly disconnecting all Bluetooth devices; press PS
to reconnect the DS4 afterward. Check with `./link.sh status`. Undo with
`sudo ./link.sh off`. This relies on undocumented macOS behavior and may need
to be run again after a restart or macOS update.

For a controller-only check, `./ds4-bt tone [seconds] [headphones|speaker]`
sends a generated 440 Hz tone. Headphones are the default.

Remove the virtual audio devices with:

```sh
./agent.sh off
sudo ./link.sh off
sudo driver/install.sh remove
```

`./agent.sh off` removes the optional login service. `sudo ./link.sh off`
restores the normal Bluetooth device name if the Car Kit workaround was
enabled. The driver removal restarts Core Audio; switch the Mac output back to
Built-in Output afterward if needed.

Audio setup reports use the `0xA1` microphone mode and arm the mic with a
1-second keepalive while mic-only. Speaker stream reports use mode byte `0xA0`;
full-duplex stream reports use `0xA1`. References report that `0xA2` can stop
normal button/input reports on genuine CUH-ZCT2 controllers. Output report CRCs
use `0xA2` as the Bluetooth transaction prefix, while input report CRCs are
validated with the `0xA1` prefix. The report layout remains experimental on
macOS.

## Protocol references

- [Nefarius/DS4AudioStreamer](https://github.com/nefarius/DS4AudioStreamer):
  Windows proof of concept for Bluetooth speaker output on one DS4.
- [DS4AudioStreamer HID audio worker](https://github.com/nefarius/DS4AudioStreamer/blob/main/DS4AudioStreamer/Sound/HidAudioRouterWorker.cs):
  documents the `0x11` audio setup report and `0x14`/`0x17` SBC stream reports.
- [hbashton/DS4Windows](https://github.com/hbashton/DS4Windows):
  Bluetooth DS4 audio protocol and microphone arming/field extraction reference
  (`DualShock4BluetoothAudioProtocol.cs`, `DS4Device.cs`).
- [Sony DualShock 4 Bluetooth report notes](https://www.psdevwiki.com/ps4/DS4-BT).
- [BlackHole](https://github.com/ExistentialAudio/BlackHole): its source is
  fetched by `driver/build.sh` and built as a separate virtual sound device.

The protocol behavior is implemented independently; the Windows proof-of-concept
is used as a reference, not copied into this project.

## Credits

- [BlackHole](https://github.com/ExistentialAudio/BlackHole) by Existential
  Audio: source for the virtual CoreAudio output, hidden capture tap, and
  virtual microphone input (GPL-3.0).
- [libsbc](https://github.com/nxp-upstream/libsbc): Android Bluetooth SBC
  encoder and decoder used by this project (Apache-2.0; see
  `third_party/libsbc/LICENSE`).
- [Nefarius/DS4AudioStreamer](https://github.com/nefarius/DS4AudioStreamer):
  Windows proof-of-concept consulted for DS4 Bluetooth SBC report layouts;
  no implementation code is copied from it.
- [PS4 Developer Wiki DS4-BT](https://www.psdevwiki.com/ps4/DS4-BT): public
  DualShock 4 Bluetooth report notes.
- [dualsense-mac-bluetooth](https://github.com/TxCsOffc/dualsense-mac-bluetooth):
  architectural reference for the Mac virtual-output, capture-tap, and
  background-service workflow.

## License

Project code: MIT. The SBC encoder and decoder in `third_party/libsbc` are
Apache-2.0; see its `LICENSE` file. The BlackHole-derived audio driver is
GPL-3.0; see the source fetched into `third_party/BlackHole`.
