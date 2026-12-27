#include "ds4-mic.h"

#include <string.h>

static size_t expected_report_length(uint8_t report_id) {
    switch (report_id) {
        case 0x11: return 78;
        case 0x12: return 142;
        case 0x13: return 206;
        case 0x14: return 270;
        case 0x15: return 334;
        case 0x16: return 398;
        case 0x17: return 462;
        case 0x18: return 526;
        case 0x19: return 547;
        default: return 0;
    }
}

static uint32_t crc32_update(uint32_t crc, const uint8_t *bytes, size_t length) {
    for (size_t i = 0; i < length; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++) {
            crc = (crc >> 1) ^
                  (0xedb88320u & (uint32_t)-(int32_t)(crc & 1));
        }
    }
    return crc;
}

uint32_t ds4_mic_report_crc(const uint8_t *report, size_t length) {
    if (!report || length < 4) return 0;
    const uint8_t input_transaction = 0xa1;
    uint32_t crc = crc32_update(0xffffffffu, &input_transaction, 1);
    return ~crc32_update(crc, report, length - 4);
}

bool ds4_mic_validate_report(const uint8_t *report, size_t length) {
    if (!report || length < 8) return false;
    size_t expected = expected_report_length(report[0]);
    if (!expected || length < expected) return false;
    size_t crc_at = expected - 4;
    uint32_t stored = (uint32_t)report[crc_at] |
                      ((uint32_t)report[crc_at + 1] << 8) |
                      ((uint32_t)report[crc_at + 2] << 16) |
                      ((uint32_t)report[crc_at + 3] << 24);
    return stored == ds4_mic_report_crc(report, expected);
}

static bool is_microphone_audio_target(uint8_t target) {
    return target == 0x01 || target == 0x03;
}

static int microphone_audio_offset(const uint8_t *report, size_t crc_at) {
    const size_t audio_only_offset = 3;
    const size_t state_and_audio_offset = 3 + 75;
    bool has_hid_state = (report[1] & 0x80) != 0;

    if (has_hid_state && state_and_audio_offset + 3 <= crc_at &&
        is_microphone_audio_target(report[state_and_audio_offset + 2])) {
        return (int)state_and_audio_offset;
    }
    if (audio_only_offset + 3 <= crc_at &&
        is_microphone_audio_target(report[audio_only_offset + 2])) {
        return (int)audio_only_offset;
    }
    if (state_and_audio_offset + 3 <= crc_at &&
        is_microphone_audio_target(report[state_and_audio_offset + 2])) {
        return (int)state_and_audio_offset;
    }
    return -1;
}

static size_t sbc_frame_length(const uint8_t *bytes, size_t limit, size_t offset) {
    if (offset + 4 > limit) return 0;
    const uint8_t *frame = bytes + offset;
    if (frame[0] == 0xad) return 57;
    if (frame[0] != 0x9c) return 0;

    uint8_t header = frame[1];
    unsigned subbands = (header & 1) ? 8 : 4;
    unsigned blocks = (((header >> 4) & 3) + 1) * 4;
    unsigned mode = (header >> 2) & 3;
    unsigned channels = mode == 0 ? 1 : 2;
    unsigned bitpool = frame[2];
    size_t scale = (4u * subbands * channels) / 8u;
    size_t audio_bits;
    switch (mode) {
        case 0: audio_bits = blocks * bitpool; break; // mono
        case 1: audio_bits = blocks * channels * bitpool; break; // dual
        case 2: audio_bits = blocks * bitpool; break; // stereo
        default: audio_bits = blocks * bitpool + subbands; break; // joint
    }
    return 4 + scale + (audio_bits + 7) / 8;
}

size_t ds4_mic_parse_report(const uint8_t *report,
                            size_t length,
                            DS4MicStats *stats,
                            DS4MicFrameCallback callback,
                            void *context) {
    if (stats) stats->reports_seen++;
    if (!ds4_mic_validate_report(report, length)) return 0;
    if (stats) stats->reports_crc_ok++;
    if (!(report[2] & 0x80)) return 0;

    const size_t crc_at = expected_report_length(report[0]) - 4;
    int audio_offset = microphone_audio_offset(report, crc_at);
    if (audio_offset < 0) return 0;
    size_t audio_at = (size_t)audio_offset;

    if (stats) stats->audio_reports++;
    uint16_t frame_number =
        (uint16_t)report[audio_at] |
        ((uint16_t)report[audio_at + 1] << 8);
    size_t scan = audio_at + 3;
    size_t count = 0;
    while (scan + 4 <= crc_at) {
        size_t frame_bytes = sbc_frame_length(report, crc_at, scan);
        if (!frame_bytes) {
            scan++;
            continue;
        }
        if (scan + frame_bytes > crc_at) break;
        bool msbc = report[scan] == 0xad;
        if (callback)
            callback(context, (uint16_t)(frame_number + count),
                     report + scan, frame_bytes);
        if (stats) {
            stats->frames_seen++;
            if (msbc) stats->frames_msbc++;
            else stats->frames_sbc++;
        }
        count++;
        scan += frame_bytes;
    }
    return count;
}
