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
#include "oi_codec_sbc.h"
#include "ds4-mic.h"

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
    MIC_RING_FRAMES = 1 << 17,
    MIC_RING_MASK = MIC_RING_FRAMES - 1,
    AUDIO_SAMPLE_RATE = 32000,
    VIRTUAL_SAMPLE_RATE = 48000,
};

static volatile sig_atomic_t stopped;
static float capture_ring[CAPTURE_RING_FRAMES][2];
static _Atomic uint64_t capture_written;
static const CFStringRef capture_tap_uid = CFSTR("DualShock4Out_2_UID");
static const CFStringRef capture_output_uid = CFSTR("DualShock4Out_UID");
static const CFStringRef mic_source_uid = CFSTR("DualShock4Mic_UID");
static const CFStringRef mic_input_uid = CFSTR("DualShock4Mic_2_UID");
static uint8_t hid_input_report[DS4_MIC_REPORT_MAX];
static uint8_t assembled_input_report[DS4_MIC_REPORT_MAX + 1];
static DS4MicStats mic_stats;

static float mic_ring[MIC_RING_FRAMES][2];
static _Atomic uint64_t mic_written;
static _Atomic uint64_t mic_consumed;
static _Atomic bool mic_decode_enabled;
static OI_CODEC_SBC_DECODER_CONTEXT mic_msbc_decoder;
static OI_CODEC_SBC_CODEC_DATA_STEREO mic_msbc_data;
static OI_CODEC_SBC_DECODER_CONTEXT mic_sbc_decoder;
static OI_CODEC_SBC_CODEC_DATA_STEREO mic_sbc_data;
static bool mic_decoders_ready;
static float mic_resample_last;
static bool mic_resample_have;
static uint64_t mic_frames_decoded;
static uint64_t mic_decode_errors;

static void stop_on_signal(int signal_number) {
    (void)signal_number;
    stopped = 1;
}

static double uptime_seconds(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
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

static void mic_push_sample(float value) {
    uint64_t at = atomic_load_explicit(&mic_written, memory_order_relaxed);
    mic_ring[at & MIC_RING_MASK][0] = value;
    mic_ring[at & MIC_RING_MASK][1] = value;
    atomic_store_explicit(&mic_written, at + 1, memory_order_release);
}

static void mic_resample_and_push(const int16_t *pcm, size_t samples) {
    for (size_t i = 0; i < samples; i++) {
        float current = (float)pcm[i * 2] / 32768.0f;
        if (!mic_resample_have) {
            mic_resample_last = current;
            mic_resample_have = true;
        }
        float difference = current - mic_resample_last;
        mic_push_sample(mic_resample_last);
        mic_push_sample(mic_resample_last + difference / 3.0f);
        mic_push_sample(mic_resample_last + (difference * 2.0f) / 3.0f);
        mic_resample_last = current;
    }
}

static void mic_frame_received(void *context,
                               uint16_t frame_number,
                               const uint8_t *frame,
                               size_t frame_bytes) {
    (void)context;
    (void)frame_number;
    if (!atomic_load_explicit(&mic_decode_enabled, memory_order_acquire) ||
        !mic_decoders_ready || frame_bytes < 4) return;

    const uint8_t *cursor = frame;
    uint32_t available = (uint32_t)frame_bytes;
    int16_t pcm[256];
    uint32_t pcm_bytes = sizeof(pcm);
    OI_STATUS status;
    if (frame[0] == 0xad) {
        status = OI_CODEC_SBC_DecodeFrame(&mic_msbc_decoder, &cursor,
                                          &available, pcm, &pcm_bytes);
    } else {
        status = OI_CODEC_SBC_DecodeFrame(&mic_sbc_decoder, &cursor,
                                          &available, pcm, &pcm_bytes);
    }
    if (status != OI_OK) {
        mic_decode_errors++;
        return;
    }
    size_t samples = pcm_bytes / (sizeof(int16_t) * 2);
    if (samples > 0) {
        mic_resample_and_push(pcm, samples);
        mic_frames_decoded++;
    }
}

static void reset_microphone_decode(void) {
    memset(mic_ring, 0, sizeof(mic_ring));
    atomic_store_explicit(&mic_written, 0, memory_order_relaxed);
    atomic_store_explicit(&mic_consumed, 0, memory_order_relaxed);
    mic_resample_last = 0;
    mic_resample_have = false;
    mic_frames_decoded = 0;
    mic_decode_errors = 0;
    memset(&mic_stats, 0, sizeof(mic_stats));

    OI_CODEC_SBC_DecoderReset(&mic_msbc_decoder, mic_msbc_data.data,
                              sizeof(mic_msbc_data.data), 2, 2, FALSE);
    OI_CODEC_SBC_DecoderConfigureMSbc(&mic_msbc_decoder);
    OI_CODEC_SBC_DecoderReset(&mic_sbc_decoder, mic_sbc_data.data,
                              sizeof(mic_sbc_data.data), 2, 2, FALSE);
    mic_decoders_ready = true;
}

static OSStatus microphone_output(AudioObjectID device,
                                  const AudioTimeStamp *now,
                                  const AudioBufferList *input,
                                  const AudioTimeStamp *input_time,
                                  AudioBufferList *output,
                                  const AudioTimeStamp *output_time,
                                  void *context) {
    (void)device;
    (void)now;
    (void)input;
    (void)input_time;
    (void)output_time;
    (void)context;
    if (!output || !output->mNumberBuffers) return noErr;

    uint64_t written = atomic_load_explicit(&mic_written, memory_order_acquire);
    uint64_t read = atomic_load_explicit(&mic_consumed, memory_order_relaxed);
    if (read > written) read = written;
    if (written - read > MIC_RING_FRAMES - 8192)
        read = written - 2048;

    const AudioBuffer *first = &output->mBuffers[0];
    if (output->mNumberBuffers == 1 && first->mData) {
        float *samples = first->mData;
        UInt32 channels = first->mNumberChannels;
        if (!channels) channels = 1;
        UInt32 frames = first->mDataByteSize / (sizeof(float) * channels);
        for (UInt32 i = 0; i < frames; i++) {
            float value = 0.0f;
            if (read < written) {
                value = mic_ring[read & MIC_RING_MASK][0];
                read++;
            }
            for (UInt32 channel = 0; channel < channels; channel++)
                samples[i * channels + channel] =
                    channel < 2 ? value : 0.0f;
        }
    } else {
        float *left = NULL;
        float *right = NULL;
        UInt32 frames = UINT32_MAX;
        if (first->mData) {
            left = first->mData;
            frames = first->mDataByteSize / sizeof(float);
        }
        if (output->mNumberBuffers >= 2 && output->mBuffers[1].mData) {
            right = output->mBuffers[1].mData;
            UInt32 right_frames = output->mBuffers[1].mDataByteSize /
                                  sizeof(float);
            if (right_frames < frames) frames = right_frames;
        }
        if (frames == UINT32_MAX) frames = 0;
        for (UInt32 i = 0; i < frames; i++) {
            float value = 0.0f;
            if (read < written) {
                value = mic_ring[read & MIC_RING_MASK][0];
                read++;
            }
            if (left) left[i] = value;
            if (right) right[i] = value;
        }
    }
    atomic_store_explicit(&mic_consumed, read, memory_order_relaxed);
    return noErr;
}

static void build_setup_report(uint8_t report[78],
                               bool speaker_enabled,
                               bool microphone_enabled) {
    memset(report, 0, 78);
    bool audio_enabled = speaker_enabled || microphone_enabled;
    report[0] = 0x11;
    report[1] = 0xc0; // Bluetooth output mode flags used by the DS4 audio POC.
    // 0xA0 preserves the DS4's normal button/input reports. 0xA2 can
    // suppress input on genuine CUH-ZCT2 controllers during audio streaming.
    report[2] = microphone_enabled ? 0xa1 :
                (speaker_enabled ? 0xa0 : 0x00);
    report[3] = audio_enabled ? 0xf3 : 0xf0;
    report[8] = 0xff; // light bar red (also makes the setup report visible).
    report[21] = speaker_enabled ? 0x50 : 0; // left headphone volume
    report[22] = speaker_enabled ? 0x50 : 0; // right headphone volume
    report[23] = microphone_enabled ? 0x40 : 0; // microphone gain
    report[24] = speaker_enabled ? 0x50 : 0; // speaker volume
    write_crc_le(report + 74, report_crc(report, 74));
}

static void build_stream_report(uint8_t report[DS4_STREAM_BYTES],
                                uint16_t counter,
                                uint8_t route,
                                const uint8_t *frames,
                                size_t frame_bytes,
                                bool microphone_enabled) {
    memset(report, 0, DS4_STREAM_BYTES);
    report[0] = DS4_STREAM_REPORT;
    report[1] = 0x40;
    // A0 keeps ordinary controller reports alive during speaker-only audio;
    // A1 selects the inbound microphone lane during full duplex.
    report[2] = microphone_enabled ? 0xa1 : 0xa0;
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
    build_setup_report(setup, true, false);
    if (setup[0] != 0x11 ||
        read_crc_le(setup + 74) != report_crc(setup, 74)) {
        fprintf(stderr, "setup report check failed\n");
        return false;
    }
    build_setup_report(setup, false, true);
    if (setup[2] != 0xa1 || setup[23] != 0x40 ||
        read_crc_le(setup + 74) != report_crc(setup, 74)) {
        fprintf(stderr, "microphone setup report check failed\n");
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
                        (size_t)frame_bytes * SBC_FRAMES_PER_REPORT, true);
    if (report[0] != DS4_STREAM_REPORT || report[3] != 0x34 ||
        report[4] != 0x12 || report[2] != 0xa1 ||
        report[5] != DS4_ROUTE_HEADPHONES ||
        read_crc_le(report + DS4_STREAM_CRC_OFFSET) !=
            report_crc(report, DS4_STREAM_CRC_OFFSET)) {
        fprintf(stderr, "stream report check failed\n");
        return false;
    }

    SBC_ENC_PARAMS mic_encoder;
    memset(&mic_encoder, 0, sizeof(mic_encoder));
    mic_encoder.s16SamplingFreq = SBC_sf16000;
    mic_encoder.s16ChannelMode = SBC_MONO;
    mic_encoder.s16NumOfSubBands = SUB_BANDS_8;
    mic_encoder.s16NumOfBlocks = SBC_BLOCK_0;
    mic_encoder.s16AllocationMethod = SBC_SNR;
    mic_encoder.u16BitRate = 64;
    SBC_Encoder_Init(&mic_encoder);
    int16_t mic_pcm[32] = {0};
    for (int i = 0; i < 32; i++)
        mic_pcm[i] = (int16_t)(2000.0 * sin(i * 0.4));
    uint8_t mic_frame[128] = {0};
    uint32_t mic_frame_bytes = SBC_Encode(&mic_encoder, mic_pcm, mic_frame);
    if (mic_frame_bytes < 4 || mic_frame_bytes > sizeof(mic_frame) ||
        mic_frame[0] != 0x9c) {
        fprintf(stderr, "microphone SBC test encode failed\n");
        return false;
    }

    uint8_t mic_report[270] = {0};
    mic_report[0] = 0x14;
    mic_report[1] = 0xc0;
    mic_report[2] = 0x80;
    mic_report[78] = 0x34;
    mic_report[79] = 0x12;
    mic_report[80] = 0x01;
    memcpy(mic_report + 81, mic_frame, mic_frame_bytes);
    write_crc_le(mic_report + 266,
                 ds4_mic_report_crc(mic_report, sizeof(mic_report)));
    if (!ds4_mic_validate_report(mic_report, sizeof(mic_report))) {
        fprintf(stderr, "microphone input report CRC check failed\n");
        return false;
    }
    mic_report[100] ^= 0x01;
    if (ds4_mic_validate_report(mic_report, sizeof(mic_report))) {
        fprintf(stderr, "microphone CRC corruption was not detected\n");
        return false;
    }
    mic_report[100] ^= 0x01;

    reset_microphone_decode();
    atomic_store_explicit(&mic_decode_enabled, true, memory_order_release);
    DS4MicStats stats = {0};
    size_t extracted = ds4_mic_parse_report(mic_report, sizeof(mic_report),
                                            &stats, mic_frame_received, NULL);
    uint64_t decoded = atomic_load_explicit(&mic_written, memory_order_acquire);
    if (extracted != 1 || stats.frames_sbc != 1 || mic_frames_decoded != 1 ||
        mic_decode_errors != 0 || decoded != 32 * 3) {
        fprintf(stderr,
                "microphone decode check failed (frames=%zu decoded=%llu errors=%llu written=%llu)\n",
                extracted, (unsigned long long)mic_frames_decoded,
                (unsigned long long)mic_decode_errors,
                (unsigned long long)decoded);
        atomic_store_explicit(&mic_decode_enabled, false, memory_order_release);
        return false;
    }
    atomic_store_explicit(&mic_decode_enabled, false, memory_order_release);

    SBC_ENC_PARAMS msbc_encoder;
    memset(&msbc_encoder, 0, sizeof(msbc_encoder));
    msbc_encoder.s16SamplingFreq = SBC_sf16000;
    msbc_encoder.s16ChannelMode = SBC_MONO;
    msbc_encoder.s16NumOfSubBands = SUB_BANDS_8;
    msbc_encoder.s16NumOfBlocks = 15;
    msbc_encoder.s16AllocationMethod = SBC_LOUDNESS;
    msbc_encoder.u16BitRate = 60;
    msbc_encoder.Format = SBC_FORMAT_MSBC;
    SBC_Encoder_Init(&msbc_encoder);
    int16_t msbc_pcm[120] = {0};
    for (int i = 0; i < 120; i++)
        msbc_pcm[i] = (int16_t)(2000.0 * sin(i * 0.2));
    uint8_t msbc_frame[128] = {0};
    uint32_t msbc_frame_bytes = SBC_Encode(&msbc_encoder, msbc_pcm,
                                           msbc_frame);
    if (msbc_frame_bytes != 57 || msbc_frame[0] != 0xad) {
        fprintf(stderr, "mSBC test encode failed (%u bytes)\n",
                msbc_frame_bytes);
        return false;
    }
    // The mSBC CRC covers the two reserved header bytes and the four scale
    // factor bytes with the SBC CRC-8 polynomial.
    uint8_t msbc_crc = 0x0f;
    static const size_t crc_bytes[] = {1, 2, 4, 5, 6, 7};
    for (size_t c = 0; c < sizeof(crc_bytes) / sizeof(crc_bytes[0]); c++) {
        uint8_t byte = msbc_frame[crc_bytes[c]];
        for (int bit = 7; bit >= 0; bit--) {
            uint8_t feedback = (uint8_t)(((msbc_crc >> 7) & 1) ^
                                         ((byte >> bit) & 1));
            msbc_crc <<= 1;
            if (feedback) msbc_crc ^= 0x1d;
        }
    }
    msbc_frame[3] = msbc_crc;

    uint8_t msbc_report[142] = {0};
    msbc_report[0] = 0x12;
    msbc_report[2] = 0x80;
    msbc_report[5] = 0x01;
    memcpy(msbc_report + 6, msbc_frame, msbc_frame_bytes);
    write_crc_le(msbc_report + 138,
                 ds4_mic_report_crc(msbc_report, sizeof(msbc_report)));

    reset_microphone_decode();
    atomic_store_explicit(&mic_decode_enabled, true, memory_order_release);
    DS4MicStats msbc_stats = {0};
    extracted = ds4_mic_parse_report(msbc_report, sizeof(msbc_report),
                                     &msbc_stats, mic_frame_received, NULL);
    uint64_t msbc_decoded = atomic_load_explicit(&mic_written,
                                                 memory_order_acquire);
    if (extracted != 1 || msbc_stats.frames_msbc != 1 ||
        mic_frames_decoded != 1 || mic_decode_errors != 0 ||
        msbc_decoded != 120 * 3) {
        fprintf(stderr,
                "mSBC decode check failed (frames=%zu decoded=%llu errors=%llu written=%llu)\n",
                extracted, (unsigned long long)mic_frames_decoded,
                (unsigned long long)mic_decode_errors,
                (unsigned long long)msbc_decoded);
        atomic_store_explicit(&mic_decode_enabled, false, memory_order_release);
        return false;
    }
    atomic_store_explicit(&mic_decode_enabled, false, memory_order_release);

    printf("DS4 packet tests: ok; speaker SBC frame %u bytes, stream report %u bytes, mic resampled samples %llu/%llu (SBC/mSBC)\n",
           frame_bytes, DS4_STREAM_BYTES, (unsigned long long)decoded,
           (unsigned long long)msbc_decoded);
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

static void input_report_received(void *context,
                                  IOReturn result,
                                  void *sender,
                                  IOHIDReportType type,
                                  uint32_t report_id,
                                  uint8_t *report,
                                  CFIndex report_length) {
    (void)context;
    (void)sender;
    (void)report_id;
    if (result != kIOReturnSuccess || type != kIOHIDReportTypeInput ||
        !report || report_length <= 0) return;
    const uint8_t *data = report;
    size_t length = (size_t)report_length;
    if ((data[0] < 0x11 || data[0] > 0x19) &&
        report_id >= 0x11 && report_id <= 0x19 &&
        length < sizeof(assembled_input_report)) {
        assembled_input_report[0] = (uint8_t)report_id;
        memcpy(assembled_input_report + 1, report, length);
        data = assembled_input_report;
        length++;
    }
    if (length > DS4_MIC_REPORT_MAX) length = DS4_MIC_REPORT_MAX;
    ds4_mic_parse_report(data, length, &mic_stats, mic_frame_received, NULL);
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

    memset(hid_input_report, 0, sizeof(hid_input_report));
    IOHIDDeviceRegisterInputReportCallback(selected, hid_input_report,
                                           sizeof(hid_input_report),
                                           input_report_received, NULL);
    IOHIDDeviceScheduleWithRunLoop(selected, CFRunLoopGetCurrent(),
                                   kCFRunLoopDefaultMode);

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

typedef struct {
    IOHIDManagerRef manager;
    IOHIDDeviceRef ds4;
    AudioObjectID tap;
    AudioObjectID output;
    AudioObjectID mic_source;
    AudioObjectID mic_input;
    AudioDeviceIOProcID capture_proc;
    AudioDeviceIOProcID mic_proc;
    bool speaker_on;
    bool mic_on;
    bool capture_started;
    bool mic_started;
    bool source_ready;
    double source_at;
    uint64_t capture_base;
    SBC_ENC_PARAMS encoder;
    uint16_t counter;
    double next_send;
    double next_keepalive;
    double last_use_check;
    double speaker_idle_since;
    double mic_idle_since;
    double last_report_started;
    double stats_started;
    double max_send_ms;
    double max_cadence_error_ms;
    double min_queue_frames;
    double max_queue_frames;
    uint64_t stats_reports;
    uint64_t stats_dropped_frames;
    bool service_mode;
    uint8_t route;
} SessionState;

static bool start_speaker_capture(SessionState *session) {
    if (session->capture_started) return true;
    if (session->tap == kAudioObjectUnknown) {
        fprintf(stderr,
                "The DualShock output capture device is missing. Run driver/build.sh, then sudo driver/install.sh.\n");
        return false;
    }
    OSStatus status = AudioDeviceCreateIOProcID(session->tap, capture_input,
                                                NULL, &session->capture_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not create the BlackHole capture tap (0x%x)\n",
                (int)status);
        session->capture_proc = NULL;
        return false;
    }
    status = AudioDeviceStart(session->tap, session->capture_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not start the BlackHole capture tap (0x%x)\n",
                (int)status);
        AudioDeviceDestroyIOProcID(session->tap, session->capture_proc);
        session->capture_proc = NULL;
        return false;
    }
    session->capture_started = true;
    session->capture_base = atomic_load_explicit(&capture_written,
                                                 memory_order_acquire);
    session->source_at = 0;
    session->source_ready = false;
    return true;
}

static void stop_speaker_capture(SessionState *session) {
    if (session->capture_started) {
        AudioDeviceStop(session->tap, session->capture_proc);
        AudioDeviceDestroyIOProcID(session->tap, session->capture_proc);
        session->capture_proc = NULL;
        session->capture_started = false;
    }
    session->source_ready = false;
}

static bool start_microphone_capture(SessionState *session) {
    if (session->mic_started) return true;
    if (session->mic_source == kAudioObjectUnknown) {
        fprintf(stderr,
                "The DualShock 4 Microphone input device is missing. Run driver/build.sh, then sudo driver/install.sh.\n");
        return false;
    }
    reset_microphone_decode();
    OSStatus status = AudioDeviceCreateIOProcID(session->mic_source,
                                                microphone_output, NULL,
                                                &session->mic_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not create the virtual microphone output (0x%x)\n",
                (int)status);
        session->mic_proc = NULL;
        return false;
    }
    status = AudioDeviceStart(session->mic_source, session->mic_proc);
    if (status != noErr) {
        fprintf(stderr, "Could not start the virtual microphone output (0x%x)\n",
                (int)status);
        AudioDeviceDestroyIOProcID(session->mic_source, session->mic_proc);
        session->mic_proc = NULL;
        return false;
    }
    session->mic_started = true;
    atomic_store_explicit(&mic_decode_enabled, true, memory_order_release);
    printf("Virtual microphone active; receiving DS4 headset mic audio.\n");
    fflush(stdout);
    return true;
}

static void stop_microphone_capture(SessionState *session) {
    atomic_store_explicit(&mic_decode_enabled, false, memory_order_release);
    if (session->mic_started) {
        AudioDeviceStop(session->mic_source, session->mic_proc);
        AudioDeviceDestroyIOProcID(session->mic_source, session->mic_proc);
        session->mic_proc = NULL;
        session->mic_started = false;
    }
}

static bool send_session_setup(SessionState *session) {
    uint8_t setup[78];
    build_setup_report(setup, session->speaker_on, session->mic_on);
    return send_report(session->ds4, setup, sizeof(setup));
}

static bool set_session_mode(SessionState *session,
                             bool want_speaker,
                             bool want_mic) {
    bool old_speaker = session->speaker_on;
    bool old_mic = session->mic_on;
    if (want_speaker != old_speaker) {
        if (want_speaker) {
            if (start_speaker_capture(session)) {
                session->speaker_on = true;
            } else if (!session->service_mode) {
                return false;
            }
        } else {
            stop_speaker_capture(session);
            session->speaker_on = false;
        }
    }
    if (want_mic != old_mic) {
        if (want_mic) {
            if (start_microphone_capture(session)) {
                session->mic_on = true;
                session->mic_idle_since = 0;
            } else if (!session->service_mode) {
                return false;
            }
        } else {
            stop_microphone_capture(session);
            session->mic_on = false;
            session->mic_idle_since = 0;
        }
    }
    if (session->speaker_on == old_speaker && session->mic_on == old_mic)
        return true;

    if (session->speaker_on) {
        session->next_send = uptime_seconds();
        session->last_report_started = 0;
    }
    if (session->mic_on) session->next_keepalive = uptime_seconds() + 1.0;

    printf("DS4 audio mode: speaker %s, microphone %s.\n",
           session->speaker_on ? "on" : "off",
           session->mic_on ? "on" : "off");
    fflush(stdout);
    return send_session_setup(session);
}

static int run_session(uint8_t route,
                       bool initial_speaker,
                       bool initial_microphone,
                       bool service_mode) {
    SessionState session;
    memset(&session, 0, sizeof(session));
    session.route = route;
    session.service_mode = service_mode;
    session.tap = device_for_uid(capture_tap_uid);
    session.output = device_for_uid(capture_output_uid);
    session.mic_source = device_for_uid(mic_source_uid);
    session.mic_input = device_for_uid(mic_input_uid);
    session.min_queue_frames = INFINITY;
    configure_sbc(&session.encoder);

    if (!service_mode) {
        if (initial_speaker &&
            (session.tap == kAudioObjectUnknown ||
             session.output == kAudioObjectUnknown)) {
            fprintf(stderr,
                    "The DualShock audio device is not installed. Run driver/build.sh, then sudo driver/install.sh; choose it as the Mac's sound output.\n");
            return 1;
        }
        if (initial_microphone && session.mic_source == kAudioObjectUnknown) {
            fprintf(stderr,
                    "The DualShock 4 Microphone input is not installed. Run driver/build.sh, then sudo driver/install.sh.\n");
            return 1;
        }
    }

    session.ds4 = open_ds4(&session.manager);
    if (!session.ds4) return 1;

    signal(SIGINT, stop_on_signal);
    signal(SIGTERM, stop_on_signal);

    if (!set_session_mode(&session, initial_speaker, initial_microphone)) {
        stop_microphone_capture(&session);
        stop_speaker_capture(&session);
        IOHIDDeviceClose(session.ds4, kIOHIDOptionsTypeNone);
        CFRelease(session.ds4);
        CFRelease(session.manager);
        return 1;
    }

    double started = uptime_seconds();
    session.next_send = started;
    session.next_keepalive = started + 1.0;
    session.last_use_check = started;
    session.stats_started = started;
    session.max_send_ms = 0;
    session.max_cadence_error_ms = 0;
    session.min_queue_frames = INFINITY;
    session.max_queue_frames = 0;
    session.stats_reports = 0;
    session.stats_dropped_frames = 0;
    session.last_report_started = 0;

    printf("DS4 audio session started (speaker target: %s). Ctrl-C stops.\n",
           route == DS4_ROUTE_HEADPHONES ? "headphones" : "speaker");
    fflush(stdout);

    uint8_t frames[DS4_AUDIO_BYTES];
    uint8_t report[DS4_STREAM_BYTES];
    int result = 0;

    while (!stopped) {
        double now = uptime_seconds();
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);

        if (service_mode && now - session.last_use_check >= 0.25) {
            session.last_use_check = now;
            bool speaker_use = audio_device_in_use(session.output);
            bool mic_use = audio_device_in_use(session.mic_input);
            bool want_speaker = session.speaker_on;
            bool want_mic = session.mic_on;

            if (session.speaker_on) {
                if (speaker_use) {
                    session.speaker_idle_since = 0;
                } else if (!session.speaker_idle_since) {
                    session.speaker_idle_since = now;
                } else if (now - session.speaker_idle_since >= 2.0) {
                    printf("Audio output idle for 2 seconds; stopping speaker stream.\n");
                    fflush(stdout);
                    want_speaker = false;
                    session.speaker_idle_since = 0;
                }
            } else if (speaker_use) {
                want_speaker = true;
            }

            if (session.mic_on) {
                if (mic_use) {
                    session.mic_idle_since = 0;
                } else if (!session.mic_idle_since) {
                    session.mic_idle_since = now;
                } else if (now - session.mic_idle_since >= 2.0) {
                    printf("Microphone input idle for 2 seconds; stopping DS4 mic capture.\n");
                    fflush(stdout);
                    want_mic = false;
                    session.mic_idle_since = 0;
                }
            } else if (mic_use && session.mic_source != kAudioObjectUnknown) {
                want_mic = true;
            }

            if (want_speaker != session.speaker_on ||
                want_mic != session.mic_on) {
                if (!set_session_mode(&session, want_speaker, want_mic)) {
                    result = 1;
                    break;
                }
            }
        }

        if (!session.speaker_on && !session.mic_on) break;

        double wake = now + 0.002;
        if (service_mode && session.last_use_check + 0.25 < wake)
            wake = session.last_use_check + 0.25;
        if (session.stats_started + 5.0 < wake)
            wake = session.stats_started + 5.0;

        if (session.speaker_on) {
            if (!session.source_ready) {
                uint64_t written = atomic_load_explicit(&capture_written,
                                                        memory_order_acquire);
                if (written - session.capture_base >= 4096) {
                    session.source_at = (double)written - 3072.0;
                    session.source_ready = true;
                    session.next_send = now;
                } else if (now + 0.002 < wake) {
                    wake = now + 0.002;
                }
            }
            if (session.source_ready) {
                if (now >= session.next_send) {
                    uint64_t written = atomic_load_explicit(&capture_written,
                                                            memory_order_acquire);
                    double queued_frames = (double)written - session.source_at;
                    // After a scheduling pause, don't play stale audio seconds
                    // late or read samples already overwritten in the ring.
                    if (queued_frames > 12000.0) {
                        uint64_t dropped = (uint64_t)queued_frames - 3072;
                        session.source_at = (double)(written - 3072);
                        session.stats_dropped_frames += dropped;
                    }
                    size_t frame_bytes = 0;
                    if (!encode_captured_packet(&session.encoder,
                                                &session.source_at,
                                                frames, &frame_bytes)) {
                        written = atomic_load_explicit(&capture_written,
                                                       memory_order_acquire);
                        if ((double)written - session.source_at >=
                            CAPTURE_RING_FRAMES - 2048)
                            session.source_at = (double)(written - 3072);
                        if (now + 0.001 < wake) wake = now + 0.001;
                    } else {
                        double report_started = uptime_seconds();
                        if (session.last_report_started) {
                            double cadence_error_ms =
                                fabs((report_started -
                                      session.last_report_started) - 0.016) *
                                1000.0;
                            if (cadence_error_ms > session.max_cadence_error_ms)
                                session.max_cadence_error_ms = cadence_error_ms;
                        }
                        session.last_report_started = report_started;
                        build_stream_report(report, session.counter, route,
                                            frames, frame_bytes,
                                            session.mic_on);
                        session.counter += SBC_FRAMES_PER_REPORT;
                        double send_started = uptime_seconds();
                        if (!send_report(session.ds4, report, sizeof(report))) {
                            result = 1;
                            break;
                        }
                        double send_ms =
                            (uptime_seconds() - send_started) * 1000.0;
                        if (send_ms > session.max_send_ms)
                            session.max_send_ms = send_ms;
                        double queue_frames =
                            (double)atomic_load_explicit(&capture_written,
                                                         memory_order_acquire) -
                            session.source_at;
                        if (queue_frames < session.min_queue_frames)
                            session.min_queue_frames = queue_frames;
                        if (queue_frames > session.max_queue_frames)
                            session.max_queue_frames = queue_frames;
                        session.stats_reports++;
                        session.next_send += 0.016;
                        double after_send = uptime_seconds();
                        if (session.next_send < after_send - 0.016)
                            session.next_send = after_send + 0.016;
                        now = after_send;
                    }
                } else if (session.next_send < wake) {
                    wake = session.next_send;
                }
            }
        } else if (session.mic_on) {
            if (now >= session.next_keepalive) {
                if (!send_session_setup(&session)) {
                    result = 1;
                    break;
                }
                session.next_keepalive = now + 1.0;
            } else if (session.next_keepalive < wake) {
                wake = session.next_keepalive;
            }
        }

        now = uptime_seconds();
        if (now - session.stats_started >= 5.0) {
            if (session.speaker_on) {
                fprintf(stderr,
                        "Audio timing: %llu reports/5s; max HID send %.2f ms; max packet cadence deviation %.2f ms; capture queue %.0f-%.0f frames; skipped %.0f ms of stale audio\n",
                        (unsigned long long)session.stats_reports,
                        session.max_send_ms, session.max_cadence_error_ms,
                        session.min_queue_frames, session.max_queue_frames,
                        session.stats_dropped_frames * 1000.0 / 48000.0);
                session.max_send_ms = 0;
                session.max_cadence_error_ms = 0;
                session.min_queue_frames = INFINITY;
                session.max_queue_frames = 0;
                session.stats_reports = 0;
                session.stats_dropped_frames = 0;
            }
            if (session.mic_on) {
                uint64_t written = atomic_load_explicit(&mic_written,
                                                        memory_order_acquire);
                uint64_t consumed = atomic_load_explicit(&mic_consumed,
                                                         memory_order_relaxed);
                fprintf(stderr,
                        "Microphone: reports %llu (crc ok %llu), audio reports %llu, frames %llu (mSBC %llu, SBC %llu), decoded %llu, errors %llu, virtual buffer %.1f ms\n",
                        (unsigned long long)mic_stats.reports_seen,
                        (unsigned long long)mic_stats.reports_crc_ok,
                        (unsigned long long)mic_stats.audio_reports,
                        (unsigned long long)mic_stats.frames_seen,
                        (unsigned long long)mic_stats.frames_msbc,
                        (unsigned long long)mic_stats.frames_sbc,
                        (unsigned long long)mic_frames_decoded,
                        (unsigned long long)mic_decode_errors,
                        written >= consumed ?
                            (double)(written - consumed) * 1000.0 /
                                VIRTUAL_SAMPLE_RATE : 0.0);
                memset(&mic_stats, 0, sizeof(mic_stats));
                mic_frames_decoded = 0;
                mic_decode_errors = 0;
            }
            session.stats_started = now;
        }
        if (session.stats_started + 5.0 < wake)
            wake = session.stats_started + 5.0;

        double timeout = wake - uptime_seconds();
        if (timeout < 0) timeout = 0;
        if (timeout > 0.002) timeout = 0.002;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, timeout, false);
    }

    stop_microphone_capture(&session);
    stop_speaker_capture(&session);
    IOHIDDeviceClose(session.ds4, kIOHIDOptionsTypeNone);
    CFRelease(session.ds4);
    CFRelease(session.manager);
    return result;
}

static int serve(uint8_t route) {
    signal(SIGINT, stop_on_signal);
    signal(SIGTERM, stop_on_signal);
    printf("DS4 audio service ready; waiting for the virtual output or microphone to be used.\n");
    fflush(stdout);

    bool was_active = false;
    while (!stopped) {
        AudioObjectID output = device_for_uid(capture_output_uid);
        AudioObjectID mic_input = device_for_uid(mic_input_uid);
        bool speaker_use = output != kAudioObjectUnknown &&
                           audio_device_in_use(output);
        bool mic_use = mic_input != kAudioObjectUnknown &&
                       audio_device_in_use(mic_input);
        if (!speaker_use && !mic_use) {
            if (was_active) {
                printf("Audio output and microphone idle.\n");
                fflush(stdout);
                was_active = false;
            }
        } else {
            if (!was_active) {
                printf("%s active; starting DS4 audio session.\n",
                       speaker_use && mic_use ? "Audio output and microphone" :
                       (speaker_use ? "Audio output" : "Microphone input"));
                fflush(stdout);
            }
            was_active = true;
            int result = run_session(route, speaker_use, mic_use, true);
            if (result && !stopped)
                fprintf(stderr, "DS4 audio session ended; will retry when audio is active.\n");
            was_active = false;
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
    build_setup_report(setup, true, false);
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
        build_stream_report(report, counter, route, frames, used, false);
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
            return run_session(route, true, false, false);
        }
        if (argc >= 2 && strcmp(argv[1], "mic") == 0)
            return run_session(DS4_ROUTE_HEADPHONES, false, true, false);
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
        fprintf(stderr, "Usage: %s selftest | tone [seconds] [headphones|speaker] | stream [headphones|speaker] | mic | serve [headphones|speaker]\n",
                argv[0]);
        return 2;
    }
}
