// Experimental DualShock 4 Bluetooth audio test.
// Report layout is based on public DS4 Bluetooth references; not yet verified on macOS hardware.
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/hid/IOHIDLib.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "sbc_encoder.h"

enum {
    SONY_VENDOR = 0x054c,
    DS4_V1 = 0x05c4,
    DS4_V2 = 0x09cc,
    DS4_STREAM_REPORT = 0x17,
    DS4_STREAM_BYTES = 462,
    DS4_STREAM_AUDIO_OFFSET = 6,
    DS4_STREAM_CRC_OFFSET = DS4_STREAM_BYTES - 4,
    DS4_AUDIO_BYTES = DS4_STREAM_CRC_OFFSET - DS4_STREAM_AUDIO_OFFSET,
    SBC_FRAME_SAMPLES = 128,
    SBC_FRAMES_PER_REPORT = 4,
    DS4_ROUTE_SPEAKER = 0x02,
    DS4_ROUTE_HEADPHONES = 0x24,
    CAPTURE_RING_FRAMES = 1 << 16,
    CAPTURE_RING_MASK = CAPTURE_RING_FRAMES - 1,
    AUDIO_SAMPLE_RATE = 32000,
};

static volatile sig_atomic_t stopped;
static float capture_ring[CAPTURE_RING_FRAMES][2];
static _Atomic uint64_t capture_written;
static const CFStringRef capture_tap_uid = CFSTR("DualShock4Out_2_UID");
static const CFStringRef capture_output_uid = CFSTR("DualShock4Out_UID");

static void stop_on_signal(int signal_number) {
    (void)signal_number;
    stopped = 1;
}

static double uptime_seconds(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static void sleep_until(double deadline) {
    while (!stopped) {
        double remaining = deadline - uptime_seconds();
        if (remaining <= 0) return;
        struct timespec delay = {
            .tv_sec = (time_t)remaining,
            .tv_nsec = (long)((remaining - (time_t)remaining) * 1e9)
        };
        nanosleep(&delay, NULL);
    }
}

static uint32_t crc32_update(uint32_t crc, const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++)
            crc = (crc >> 1) ^ (0xedb88320u & (uint32_t)-(int32_t)(crc & 1));
    }
    return crc;
}

// Sony's Bluetooth HID checksum starts with the HID output transaction byte 0xA2.
static uint32_t report_crc(const uint8_t *report, size_t count) {
    const uint8_t transaction = 0xa2;
    uint32_t crc = crc32_update(0xffffffffu, &transaction, 1);
    return ~crc32_update(crc, report, count);
}

static void write_crc_le(uint8_t *destination, uint32_t crc) {
    destination[0] = (uint8_t)crc;
    destination[1] = (uint8_t)(crc >> 8);
    destination[2] = (uint8_t)(crc >> 16);
    destination[3] = (uint8_t)(crc >> 24);
}

static uint32_t read_crc_le(const uint8_t *source) {
    return (uint32_t)source[0] |
           ((uint32_t)source[1] << 8) |
           ((uint32_t)source[2] << 16) |
           ((uint32_t)source[3] << 24);
}

static void build_setup_report(uint8_t report[78]) {
    memset(report, 0, 78);
    report[0] = 0x11;
    report[1] = 0xc0; // Bluetooth output mode flags used by the DS4 audio POC.
    // 0xA0 preserves the DS4's normal button/input reports. 0xA2 can
    // suppress input on genuine CUH-ZCT2 controllers during audio streaming.
    report[2] = 0xa0;
    report[3] = 0xf3; // rumble, light bar, and audio volume fields valid.
    report[8] = 0xff; // light bar red (also makes the setup report visible).
    report[21] = 0x50; // left headphone volume
    report[22] = 0x50; // right headphone volume
    report[23] = 0x50; // microphone volume
    report[24] = 0x50; // speaker volume
    write_crc_le(report + 74, report_crc(report, 74));
}

static void build_stream_report(uint8_t report[DS4_STREAM_BYTES],
                                uint16_t counter,
                                uint8_t route,
                                const uint8_t *frames,
                                size_t frame_bytes) {
    memset(report, 0, DS4_STREAM_BYTES);
    report[0] = DS4_STREAM_REPORT;
    report[1] = 0x40;
    report[2] = 0xa0; // Keep standard controller input reports enabled.
    report[3] = (uint8_t)counter;
    report[4] = (uint8_t)(counter >> 8);
    report[5] = route;
    if (frame_bytes > DS4_AUDIO_BYTES) frame_bytes = DS4_AUDIO_BYTES;
    memcpy(report + DS4_STREAM_AUDIO_OFFSET, frames, frame_bytes);
    write_crc_le(report + DS4_STREAM_CRC_OFFSET,
                 report_crc(report, DS4_STREAM_CRC_OFFSET));
}

static void configure_sbc(SBC_ENC_PARAMS *encoder) {
    memset(encoder, 0, sizeof(*encoder));
    encoder->s16SamplingFreq = SBC_sf32000;
    encoder->s16ChannelMode = SBC_JOINT_STEREO;
    encoder->s16NumOfSubBands = SUB_BANDS_8;
    encoder->s16NumOfBlocks = SBC_BLOCK_3;
    encoder->s16AllocationMethod = SBC_SNR;
    encoder->u16BitRate = 220;
    SBC_Encoder_Init(encoder);
}

static bool selftest(void) {
    uint8_t setup[78];
    build_setup_report(setup);
    if (setup[0] != 0x11 ||
        read_crc_le(setup + 74) != report_crc(setup, 74)) {
        fprintf(stderr, "setup report check failed\n");
        return false;
    }

    SBC_ENC_PARAMS encoder;
    configure_sbc(&encoder);
    int16_t pcm[SBC_FRAME_SAMPLES * 2] = {0};
    uint8_t frame[512] = {0};
    uint32_t frame_bytes = SBC_Encode(&encoder, pcm, frame);
    if (frame_bytes < 4 || frame_bytes > sizeof(frame) || frame[0] != 0x9c) {
        fprintf(stderr, "SBC encoder check failed (%u bytes)\n", frame_bytes);
        return false;
    }

    uint8_t payload[DS4_AUDIO_BYTES] = {0};
    if ((size_t)frame_bytes * SBC_FRAMES_PER_REPORT > sizeof(payload)) {
        fprintf(stderr, "four SBC frames do not fit in the DS4 report\n");
        return false;
    }
    for (int i = 0; i < SBC_FRAMES_PER_REPORT; i++)
        memcpy(payload + (size_t)i * frame_bytes, frame, frame_bytes);

    uint8_t report[DS4_STREAM_BYTES];
    build_stream_report(report, 0x1234, DS4_ROUTE_HEADPHONES, payload,
                        (size_t)frame_bytes * SBC_FRAMES_PER_REPORT);
    if (report[0] != DS4_STREAM_REPORT || report[3] != 0x34 ||
        report[4] != 0x12 || report[2] != 0xa0 ||
        report[5] != DS4_ROUTE_HEADPHONES ||
        read_crc_le(report + DS4_STREAM_CRC_OFFSET) !=
            report_crc(report, DS4_STREAM_CRC_OFFSET)) {
        fprintf(stderr, "stream report check failed\n");
        return false;
    }

    printf("DS4 packet tests: ok; SBC frame %u bytes, stream report %u bytes\n",
           frame_bytes, DS4_STREAM_BYTES);
    return true;
}

static AudioObjectID device_for_uid(CFStringRef uid) {
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
                                                  &address, sizeof(uid), &uid,
                                                  &size, &device);
    return status == noErr ? device : kAudioObjectUnknown;
}

static bool audio_device_in_use(AudioObjectID device) {
    UInt32 running = 0;
    UInt32 size = sizeof(running);
    AudioObjectPropertyAddress address = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    return device != kAudioObjectUnknown &&
           AudioObjectGetPropertyData(device, &address, 0, NULL, &size,
                                      &running) == noErr &&
           running != 0;
}

static OSStatus capture_input(AudioObjectID device,
                              const AudioTimeStamp *now,
                              const AudioBufferList *input,
                              const AudioTimeStamp *input_time,
                              AudioBufferList *output,
                              const AudioTimeStamp *output_time,
                              void *context) {
    (void)device;
    (void)now;
    (void)input_time;
    (void)output;
    (void)output_time;
    (void)context;
    if (!input || !input->mNumberBuffers) return noErr;

    uint64_t write_at = atomic_load_explicit(&capture_written,
                                             memory_order_relaxed);
    const AudioBuffer *first = &input->mBuffers[0];
    if (input->mNumberBuffers == 1 && first->mNumberChannels >= 2 &&
        first->mData) {
        const float *samples = first->mData;
        UInt32 frames = first->mDataByteSize /
                        (sizeof(float) * first->mNumberChannels);
        for (UInt32 i = 0; i < frames; i++) {
            capture_ring[(write_at + i) & CAPTURE_RING_MASK][0] =
                samples[i * first->mNumberChannels];
            capture_ring[(write_at + i) & CAPTURE_RING_MASK][1] =
                samples[i * first->mNumberChannels + 1];
        }
        write_at += frames;
    } else if (input->mNumberBuffers >= 2 &&
               input->mBuffers[0].mData && input->mBuffers[1].mData) {
        const float *left = input->mBuffers[0].mData;
        const float *right = input->mBuffers[1].mData;
        UInt32 frames = input->mBuffers[0].mDataByteSize / sizeof(float);
        UInt32 right_frames =
            input->mBuffers[1].mDataByteSize / sizeof(float);
        if (right_frames < frames) frames = right_frames;
        for (UInt32 i = 0; i < frames; i++) {
            capture_ring[(write_at + i) & CAPTURE_RING_MASK][0] = left[i];
            capture_ring[(write_at + i) & CAPTURE_RING_MASK][1] = right[i];
        }
        write_at += frames;
    }
    atomic_store_explicit(&capture_written, write_at, memory_order_release);
    return noErr;
}

static int hid_number(IOHIDDeviceRef device, CFStringRef key) {
    int value = 0;
    CFTypeRef property = IOHIDDeviceGetProperty(device, key);
    if (property && CFGetTypeID(property) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)property, kCFNumberIntType, &value);
    return value;
}

static IOHIDDeviceRef open_ds4(IOHIDManagerRef *manager_out) {
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault,
                                                 kIOHIDOptionsTypeNone);
    if (!manager) return NULL;

    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)
        @{@kIOHIDVendorIDKey: @(SONY_VENDOR),
          @kIOHIDTransportKey: @"Bluetooth"});
    IOReturn result = IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) {
        fprintf(stderr, "Could not open the macOS HID manager (0x%x)\n", result);
        CFRelease(manager);
        return NULL;
    }

    NSSet *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    IOHIDDeviceRef selected = NULL;
    for (id object in devices) {
        IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)object;
        int product = hid_number(device, CFSTR(kIOHIDProductIDKey));
        if (product != DS4_V1 && product != DS4_V2) continue;
        selected = (IOHIDDeviceRef)CFRetain(device);
        break;
    }
    if (!selected) {
        fprintf(stderr, "No supported DualShock 4 found over Bluetooth (VID 054c, PID 05c4/09cc).\n");
        CFRelease(manager);
        return NULL;
    }

    result = IOHIDDeviceOpen(selected, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) {
        fprintf(stderr, "Could not open DualShock 4 HID device (0x%x)\n", result);
        CFRelease(selected);
        CFRelease(manager);
        return NULL;
    }

    // Request the feature report that switches the DS4 to extended Bluetooth reports.
    uint8_t feature[64] = {0x05};
    CFIndex feature_length = sizeof(feature);
    (void)IOHIDDeviceGetReport(selected, kIOHIDReportTypeFeature, 0x05,
                               feature, &feature_length);
    *manager_out = manager;
    return selected;
}

static bool send_report(IOHIDDeviceRef device, uint8_t *report, CFIndex length) {
    IOReturn result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput,
                                           report[0], report, length);
    if (result != kIOReturnSuccess)
        fprintf(stderr, "HID output report 0x%02x failed (0x%x)\n",
                report[0], result);
    return result == kIOReturnSuccess;
}

static bool encode_captured_packet(SBC_ENC_PARAMS *encoder,
                                   double *source_at,
                                   uint8_t *frames,
                                   size_t *frame_bytes) {
    uint64_t written = atomic_load_explicit(&capture_written,
                                            memory_order_acquire);
    const double target_fill = 3072.0; // 64 ms of 48 kHz capture audio.
    double fill = (double)written - *source_at;
    double correction = ((fill - target_fill) / target_fill) * 0.001;
    if (correction > 0.002) correction = 0.002;
    if (correction < -0.002) correction = -0.002;
    double input_step = 1.5 * (1.0 + correction);
    double last_sample = (SBC_FRAME_SAMPLES * SBC_FRAMES_PER_REPORT - 1) *
                         input_step;
    uint64_t source_needed = (uint64_t)last_sample + 2;
    if (fill < source_needed) return false;

    size_t used = 0;
    double source = *source_at;
    for (int f = 0; f < SBC_FRAMES_PER_REPORT; f++) {
        int16_t pcm[SBC_FRAME_SAMPLES * 2];
        for (int sample = 0; sample < SBC_FRAME_SAMPLES; sample++) {
            uint64_t base = (uint64_t)source;
            float fraction = (float)(source - (double)base);
            uint64_t a = base & CAPTURE_RING_MASK;
            uint64_t b = (base + 1) & CAPTURE_RING_MASK;
            for (int channel = 0; channel < 2; channel++) {
                float left = capture_ring[a][channel];
                float right = capture_ring[b][channel];
                float value = left + (right - left) * fraction;
                if (value > 1.0f) value = 1.0f;
                if (value < -1.0f) value = -1.0f;
                pcm[sample * 2 + channel] = (int16_t)(value * 32767.0f);
            }
            source += input_step;
        }
        uint8_t encoded[512];
        uint32_t count = SBC_Encode(encoder, pcm, encoded);
        if (!count || used + count > DS4_AUDIO_BYTES) return false;
        memcpy(frames + used, encoded, count);
        used += count;
    }
    *source_at = source;
    *frame_bytes = used;
    return true;
}

static int stream_audio(uint8_t route, bool stop_when_idle) {
    AudioObjectID tap = device_for_uid(capture_tap_uid);
    if (tap == kAudioObjectUnknown) {
        fprintf(stderr,
                "The DualShock audio device is not installed. Run driver/build.sh, then sudo driver/install.sh; choose it as the Mac's sound output.\n");
        return 1;
    }
    AudioObjectID output = device_for_uid(capture_output_uid);
    if (stop_when_idle && output == kAudioObjectUnknown) {
        fprintf(stderr, "The DualShock virtual output device is not installed.\n");
        return 1;
    }

    IOHIDManagerRef manager = NULL;
    IOHIDDeviceRef ds4 = open_ds4(&manager);
    if (!ds4) return 1;

    AudioDeviceIOProcID capture_proc = NULL;
    OSStatus status = AudioDeviceCreateIOProcID(tap, capture_input, NULL,
                                                &capture_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not create the BlackHole capture tap (0x%x)\n",
                (int)status);
        IOHIDDeviceClose(ds4, kIOHIDOptionsTypeNone);
        CFRelease(ds4);
        CFRelease(manager);
        return 1;
    }
    status = AudioDeviceStart(tap, capture_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not start the BlackHole capture tap (0x%x)\n",
                (int)status);
        AudioDeviceDestroyIOProcID(tap, capture_proc);
        IOHIDDeviceClose(ds4, kIOHIDOptionsTypeNone);
        CFRelease(ds4);
        CFRelease(manager);
        return 1;
    }

    uint8_t setup[78];
    build_setup_report(setup);
    if (!send_report(ds4, setup, sizeof(setup))) {
        AudioDeviceStop(tap, capture_proc);
        AudioDeviceDestroyIOProcID(tap, capture_proc);
        IOHIDDeviceClose(ds4, kIOHIDOptionsTypeNone);
        CFRelease(ds4);
        CFRelease(manager);
        return 1;
    }

    SBC_ENC_PARAMS encoder;
    configure_sbc(&encoder);
    uint8_t frames[DS4_AUDIO_BYTES];
    uint8_t report[DS4_STREAM_BYTES];
    uint16_t counter = 0;
    double source_at = 0;
    double next_send = uptime_seconds();
    double last_use_check = next_send;
    double idle_since = 0;
    double last_report_started = 0;
    double stats_started = next_send;
    double max_send_ms = 0;
    double max_cadence_error_ms = 0;
    double min_queue_frames = INFINITY;
    double max_queue_frames = 0;
    uint64_t stats_reports = 0;
    uint64_t stats_dropped_frames = 0;

    printf("Waiting for BlackHole audio; DS4 target is %s. Ctrl-C stops.\n",
           route == DS4_ROUTE_HEADPHONES ? "headphones" : "speaker");
    fflush(stdout);
    signal(SIGINT, stop_on_signal);
    signal(SIGTERM, stop_on_signal);

    while (!stopped && !source_at) {
        uint64_t written = atomic_load_explicit(&capture_written,
                                                memory_order_acquire);
            if (written >= 4096) source_at = (double)(written - 3072);
        else {
            struct timespec delay = {.tv_sec = 0, .tv_nsec = 2000000};
            nanosleep(&delay, NULL);
        }
    }

    while (!stopped) {
        double current_time = uptime_seconds();
        if (stop_when_idle && current_time - last_use_check >= 0.25) {
            last_use_check = current_time;
            if (audio_device_in_use(output)) {
                idle_since = 0;
            } else if (!idle_since) {
                idle_since = current_time;
            } else if (current_time - idle_since >= 2.0) {
                printf("Audio output idle for 2 seconds; stopping DS4 stream.\n");
                break;
            }
        }
        uint64_t written = atomic_load_explicit(&capture_written,
                                                memory_order_acquire);
        double queued_frames = (double)written - source_at;
        // After a scheduling pause, don't play stale audio seconds late or
        // read samples that the producer has already overwritten in the ring.
        if (queued_frames > 12000.0) {
            uint64_t dropped = (uint64_t)queued_frames - 3072;
            source_at = (double)(written - 3072);
            stats_dropped_frames += dropped;
        }
        size_t frame_bytes = 0;
        if (!encode_captured_packet(&encoder, &source_at, frames,
                                    &frame_bytes)) {
            written = atomic_load_explicit(&capture_written,
                                           memory_order_acquire);
            if ((double)written - source_at >= CAPTURE_RING_FRAMES - 2048)
                source_at = (double)(written - 3072);
            struct timespec delay = {.tv_sec = 0, .tv_nsec = 1000000};
            nanosleep(&delay, NULL);
            continue;
        }
        double report_started = uptime_seconds();
        if (last_report_started) {
            double cadence_error_ms =
                fabs((report_started - last_report_started) - 0.016) * 1000.0;
            if (cadence_error_ms > max_cadence_error_ms)
                max_cadence_error_ms = cadence_error_ms;
        }
        last_report_started = report_started;
        build_stream_report(report, counter, route, frames, frame_bytes);
        counter += SBC_FRAMES_PER_REPORT;
        double send_started = uptime_seconds();
        if (!send_report(ds4, report, sizeof(report))) break;
        double send_ms = (uptime_seconds() - send_started) * 1000.0;
        if (send_ms > max_send_ms) max_send_ms = send_ms;
        double queue_frames =
            (double)atomic_load_explicit(&capture_written,
                                         memory_order_acquire) - source_at;
        if (queue_frames < min_queue_frames) min_queue_frames = queue_frames;
        if (queue_frames > max_queue_frames) max_queue_frames = queue_frames;
        stats_reports++;
        double stats_now = uptime_seconds();
        if (stats_now - stats_started >= 5.0) {
            fprintf(stderr,
                    "Audio timing: %llu reports/5s; max HID send %.2f ms; max packet cadence deviation %.2f ms; capture queue %.0f-%.0f frames; skipped %.0f ms of stale audio\n",
                    (unsigned long long)stats_reports, max_send_ms,
                    max_cadence_error_ms, min_queue_frames, max_queue_frames,
                    stats_dropped_frames * 1000.0 / 48000.0);
            stats_started = stats_now;
            max_send_ms = 0;
            max_cadence_error_ms = 0;
            min_queue_frames = INFINITY;
            max_queue_frames = 0;
            stats_reports = 0;
            stats_dropped_frames = 0;
        }
        next_send += 0.016;
        double now = uptime_seconds();
        if (next_send < now - 0.016) next_send = now + 0.016;
        sleep_until(next_send);
    }

    AudioDeviceStop(tap, capture_proc);
    AudioDeviceDestroyIOProcID(tap, capture_proc);
    IOHIDDeviceClose(ds4, kIOHIDOptionsTypeNone);
    CFRelease(ds4);
    CFRelease(manager);
    return 0;
}

static int serve(uint8_t route) {
    signal(SIGINT, stop_on_signal);
    signal(SIGTERM, stop_on_signal);
    printf("DS4 audio service ready; waiting for the virtual output to be used.\n");
    fflush(stdout);

    bool was_in_use = false;
    while (!stopped) {
        AudioObjectID output = device_for_uid(capture_output_uid);
        if (output == kAudioObjectUnknown) {
            fprintf(stderr, "DualShock virtual output is missing; install it with sudo driver/install.sh\n");
        } else if (audio_device_in_use(output)) {
            if (!was_in_use) {
                printf("Audio output active; starting DS4 stream.\n");
                fflush(stdout);
            }
            was_in_use = true;
            int result = stream_audio(route, true);
            if (result && !stopped)
                fprintf(stderr, "DS4 stream ended; will retry when audio is active.\n");
            was_in_use = false;
        } else if (was_in_use) {
            printf("Audio output idle.\n");
            was_in_use = false;
        }

        struct timespec delay = {.tv_sec = 0, .tv_nsec = 250000000};
        nanosleep(&delay, NULL);
    }
    return 0;
}

static int tone(double seconds, uint8_t route) {
    IOHIDManagerRef manager = NULL;
    IOHIDDeviceRef device = open_ds4(&manager);
    if (!device) return 1;

    uint8_t setup[78];
    build_setup_report(setup);
    if (!send_report(device, setup, sizeof(setup))) {
        IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
        CFRelease(device);
        CFRelease(manager);
        return 1;
    }

    SBC_ENC_PARAMS encoder;
    configure_sbc(&encoder);
    uint8_t frames[DS4_AUDIO_BYTES];
    uint8_t frame[512];
    uint8_t report[DS4_STREAM_BYTES];
    uint16_t counter = 0;
    double phase = 0;
    const double step = 2.0 * M_PI * 440.0 / 32000.0;
    double started = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    double deadline = started + seconds;

    printf("Sending a 440 Hz test tone to the DS4 %s for %.1f seconds. Ctrl-C stops.\n",
           route == DS4_ROUTE_HEADPHONES ? "headphone jack" : "speaker", seconds);
    signal(SIGINT, stop_on_signal);
    signal(SIGTERM, stop_on_signal);

    while (!stopped &&
           (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9 < deadline) {
        size_t used = 0;
        for (int i = 0; i < SBC_FRAMES_PER_REPORT; i++) {
            int16_t pcm[SBC_FRAME_SAMPLES * 2];
            for (int sample = 0; sample < SBC_FRAME_SAMPLES; sample++) {
                int16_t value = (int16_t)(5000.0 * sin(phase));
                phase += step;
                if (phase >= 2.0 * M_PI) phase -= 2.0 * M_PI;
                pcm[sample * 2] = value;
                pcm[sample * 2 + 1] = value;
            }
            uint32_t count = SBC_Encode(&encoder, pcm, frame);
            if (!count || used + count > sizeof(frames)) {
                fprintf(stderr, "SBC encoder produced an invalid frame length\n");
                stopped = 1;
                break;
            }
            memcpy(frames + used, frame, count);
            used += count;
        }
        if (stopped) break;
        build_stream_report(report, counter, route, frames, used);
        counter += SBC_FRAMES_PER_REPORT;
        if (!send_report(device, report, sizeof(report))) break;
        struct timespec delay = {.tv_sec = 0, .tv_nsec = 16000000};
        nanosleep(&delay, NULL);
    }

    IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
    CFRelease(device);
    CFRelease(manager);
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc >= 2 && strcmp(argv[1], "selftest") == 0)
            return selftest() ? 0 : 1;
        if (argc >= 2 && strcmp(argv[1], "tone") == 0) {
            double seconds = argc >= 3 ? strtod(argv[2], NULL) : 5.0;
            uint8_t route = DS4_ROUTE_HEADPHONES;
            if (argc >= 4) {
                if (strcmp(argv[3], "speaker") == 0)
                    route = DS4_ROUTE_SPEAKER;
                else if (strcmp(argv[3], "headphones") != 0) {
                    fprintf(stderr, "Output must be 'headphones' or 'speaker'.\n");
                    return 2;
                }
            }
            if (!isfinite(seconds) || seconds <= 0 || seconds > 60) {
                fprintf(stderr, "Duration must be greater than 0 and at most 60 seconds.\n");
                return 2;
            }
            return tone(seconds, route);
        }
        if (argc >= 2 && strcmp(argv[1], "stream") == 0) {
            uint8_t route = DS4_ROUTE_HEADPHONES;
            if (argc >= 3) {
                if (strcmp(argv[2], "speaker") == 0)
                    route = DS4_ROUTE_SPEAKER;
                else if (strcmp(argv[2], "headphones") != 0) {
                    fprintf(stderr, "Output must be 'headphones' or 'speaker'.\n");
                    return 2;
                }
            }
            return stream_audio(route, false);
        }
        if (argc >= 2 && strcmp(argv[1], "serve") == 0) {
            uint8_t route = DS4_ROUTE_HEADPHONES;
            if (argc >= 3) {
                if (strcmp(argv[2], "speaker") == 0)
                    route = DS4_ROUTE_SPEAKER;
                else if (strcmp(argv[2], "headphones") != 0) {
                    fprintf(stderr, "Output must be 'headphones' or 'speaker'.\n");
                    return 2;
                }
            }
            return serve(route);
        }
        fprintf(stderr, "Usage: %s selftest | tone [seconds] [headphones|speaker] | stream [headphones|speaker] | serve [headphones|speaker]\n",
                argv[0]);
        return 2;
    }
}
