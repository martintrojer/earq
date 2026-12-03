#include "earq_io.h"

#ifdef __APPLE__
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int32_t buffer, channel, stride;
} io_map; /* buffer < 0: unmapped */

struct earq_io {
    earq_engine *engine;
    uint32_t max_frames;
    float *l, *r;
    /* Written only with IO quiesced (earq_io_set_layout). */
    io_map in_l, in_r, out_l, out_r;
    uint32_t in_buffers, out_buffers;
    uint32_t in_layout[EARQ_IO_MAX_BUFFERS], out_layout[EARQ_IO_MAX_BUFFERS];
    _Atomic int gate;
    _Atomic uint64_t heartbeat, zero_input, live_input, invalid_buffers, rendered;
};

earq_io *earq_io_create(earq_engine *engine, uint32_t max_frames) {
    if (!engine || !max_frames) return NULL;
    earq_io *io = calloc(1, sizeof *io);
    if (!io) return NULL;
    io->engine = engine;
    io->max_frames = max_frames;
    io->l = calloc(max_frames, sizeof(float));
    io->r = calloc(max_frames, sizeof(float));
    if (!io->l || !io->r) {
        earq_io_destroy(io);
        return NULL;
    }
    io->in_l = io->in_r = io->out_l = io->out_r = (io_map){-1, 0, 0};
    atomic_init(&io->gate, 0);
    atomic_init(&io->heartbeat, 0);
    atomic_init(&io->zero_input, 0);
    atomic_init(&io->live_input, 0);
    atomic_init(&io->invalid_buffers, 0);
    atomic_init(&io->rendered, 0);
    return io;
}

void earq_io_destroy(earq_io *io) {
    if (!io) return;
    free(io->l);
    free(io->r);
    free(io);
}

/* First two channels of a layout; *count receives how many were found (0–2). */
static void map_layout(const uint32_t *ch, uint32_t buffers, io_map out[2], unsigned *count) {
    *count = 0;
    out[0] = out[1] = (io_map){-1, 0, 0};
    for (uint32_t b = 0; b < buffers && *count < 2; ++b)
        for (uint32_t c = 0; c < ch[b] && *count < 2; ++c)
            out[(*count)++] = (io_map){(int32_t)b, (int32_t)c, (int32_t)ch[b]};
}

#define EARQ_IO_MAX_CHANNELS 4096U

earq_status earq_io_set_layout(earq_io *io, const uint32_t *in_ch, uint32_t in_buffers, const uint32_t *out_ch,
                               uint32_t out_buffers) {
    if (!io) return EARQ_ERR_INVALID;
    atomic_store_explicit(&io->gate, 0, memory_order_release);
    io->in_l = io->in_r = io->out_l = io->out_r = (io_map){-1, 0, 0};
    io->in_buffers = io->out_buffers = 0;
    if (in_buffers > EARQ_IO_MAX_BUFFERS || out_buffers > EARQ_IO_MAX_BUFFERS || (in_buffers && !in_ch) ||
        (out_buffers && !out_ch))
        return EARQ_ERR_INVALID;
    for (uint32_t b = 0; b < out_buffers; ++b)
        if (out_ch[b] > EARQ_IO_MAX_CHANNELS) return EARQ_ERR_INVALID;
    for (uint32_t b = 0; b < in_buffers; ++b)
        if (in_ch[b] > EARQ_IO_MAX_CHANNELS) return EARQ_ERR_INVALID;
    io_map m[2];
    unsigned n;
    map_layout(out_ch, out_buffers, m, &n);
    if (n == 0) return EARQ_ERR_INVALID; /* nowhere to render */
    io->out_l = m[0];
    io->out_r = m[1]; /* unmapped on mono outputs: fold-down */
    io->out_buffers = out_buffers;
    memcpy(io->out_layout, out_ch, out_buffers * sizeof *out_ch);
    if (in_buffers) {
        map_layout(in_ch, in_buffers, m, &n);
        if (n > 0) {
            io->in_l = m[0];
            io->in_r = n > 1 ? m[1] : m[0]; /* intentional mono duplication, same buffer/stride */
            io->in_buffers = in_buffers;
            memcpy(io->in_layout, in_ch, in_buffers * sizeof *in_ch);
        }
    }
    return EARQ_OK;
}

void earq_io_set_gate(earq_io *io, bool open) { atomic_store_explicit(&io->gate, open ? 1 : 0, memory_order_release); }

bool earq_io_gate_open(const earq_io *io) {
    return atomic_load_explicit(&((earq_io *)io)->gate, memory_order_acquire) != 0;
}

void earq_io_read_stats(const earq_io *io, earq_io_stats *out) {
    earq_io *m = (earq_io *)io;
    out->rendered_cycles = atomic_load_explicit(&m->rendered, memory_order_acquire);
    out->heartbeat = atomic_load_explicit(&m->heartbeat, memory_order_acquire);
    out->zero_input_cycles = atomic_load_explicit(&m->zero_input, memory_order_acquire);
    out->live_input_cycles = atomic_load_explicit(&m->live_input, memory_order_acquire);
    out->invalid_buffer_cycles = atomic_load_explicit(&m->invalid_buffers, memory_order_acquire);
}

/* The callback's list must match the validated layout exactly: buffer count, channels per
 * mapped buffer, non-null data and enough bytes for `frames` at that buffer's own stride. */
static bool layout_matches(const AudioBufferList *abl, uint32_t buffers, const uint32_t *layout) {
    if (!abl || abl->mNumberBuffers != buffers) return false;
    for (uint32_t b = 0; b < buffers; ++b)
        if (abl->mBuffers[b].mNumberChannels != layout[b]) return false;
    return true;
}

static float *mapped(const AudioBufferList *abl, io_map m, uint32_t frames) {
    if (m.buffer < 0 || m.stride <= 0) return NULL;
    const AudioBuffer *b = &abl->mBuffers[m.buffer];
    if (!b->mData || (uint64_t)b->mDataByteSize < (uint64_t)frames * (uint64_t)m.stride * sizeof(float)) return NULL;
    return (float *)b->mData + m.channel;
}

void earq_io_render(earq_io *io, const AudioBufferList *in, AudioBufferList *out) {
    atomic_fetch_add_explicit(&io->heartbeat, 1, memory_order_release);
    if (!out) return;
    for (uint32_t b = 0; b < out->mNumberBuffers; ++b)
        if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    if (!atomic_load_explicit(&io->gate, memory_order_acquire)) return;

    if (io->out_l.buffer < 0 || !layout_matches(out, io->out_buffers, io->out_layout)) {
        atomic_fetch_add_explicit(&io->invalid_buffers, 1, memory_order_relaxed);
        return;
    }
    const uint64_t out_stride_bytes = (uint64_t)(uint32_t)io->out_l.stride * sizeof(float);
    const uint32_t frames =
        out_stride_bytes ? (uint32_t)((uint64_t)out->mBuffers[io->out_l.buffer].mDataByteSize / out_stride_bytes) : 0;
    float *ol = mapped(out, io->out_l, frames);
    float *or_ = io->out_r.buffer >= 0 ? mapped(out, io->out_r, frames) : NULL;
    if (!frames || !ol || (io->out_r.buffer >= 0 && !or_)) {
        atomic_fetch_add_explicit(&io->invalid_buffers, 1, memory_order_relaxed);
        return;
    }
    const float *il = NULL, *ir = NULL;
    if (io->in_l.buffer >= 0) {
        if (layout_matches(in, io->in_buffers, io->in_layout)) {
            il = mapped(in, io->in_l, frames);
            ir = mapped(in, io->in_r, frames);
        }
        if (!il || !ir) { /* never fall back across buffers with a different stride */
            il = ir = NULL;
            atomic_fetch_add_explicit(&io->invalid_buffers, 1, memory_order_relaxed);
        }
    }
    const size_t isl = (size_t)io->in_l.stride, isr = (size_t)io->in_r.stride;
    const size_t osl = (size_t)io->out_l.stride, osr = (size_t)io->out_r.stride;
    bool live = false;
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = frames - done < io->max_frames ? frames - done : io->max_frames;
        if (il) {
            for (uint32_t f = 0; f < n; ++f) {
                float l = il[(done + f) * isl], r = ir[(done + f) * isr];
                live |= l != 0 || r != 0;
                io->l[f] = l;
                io->r[f] = r;
            }
            earq_engine_render(io->engine, io->l, io->r, io->l, io->r, n);
        } else {
            earq_engine_render(io->engine, NULL, NULL, io->l, io->r, n);
        }
        if (or_) {
            for (uint32_t f = 0; f < n; ++f) {
                ol[(done + f) * osl] = io->l[f];
                or_[(done + f) * osr] = io->r[f];
            }
        } else {
            for (uint32_t f = 0; f < n; ++f)
                ol[(done + f) * osl] = 0.5f * (io->l[f] + io->r[f]);
        }
        done += n;
    }
    if (il) atomic_fetch_add_explicit(live ? &io->live_input : &io->zero_input, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&io->rendered, 1, memory_order_release);
}

OSStatus earq_io_proc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                      const AudioTimeStamp *in_time, AudioBufferList *out, const AudioTimeStamp *out_time,
                      void *client) {
    (void)dev;
    (void)now;
    (void)in_time;
    (void)out_time;
    if (client) {
        earq_io_render((earq_io *)client, in, out);
    } else if (out) { /* no boundary to render through: silence, never stale buffer contents */
        for (uint32_t b = 0; b < out->mNumberBuffers; ++b)
            if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    }
    return 0;
}
#endif
