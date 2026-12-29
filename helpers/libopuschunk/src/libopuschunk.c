/*
 * libopuschunk.c -- interoperable reimplementation of the "libopuschunk" helper
 * that Typeless 2.5.0 bundles at resources/lib/libopuschunk. It is the
 * continuous-encoding worker backend (chunkSessionWorker.js): the app creates a
 * session per recording and encodes every WAV chunk it receives into an Ogg
 * Opus blob.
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
 * Like the x64 build, one Opus encoder lives for the whole session, frames are
 * 10 ms (sample_rate / 100 samples), and an incomplete frame is carried into
 * the next chunk. Every chunk is muxed as its own Ogg Opus stream (BOS page
 * with OpusHead, OpusTags page, then audio pages carrying absolute granule
 * positions starting at `samples so far * 48000 / sample_rate`).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <opus.h>

#define LC_EXPORT __attribute__((visibility("default")))

#define WAV_HEADER_SIZE 44
#define MAX_PACKET_BYTES 4000
#define MUX_VENDOR "typeless-libopus/home"

typedef struct {
    unsigned char *data;
    size_t len;
} OpusPacket;

typedef struct {
    int sample_rate;
    int channels;
    int bitrate;
    int vbr;
    int complexity;
    int valid;
    int frame_size;          /* samples per channel in a 10 ms frame */
    OpusEncoder *encoder;
    unsigned char *pending; /* incomplete 10 ms frame carried to the next chunk */
    size_t pending_bytes;
    size_t pending_cap;
    uint64_t total_samples; /* per-channel samples encoded before the current chunk */
    uint32_t serial;         /* x64 starts at 0x5000 and increments per chunk */
} OpusChunkSession;

static uint16_t rd16(const unsigned char *p) {
    return (uint16_t)(p[0] | (p[1] << 8));
}

static uint32_t rd32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wr32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)(v & 0xff);
    p[1] = (unsigned char)((v >> 8) & 0xff);
    p[2] = (unsigned char)((v >> 16) & 0xff);
    p[3] = (unsigned char)((v >> 24) & 0xff);
}

/* ------------------------------------------------------------------ Ogg */
typedef struct {
    unsigned char *data;
    size_t len;
    size_t cap;
} ByteBuf;

static int buf_append(ByteBuf *b, const void *data, size_t len) {
    if (len == 0) return 0;
    if (b->len + len > b->cap) {
        size_t cap = b->cap ? b->cap : 16384;
        while (cap < b->len + len) cap *= 2;
        unsigned char *p = (unsigned char *)realloc(b->data, cap);
        if (!p) return -1;
        b->data = p;
        b->cap = cap;
    }
    memcpy(b->data + b->len, data, len);
    b->len += len;
    return 0;
}

static uint32_t g_crc_table[256];
static int g_crc_ready = 0;

static void crc_init(void) {
    if (g_crc_ready) return;
    for (int i = 0; i < 256; i++) {
        uint32_t r = (uint32_t)i << 24;
        for (int j = 0; j < 8; j++)
            r = (r & 0x80000000u) ? ((r << 1) ^ 0x04c11db7u) : (r << 1);
        g_crc_table[i] = r;
    }
    g_crc_ready = 1;
}

static uint32_t crc_update(uint32_t crc, const unsigned char *data, size_t len) {
    for (size_t i = 0; i < len; i++)
        crc = (crc << 8) ^ g_crc_table[((crc >> 24) & 0xff) ^ data[i]];
    return crc;
}

/* Writes one full Ogg page holding the given packets. headerType is 0x02 for
 * BOS, 0x04 for EOS, 0x00 otherwise. Every packet is assumed to fit on this
 * page (no continued pages). */
static int write_ogg_page(ByteBuf *out, unsigned char header_type, uint64_t granule,
                           uint32_t serial, uint32_t pageno, const OpusPacket *packets, int n) {
    if (n <= 0) return 0;
    unsigned char segs[255];
    int nsegs = 0;
    for (int i = 0; i < n; i++) {
        size_t len = packets[i].len;
        while (len >= 255) {
            if (nsegs >= 255) return -1;
            segs[nsegs++] = 255;
            len -= 255;
        }
        if (nsegs >= 255) return -1;
        segs[nsegs++] = (unsigned char)len;
    }
    unsigned char hdr[27];
    memset(hdr, 0, sizeof(hdr));
    memcpy(hdr, "OggS", 4);
    hdr[4] = 0;
    hdr[5] = header_type;
    for (int i = 0; i < 8; i++) hdr[6 + i] = (unsigned char)((granule >> (8 * i)) & 0xff);
    wr32(hdr + 14, serial);
    wr32(hdr + 18, pageno);
    /* checksum at 22..25 is zero while computing */
    hdr[26] = (unsigned char)nsegs;

    size_t start = out->len;
    if (buf_append(out, hdr, sizeof(hdr)) != 0 || buf_append(out, segs, (size_t)nsegs) != 0)
        return -1;
    for (int i = 0; i < n; i++)
        if (buf_append(out, packets[i].data, packets[i].len) != 0) return -1;

    crc_init();
    uint32_t crc = crc_update(0, out->data + start, out->len - start);
    wr32(out->data + start + 22, crc);
    return 0;
}

static int packet_segment_count(size_t len) { return (int)(len / 255) + 1; }

/* Groups audio packets into pages (<= 255 lacing segments and <= 64 KiB of
 * payload per page), setting EOS on the last page. */
static int write_ogg_pages(ByteBuf *out, uint32_t serial, uint32_t *pageno,
                            const OpusPacket *packets, int n, const uint64_t *granule) {
    int i = 0;
    while (i < n) {
        int start = i, segs = 0;
        size_t bytes = 0;
        while (i < n) {
            int s = packet_segment_count(packets[i].len);
            if (i > start && (segs + s > 255 || bytes + packets[i].len > 65536)) break;
            segs += s;
            bytes += packets[i].len;
            i++;
        }
        unsigned char type = (i == n) ? 0x04 : 0x00;
        if (write_ogg_page(out, type, granule[i - 1], serial, (*pageno)++, packets + start, i - start) != 0)
            return -1;
    }
    return 0;
}

/* Builds the OpusHead + OpusTags BOS pages. */
static int write_ogg_headers(ByteBuf *out, const OpusChunkSession *s, uint32_t serial, uint32_t *pageno) {
    unsigned char head[19];
    memcpy(head, "OpusHead", 8);
    head[8] = 1;
    head[9] = (unsigned char)s->channels;
    head[10] = 0;
    head[11] = 0;
    wr32(head + 12, (uint32_t)s->sample_rate);
    head[16] = 0;
    head[17] = 0;
    head[18] = 0;
    OpusPacket p = {head, sizeof(head)};
    if (write_ogg_page(out, 0x02, 0, serial, (*pageno)++, &p, 1) != 0) return -1;

    size_t vendor_len = strlen(MUX_VENDOR);
    size_t tags_len = 8 + 4 + vendor_len + 4;
    unsigned char *tags = (unsigned char *)malloc(tags_len);
    if (!tags) return -1;
    memcpy(tags, "OpusTags", 8);
    wr32(tags + 8, (uint32_t)vendor_len);
    memcpy(tags + 12, MUX_VENDOR, vendor_len);
    wr32(tags + 12 + vendor_len, 0); /* zero user comments */
    OpusPacket tp = {tags, tags_len};
    int rc = write_ogg_page(out, 0x00, 0, serial, (*pageno)++, &tp, 1);
    free(tags);
    return rc;
}

/* --------------------------------------------------------------- session */
LC_EXPORT void *libopuschunk_session_create(int sample_rate, int channels, int bitrate, int vbr) {
    if (sample_rate <= 0 || channels <= 0 || bitrate <= 0) return NULL;
    int frames_per_10ms = sample_rate / 100;
    if (frames_per_10ms < 1 || frames_per_10ms > 960) return NULL;

    int err = 0;
    OpusEncoder *enc = opus_encoder_create(sample_rate, channels, OPUS_APPLICATION_AUDIO, &err);
    if (enc == NULL || err != OPUS_OK) {
        if (enc) opus_encoder_destroy(enc);
        return NULL;
    }

    OpusChunkSession *s = (OpusChunkSession *)calloc(1, sizeof(*s));
    if (!s) {
        opus_encoder_destroy(enc);
        return NULL;
    }
    s->sample_rate = sample_rate;
    s->channels = channels;
    s->bitrate = bitrate;
    s->vbr = vbr ? 1 : 0;
    s->complexity = 5; /* x64 default */
    s->valid = 1;
    s->frame_size = frames_per_10ms;
    s->encoder = enc;
    s->serial = 0x5000; /* x64 initial serial */

    opus_encoder_ctl(enc, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(enc, OPUS_SET_VBR(s->vbr));
    opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(s->complexity));
    return s;
}

LC_EXPORT int libopuschunk_session_set_complexity(void *session, int complexity) {
    OpusChunkSession *s = (OpusChunkSession *)session;
    if (!s || !s->valid || !s->encoder) return -1;
    if (complexity < 0 || complexity > 10) return -1;
    if (opus_encoder_ctl(s->encoder, OPUS_SET_COMPLEXITY(complexity)) != OPUS_OK) return -2;
    s->complexity = complexity;
    return 0;
}

LC_EXPORT void libopuschunk_session_destroy(void *session) {
    OpusChunkSession *s = (OpusChunkSession *)session;
    if (!s) return;
    if (s->encoder) opus_encoder_destroy(s->encoder);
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

    /* Prepend the incomplete 10 ms frame carried from the previous chunk. */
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
    size_t leftover = total_frames - full_frames * (size_t)s->frame_size;

    if (leftover > s->pending_cap) {
        unsigned char *p = (unsigned char *)realloc(s->pending, leftover * frame_bytes);
        if (!p) {
            free(combined);
            return fail_session(s, -2);
        }
        s->pending = p;
        s->pending_cap = leftover;
    }
    if (leftover > 0) {
        memcpy(s->pending, combined + full_frames * (size_t)s->frame_size * frame_bytes,
               leftover * frame_bytes);
    }
    s->pending_bytes = leftover * frame_bytes;

    ByteBuf ogg;
    memset(&ogg, 0, sizeof(ogg));
    uint32_t serial = s->serial++;
    uint32_t pageno = 0;
    if (write_ogg_headers(&ogg, s, serial, &pageno) != 0) {
        free(combined);
        free(ogg.data);
        return fail_session(s, -5);
    }

    /* initial absolute granule position for this chunk */
    uint64_t granule;
    if (s->sample_rate > 0)
        granule = s->total_samples * 48000u / (uint64_t)s->sample_rate;
    else
        granule = 0;
    uint64_t delta = (uint64_t)s->frame_size * 48000u / (uint64_t)s->sample_rate;

    int rc = 0;
    if (full_frames > 0) {
        OpusPacket *packets = (OpusPacket *)calloc(full_frames, sizeof(*packets));
        uint64_t *granules = (uint64_t *)calloc(full_frames, sizeof(*granules));
        if (!packets || !granules) {
            free(packets);
            free(granules);
            free(combined);
            free(ogg.data);
            return fail_session(s, -5);
        }
        size_t count = 0;
        for (size_t i = 0; i < full_frames; i++) {
            unsigned char packet[MAX_PACKET_BYTES];
            const opus_int16 *pcm = (const opus_int16 *)(combined + i * (size_t)s->frame_size * frame_bytes);
            int bytes = opus_encode(s->encoder, pcm, s->frame_size, packet, (opus_int32)sizeof(packet));
            if (bytes < 0) {
                rc = -2;
                break;
            }
            unsigned char *copy = (unsigned char *)malloc((size_t)bytes);
            if (!copy) {
                rc = -5;
                break;
            }
            memcpy(copy, packet, (size_t)bytes);
            packets[count].data = copy;
            packets[count].len = (size_t)bytes;
            granule += delta;
            granules[count] = granule;
            count++;
        }
        if (rc == 0)
            if (write_ogg_pages(&ogg, serial, &pageno, packets, (int)count, granules) != 0) rc = -5;
        for (size_t i = 0; i < count; i++) free(packets[i].data);
        free(packets);
        free(granules);
        s->total_samples += (uint64_t)full_frames * (uint64_t)s->frame_size;
    }
    free(combined);

    if (rc != 0) {
        free(ogg.data);
        return fail_session(s, rc);
    }
    if (ogg.len > out_capacity) {
        free(ogg.data);
        return fail_session(s, -4);
    }
    if (ogg.len > 0) memcpy(out, ogg.data, ogg.len);
    *out_size = ogg.len;
    free(ogg.data);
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
