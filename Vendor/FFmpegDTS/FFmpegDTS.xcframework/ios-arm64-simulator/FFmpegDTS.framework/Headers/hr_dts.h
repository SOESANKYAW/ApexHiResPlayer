// Hi-Res Player DTS decoder shim: a tiny C API over FFmpeg's DTS (DCA) parser + decoder.
// Self-contained header (no FFmpeg headers), so Swift imports it as module FFmpegDTS.
#ifndef HR_DTS_H
#define HR_DTS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HR_DTS_MAX_CHANNELS 8

typedef struct HRDTSDecoder HRDTSDecoder;

/// New decoder, or NULL if FFmpeg's DTS decoder is unavailable.
HRDTSDecoder *_Nullable hr_dts_create(void);
void hr_dts_destroy(HRDTSDecoder *_Nullable d);
/// Drops all buffered input and output (after a seek).
void hr_dts_reset(HRDTSDecoder *_Nonnull d);
/// Feeds raw DTS bytes (any framing FFmpeg accepts: 14/16-bit, BE/LE). size 0 = end of stream (flushes the parser).
/// Decoded PCM is queued inside. Returns 0, or a negative FFmpeg error for a fatal error.
int hr_dts_push(HRDTSDecoder *_Nonnull d, const uint8_t *_Nullable data, int size);
/// Frames (per channel) of decoded PCM waiting to be pulled.
int hr_dts_available(const HRDTSDecoder *_Nonnull d);
/// Copies up to max_frames queued frames into `planes` (one Float32 buffer per channel, channels() of them).
/// Returns the frames copied.
int hr_dts_pull(HRDTSDecoder *_Nonnull d, float *_Nonnull const *_Nonnull planes, int channels, int max_frames);
/// Discards up to `frames` queued frames. Returns the frames discarded.
int hr_dts_skip(HRDTSDecoder *_Nonnull d, int frames);
/// Stream properties, valid once at least one frame was decoded (0 before).
int hr_dts_channels(const HRDTSDecoder *_Nonnull d);
int hr_dts_sample_rate(const HRDTSDecoder *_Nonnull d);
/// Samples per channel in the last decoded DTS frame.
int hr_dts_frame_samples(const HRDTSDecoder *_Nonnull d);
/// Frames FFmpeg rejected as corrupt (skipped).
int hr_dts_error_count(const HRDTSDecoder *_Nonnull d);
/// Writes e.g. "DTS-ES 6.1" into buf. Returns buf.
const char *_Nonnull hr_dts_describe(const HRDTSDecoder *_Nonnull d, char *_Nonnull buf, int len);
/// FFmpeg version string of the bundled build.
const char *_Nonnull hr_dts_ffmpeg_version(void);

#ifdef __cplusplus
}
#endif
#endif
