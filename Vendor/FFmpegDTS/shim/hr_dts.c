// Hi-Res Player DTS decoder shim over FFmpeg (LGPL-2.1+). See Vendor/FFmpegDTS/NOTICE.md.
#include "hr_dts.h"

#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/mem.h>
#include <libavutil/avutil.h>
#include <stdio.h>
#include <string.h>

struct HRDTSDecoder {
    AVCodecContext *ctx;
    AVCodecParserContext *parser;
    AVPacket *pkt;
    AVFrame *frame;
    float *fifo[HR_DTS_MAX_CHANNELS];
    int cap, start, end;          // queued frames are [start, end)
    int channels, rate, frame_samples, errors;
};

static void close_codec(HRDTSDecoder *d) {
    if (d->parser) { av_parser_close(d->parser); d->parser = NULL; }
    avcodec_free_context(&d->ctx);
}

static int open_codec(HRDTSDecoder *d) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_DTS);
    if (!codec) return AVERROR_DECODER_NOT_FOUND;
    d->ctx = avcodec_alloc_context3(codec);
    if (!d->ctx) return AVERROR(ENOMEM);
    int ret = avcodec_open2(d->ctx, codec, NULL);
    if (ret < 0) return ret;
    d->parser = av_parser_init(AV_CODEC_ID_DTS);
    return d->parser ? 0 : AVERROR(ENOMEM);
}

HRDTSDecoder *hr_dts_create(void) {
    HRDTSDecoder *d = av_mallocz(sizeof(*d));
    if (!d) return NULL;
    d->pkt = av_packet_alloc();
    d->frame = av_frame_alloc();
    if (!d->pkt || !d->frame || open_codec(d) < 0) { hr_dts_destroy(d); return NULL; }
    return d;
}

void hr_dts_destroy(HRDTSDecoder *d) {
    if (!d) return;
    close_codec(d);
    av_packet_free(&d->pkt);
    av_frame_free(&d->frame);
    for (int c = 0; c < HR_DTS_MAX_CHANNELS; c++) av_freep(&d->fifo[c]);
    av_free(d);
}

void hr_dts_reset(HRDTSDecoder *d) {
    // A fresh parser forgets partial frames; flushing the decoder forgets its overlap state.
    if (d->parser) av_parser_close(d->parser);
    d->parser = av_parser_init(AV_CODEC_ID_DTS);
    if (d->ctx) avcodec_flush_buffers(d->ctx);
    d->start = d->end = 0;
}

static int reserve(HRDTSDecoder *d, int extra) {
    if (d->start > 0 && d->end + extra > d->cap) {
        int n = d->end - d->start;
        for (int c = 0; c < HR_DTS_MAX_CHANNELS; c++)
            if (d->fifo[c]) memmove(d->fifo[c], d->fifo[c] + d->start, (size_t)n * sizeof(float));
        d->start = 0; d->end = n;
    }
    if (d->end + extra <= d->cap) return 0;
    int cap = d->cap ? d->cap : 8192;
    while (cap < d->end + extra) cap *= 2;
    for (int c = 0; c < HR_DTS_MAX_CHANNELS; c++) {
        float *p = av_realloc(d->fifo[c], (size_t)cap * sizeof(float));
        if (!p) return AVERROR(ENOMEM);
        d->fifo[c] = p;
    }
    d->cap = cap;
    return 0;
}

static int append_frame(HRDTSDecoder *d, const AVFrame *f) {
    int ch = f->ch_layout.nb_channels;
    if (ch <= 0) return 0;
    if (ch > HR_DTS_MAX_CHANNELS) ch = HR_DTS_MAX_CHANNELS;
    if (d->channels && ch != d->channels) return 0;  // mid-stream layout change: drop, keep the graph stable
    int n = f->nb_samples;
    int ret = reserve(d, n);
    if (ret < 0) return ret;
    for (int c = 0; c < ch; c++) {
        float *dst = d->fifo[c] + d->end;
        switch (f->format) {
        case AV_SAMPLE_FMT_FLTP:
            memcpy(dst, f->extended_data[c], (size_t)n * sizeof(float));
            break;
        case AV_SAMPLE_FMT_S32P: {
            const int32_t *s = (const int32_t *)f->extended_data[c];
            for (int i = 0; i < n; i++) dst[i] = (float)s[i] * (1.0f / 2147483648.0f);
            break;
        }
        case AV_SAMPLE_FMT_S16P: {
            const int16_t *s = (const int16_t *)f->extended_data[c];
            for (int i = 0; i < n; i++) dst[i] = (float)s[i] * (1.0f / 32768.0f);
            break;
        }
        default:
            return AVERROR_PATCHWELCOME;
        }
    }
    d->channels = ch;
    d->rate = f->sample_rate;
    d->frame_samples = n;
    d->end += n;
    return 0;
}

static int decode_packet(HRDTSDecoder *d, const uint8_t *data, int size) {
    d->pkt->data = (uint8_t *)data;
    d->pkt->size = size;
    int ret = avcodec_send_packet(d->ctx, d->pkt);
    if (ret == AVERROR_INVALIDDATA) { d->errors++; return 0; }
    if (ret < 0 && ret != AVERROR(EAGAIN)) return ret;
    for (;;) {
        ret = avcodec_receive_frame(d->ctx, d->frame);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) return 0;
        if (ret == AVERROR_INVALIDDATA) { d->errors++; return 0; }
        if (ret < 0) return ret;
        ret = append_frame(d, d->frame);
        av_frame_unref(d->frame);
        if (ret < 0) return ret;
    }
}

int hr_dts_push(HRDTSDecoder *d, const uint8_t *data, int size) {
    int flushing = (data == NULL || size <= 0);
    do {
        uint8_t *out = NULL;
        int outSize = 0;
        int used = av_parser_parse2(d->parser, d->ctx, &out, &outSize,
                                    flushing ? NULL : data, flushing ? 0 : size,
                                    AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
        if (used < 0) return used;
        if (!flushing) { data += used; size -= used; }
        if (outSize > 0) {
            int ret = decode_packet(d, out, outSize);
            if (ret < 0) return ret;
        } else if (flushing) {
            break;
        }
    } while (flushing || size > 0);
    return 0;
}

int hr_dts_available(const HRDTSDecoder *d) { return d->end - d->start; }

int hr_dts_pull(HRDTSDecoder *d, float *const *planes, int channels, int max_frames) {
    int n = d->end - d->start;
    if (n > max_frames) n = max_frames;
    if (n <= 0) return 0;
    for (int c = 0; c < channels; c++) {
        if (c < d->channels) memcpy(planes[c], d->fifo[c] + d->start, (size_t)n * sizeof(float));
        else memset(planes[c], 0, (size_t)n * sizeof(float));
    }
    d->start += n;
    return n;
}

int hr_dts_skip(HRDTSDecoder *d, int frames) {
    int n = d->end - d->start;
    if (n > frames) n = frames;
    if (n < 0) n = 0;
    d->start += n;
    return n;
}

int hr_dts_channels(const HRDTSDecoder *d) { return d->channels; }
int hr_dts_sample_rate(const HRDTSDecoder *d) { return d->rate; }
int hr_dts_frame_samples(const HRDTSDecoder *d) { return d->frame_samples; }
int hr_dts_error_count(const HRDTSDecoder *d) { return d->errors; }

// Built with --enable-small, so FFmpeg's own profile-name table is compiled out: name them here.
static const char *profile_name(int profile) {
    switch (profile) {
    case AV_PROFILE_DTS: return "DTS";
    case AV_PROFILE_DTS_ES: return "DTS-ES";
    case AV_PROFILE_DTS_96_24: return "DTS 96/24";
    case AV_PROFILE_DTS_HD_HRA: return "DTS-HD HRA";
    case AV_PROFILE_DTS_HD_MA: return "DTS-HD MA";
    case AV_PROFILE_DTS_EXPRESS: return "DTS Express";
    case AV_PROFILE_DTS_HD_MA_X: return "DTS:X";
    case AV_PROFILE_DTS_HD_MA_X_IMAX: return "DTS:X IMAX";
    default: return "DTS";
    }
}

const char *hr_dts_describe(const HRDTSDecoder *d, char *buf, int len) {
    if (len <= 0) return buf;
    buf[0] = 0;
    const char *profile = d->ctx ? profile_name(d->ctx->profile) : NULL;
    char layout[64] = "";
    if (d->ctx && d->ctx->ch_layout.nb_channels > 0)
        av_channel_layout_describe(&d->ctx->ch_layout, layout, sizeof(layout));
    snprintf(buf, (size_t)len, "%s%s%s", profile ? profile : "DTS", layout[0] ? " " : "", layout);
    return buf;
}

const char *hr_dts_ffmpeg_version(void) { return av_version_info(); }
