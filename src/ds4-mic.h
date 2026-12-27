#ifndef DS4_MIC_H
#define DS4_MIC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    DS4_MIC_REPORT_MAX = 547,
    DS4_MIC_FRAME_MAX = 128,
};

typedef void (*DS4MicFrameCallback)(void *context,
                                    uint16_t frame_number,
                                    const uint8_t *frame,
                                    size_t frame_bytes);

typedef struct {
    uint64_t reports_seen;
    uint64_t reports_crc_ok;
    uint64_t audio_reports;
    uint64_t frames_seen;
    uint64_t frames_sbc;
    uint64_t frames_msbc;
} DS4MicStats;

uint32_t ds4_mic_report_crc(const uint8_t *report, size_t length);
bool ds4_mic_validate_report(const uint8_t *report, size_t length);
size_t ds4_mic_parse_report(const uint8_t *report,
                            size_t length,
                            DS4MicStats *stats,
                            DS4MicFrameCallback callback,
                            void *context);

#endif
