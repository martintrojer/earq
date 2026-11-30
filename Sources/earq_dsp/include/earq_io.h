/* earq_io: the real-time Core Audio IOProc boundary (C11).
 *
 * The IOProc is a plain C function: no Swift runtime, no allocation, no locks. The gate and
 * the IO statistics are C11 atomics; Swift only reaches them through these functions.
 * The buffer layout is validated against every callback's AudioBufferList before any read. */
#ifndef EARQ_IO_H
#define EARQ_IO_H

#include "earq_dsp.h"

#ifdef __APPLE__
#include <CoreAudio/AudioHardware.h>

#ifdef __cplusplus
extern "C" {
#endif

#define EARQ_IO_MAX_BUFFERS 64

typedef struct earq_io earq_io;

typedef struct {
    uint64_t heartbeat;             /* IO cycles (watchdog) */
    uint64_t zero_input_cycles;     /* cycles whose captured input was all zeros (TCC heuristic) */
    uint64_t live_input_cycles;     /* cycles with any non-zero captured sample */
    uint64_t invalid_buffer_cycles; /* callbacks whose buffers did not match the validated layout */
    uint64_t rendered_cycles;       /* callbacks that ran the DSP and wrote output (progress, not arrival) */
} earq_io_stats;

/* Non-realtime. `engine` must outlive the io object. */
earq_io *_Nullable earq_io_create(earq_engine *_Nonnull engine, uint32_t max_frames);
void earq_io_destroy(earq_io *_Nullable io);

/* Channels per buffer as reported by kAudioDevicePropertyStreamConfiguration. The first two
 * channels map to L/R; a single input channel is duplicated to both sides, a single output
 * channel receives the L/R fold-down. Pass in_buffers = 0 for no input. Requires quiesced IO
 * (the IOProc stopped) and leaves the gate closed. */
earq_status earq_io_set_layout(earq_io *_Nonnull io, const uint32_t *_Nullable in_channels, uint32_t in_buffers,
                               const uint32_t *_Nullable out_channels, uint32_t out_buffers);
/* Atomic; safe from any thread. A closed gate renders silence. */
void earq_io_set_gate(earq_io *_Nonnull io, bool open);
bool earq_io_gate_open(const earq_io *_Nonnull io);
/* Atomic snapshot of the counters; safe from any thread while IO runs. */
void earq_io_read_stats(const earq_io *_Nonnull io, earq_io_stats *_Nonnull out);

/* Real-time render: one consumer. Used by the IOProc and by the simulated backend. */
void earq_io_render(earq_io *_Nonnull io, const AudioBufferList *_Nullable in, AudioBufferList *_Nullable out);

/* AudioDeviceIOProc; inClientData is the earq_io. */
OSStatus earq_io_proc(AudioObjectID inDevice, const AudioTimeStamp *_Nonnull inNow,
                      const AudioBufferList *_Nonnull inInputData, const AudioTimeStamp *_Nonnull inInputTime,
                      AudioBufferList *_Nonnull outOutputData, const AudioTimeStamp *_Nonnull inOutputTime,
                      void *_Nullable inClientData);

#ifdef __cplusplus
}
#endif
#endif /* __APPLE__ */
#endif
