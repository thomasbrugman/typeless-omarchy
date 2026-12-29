/*
 * libopuschunk.c -- interoperable reimplementation of the "libopuschunk" helper
 * that Typeless 2.5.0 bundles at resources/lib/libopuschunk. It is the
 * continuous-encoding worker backend (chunkSessionWorker.js): the app creates a
 * session per recording and encodes every WAV chunk it receives into a
 * standalone Ogg Opus blob.
 *
 * ABI (from the x64 build):
 *   void *libopuschunk_session_create(int sample_rate, int channels,
 *                                      int bitrate, int vbr)
 *   int   libopuschunk_session_set_complexity(void *session, int complexity)
 *   int   libopuschunk_session_encode_wav_chunk(void *session, const void *wav,
 *                                                uint64_t wav_len, void *out,
 *                                                uint64_t out_capacity,
 *                                                uint64_t *out_size)
 *   void  libopuschunk_session_destroy(void *session)
 *   uint64_t libopuschunk_estimate_output_size(uint64_t wav_len, int bitrate)
 *   const char *libopuschunk_version(void)
 *
 * encode_wav_chunk return codes (same as the x64 build):
 *    0 ok
 *   -1 invalid session/arguments
 *   -2 encoder failure
 *   -3 invalid WAV header / format / sample-rate or channel mismatch
 *   -4 output buffer too small
 *   -5 Ogg muxer failure
 *   -7 session was invalidated by an earlier failure
 *
 * The x64 build keeps an Opus encoder across chunks and encodes 10 ms frames,
 * carrying an incomplete 10 ms remainder into the next chunk. This does the
 * same; each chunk is muxed independently into an Ogg Opus stream (OpusHead +
 * OpusTags + packets) just like the original.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <opus.h>
#include <opusenc.h>

#define LC_EXPORT __attribute__((visibility("default")))

#define WAV_HEADER_SIZE 44

typedef struct {
    int sample_rate;
    int channels;
    int bitrate;
    int vbr;
    int complexity;
    int valid;
    int frame_size;              /* samples per 10 ms frame (sample_rate / 100) */
    unsigned char *pending;     /* incomplete 10 ms frame from earlier chunks */
    size_t pending_bytes;
    size_t pending_cap;
} OpusChunkSession;

static uint16_t rd16(const unsigned char *p) {
    return (uint16_t)(p[0] | (p[1] << 8));
}

static uint32_t rd32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

typedef struct {
    unsigned char *data;
    size_t size;
    size_t cap;
    int failed;
} ChunkSink;

static int chunk_write_cb(void *user_data, const unsigned char *ptr, opus_int32 len) {
    ChunkSink *sink = (ChunkSink *)user_data;
    if (!sink || len < 0) return 1;
    size_t need = sink->size + (size_t)len;
    if (need > sink->cap) {
        size_t cap = sink->cap ? sink->cap : 16384;
        while (cap < need) cap *= 2;
        unsigned char *p = (unsigned char *)realloc(sink->data, cap);
        if (!p) {
            sink->failed = 1;
            return 1;
        }
        sink->data = p;
        sink->cap = cap;
    }
    if (len > 0) memcpy(sink->data + sink->size, ptr, (size_t)len);
    sink->size = need;
    return 0;
}

static int chunk_close_cb(void *user_data) {
    (void)user_data;
    return 0;
}

LC_EXPORT void *libopuschunk_session_create(int sample_rate, int channels, int bitrate, int vbr) {
    if (sample_rate <= 0 || channels <= 0 || bitrate <= 0) return NULL;
    int frames_per_10ms = sample_rate / 100;
    if (frames_per_10ms < 1 || frames_per_10ms > 960) return NULL;

    int err = 0;
    OpusEncoder *probe = opus_encoder_create(sample_rate, channels, OPUS_APPLICATION_AUDIO, &err);
    if (probe == NULL || err != OPUS_OK) {
        if (probe) opus_encoder_destroy(probe);
        return NULL;
    }
    opus_encoder_destroy(probe);

    OpusChunkSession *s = (OpusChunkSession *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->sample_rate = sample_rate;
    s->channels = channels;
    s->bitrate = bitrate;
    s->vbr = vbr ? 1 : 0;
    s->complexity = 5; /* x64 default */
    s->valid = 1;
    s->frame_size = frames_per_10ms;
    return s;
}

LC_EXPORT int libopuschunk_session_set_complexity(void *session, int complexity) {
    OpusChunkSession *s = (OpusChunkSession *)session;
    if (!s || !s->valid) return -1;
    if (complexity < 0 || complexity > 10) return -1;
    s->complexity = complexity;
    return 0;
}

LC_EXPORT void libopuschunk_session_destroy(void *session) {
    OpusChunkSession *s = (OpusChunkSession *)session;
    if (!s) return;
    free(s->pending);
    free(s);
}

static int fail_session(OpusChunkSession *s, int code) {
    s->valid = 0;
    return code;
}

LC_EXPORT int libopuschunk_session_encode_wav_chunk(void *session, const void *wav, uint64_t wav_len,
                                                    void *out, uint64_t out_capacity,
                                                    uint64_t *out_size) {
    OpusChunkSession *s = (OpusChunkSession *)session;
    if (!s) return -1;
    if (!s->valid) return -7;
    if (!wav || !out || !out_size) return fail_session(s, -1);
    if (wav_len < WAV_HEADER_SIZE) return fail_session(s, -3);

    const unsigned char *src = (const unsigned char *)wav;
    if (memcmp(src, "RIFF", 4) != 0 || memcmp(src + 8, "WAVE", 4) != 0) return fail_session(s, -3);
    if (rd16(src + 34) != 16) return fail_session(s, -3); /* 16-bit PCM only */

    int wav_channels = (int)rd16(src + 22);
    int wav_rate = (int)rd32(src + 24);
    if (wav_channels != s->channels || wav_rate != s->sample_rate) return fail_session(s, -3);

    uint64_t data_size = rd32(src + 40);
    uint64_t available = wav_len - WAV_HEADER_SIZE;
    if (data_size > available) data_size = available;

    size_t frame_bytes = (size_t)s->channels * 2u;
    size_t pcm_bytes = (size_t)(data_size / frame_bytes) * frame_bytes;

    /* Prepend the incomplete frame carried from the previous chunk. */
    size_t combined_len = s->pending_bytes + pcm_bytes;
    unsigned char *combined = NULL;
    if (combined_len > 0) {
        combined = (unsigned char *)malloc(combined_len);
        if (!combined) return fail_session(s, -2);
        if (s->pending_bytes > 0) memcpy(combined, s->pending, s->pending_bytes);
        if (pcm_bytes > 0) memcpy(combined + s->pending_bytes, src + WAV_HEADER_SIZE, pcm_bytes);
    }

    size_t total_frames = combined_len / frame_bytes;
    size_t full_frames = total_frames / (size_t)s->frame_size;
    size_t encode_samples = full_frames * (size_t)s->frame_size;
    size_t encode_bytes = encode_samples * frame_bytes;
    size_t leftover = combined_len - encode_bytes;

    /* Keep the remainder for the next chunk. */
    if (leftover > s->pending_cap) {
        unsigned char *p = (unsigned char *)realloc(s->pending, leftover);
        if (!p) {
            free(combined);
            return fail_session(s, -2);
        }
        s->pending = p;
        s->pending_cap = leftover;
    }
    if (leftover > 0) memcpy(s->pending, combined + encode_bytes, leftover);
    s->pending_bytes = leftover;

    ChunkSink sink;
    memset(&sink, 0, sizeof(sink));
    OggOpusComments *comments = ope_comments_create();
    if (!comments) {
        free(combined);
        return fail_session(s, -5);
    }
    ope_comments_add(comments, "ENCODER", "libopuschunk");

    OpusEncCallbacks callbacks;
    callbacks.write = chunk_write_cb;
    callbacks.close = chunk_close_cb;
    int err = 0;
    OggOpusEnc *enc = ope_encoder_create_callbacks(&callbacks, &sink, comments, s->sample_rate,
                                                    s->channels, 0, &err);
    if (!enc) {
        ope_comments_destroy(comments);
        free(combined);
        free(sink.data);
        return fail_session(s, -2);
    }

    ope_encoder_ctl(enc, OPE_SET_COMMENT_PADDING(0));
    ope_encoder_ctl(enc, OPUS_SET_BITRATE(s->bitrate));
    ope_encoder_ctl(enc, OPUS_SET_VBR(s->vbr));
    ope_encoder_ctl(enc, OPUS_SET_COMPLEXITY(s->complexity));
    ope_encoder_ctl(enc, OPUS_SET_EXPERT_FRAME_DURATION(OPUS_FRAMESIZE_10_MS));

    /* Always write (even zero samples) so the stream headers get initialised
     * before drain; a chunk shorter than one 10 ms frame still yields a valid
     * header-only Ogg stream, like the x64 muxer. */
    int rc = 0;
    static const opus_int16 kNoSamples[1] = {0};
    int w = ope_encoder_write(enc, encode_samples > 0 ? (const opus_int16 *)combined : kNoSamples,
                               (int)encode_samples);
    if (w != 0) rc = -2;
    if (rc == 0) ope_encoder_drain(enc);
    ope_encoder_destroy(enc);
    ope_comments_destroy(comments);
    free(combined);

    if (rc != 0 || sink.failed) {
        free(sink.data);
        return fail_session(s, rc != 0 ? rc : -5);
    }
    if (sink.size > out_capacity) {
        free(sink.data);
        return fail_session(s, -4);
    }
    if (sink.size > 0) memcpy(out, sink.data, sink.size);
    *out_size = sink.size;
    free(sink.data);
    return 0;
}

LC_EXPORT uint64_t libopuschunk_estimate_output_size(uint64_t wav_len, int bitrate) {
    double bytes_per_second = 2000.0;
    if (bitrate > 0) bytes_per_second = (double)bitrate * 0.125;
    uint64_t pcm = wav_len > WAV_HEADER_SIZE ? wav_len - WAV_HEADER_SIZE : wav_len;
    double duration = (double)pcm / 32000.0;
    if (duration < 0.02) duration = 0.02;
    double estimate = duration * bytes_per_second * 1.5;
    uint64_t bytes = (uint64_t)estimate + 8192u;
    return bytes < 8192u ? 8192u : bytes;
}

LC_EXPORT const char *libopuschunk_version(void) {
    return "libopuschunk 1.0.0";
}
