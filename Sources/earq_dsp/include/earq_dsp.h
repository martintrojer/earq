/* earq_dsp: real-time DSP engine (C11). No _Atomic types appear in this header;
 * Swift interacts only through opaque handles and functions. */
#ifndef EARQ_DSP_H
#define EARQ_DSP_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Per-channel limit (bands with channel BOTH count toward L and R). */
#define EARQ_MAX_BANDS_PER_CHANNEL 64
/* Descriptor capacity: room for 64 L-only + 64 R-only bands. Validation enforces
 * <= 64 effective bands on each of L and R. */
#define EARQ_MAX_BANDS 128

typedef enum { EARQ_BAND_PEAK = 0, EARQ_BAND_LOWSHELF = 1, EARQ_BAND_HIGHSHELF = 2 } earq_band_type;

typedef enum { EARQ_CH_BOTH = 0, EARQ_CH_LEFT = 1, EARQ_CH_RIGHT = 2 } earq_channel;

typedef struct {
    earq_band_type type;
    earq_channel channel;
    double fc_hz;
    double gain_db;
    double q;
    bool enabled;
} earq_band;

/* Chain description (built off the audio thread). */
typedef struct {
    double preamp_db;
    double tilt_db;
    bool tilt_exclude_mid;
    uint32_t band_count;
    earq_band bands[EARQ_MAX_BANDS];
} earq_chain_desc;

typedef struct earq_chain earq_chain;   /* immutable filter chain */
typedef struct earq_engine earq_engine; /* owns slots, tone generator, meters */

typedef enum { EARQ_OK = 0, EARQ_ERR_INVALID = 1, EARQ_ERR_NOT_IMPLEMENTED = 2, EARQ_ERR_BUSY = 3 } earq_status;

/* Validate all descriptors, including disabled bands. Rates: 1–768 kHz;
 * fc >= 1e-8 * sample_rate and strictly below Nyquist; Q: [0.01, 50];
 * band gain: ±60 dB; preamp/tilt: ±120 dB. At most 64 enabled bands per
 * channel (the two synthesized tilt shelves have separate capacity). */
earq_status earq_chain_validate(const earq_chain_desc *desc, double sample_rate);

/* Chain lifecycle (non-realtime). */
earq_chain *earq_chain_create(const earq_chain_desc *desc, double sample_rate);
void earq_chain_destroy(earq_chain *chain);

/* One serialized control context per engine for all calls except render and
 * the atomic peak/clip queries. Render has exactly one consumer. Destroy and
 * set_sample_rate require quiesced IO; a successful rate change rebuilds both
 * slots, reinitializes render state and cancels any tone/hold. Playback fades
 * in on resume without waiting for the new filter state to settle. */
earq_engine *earq_engine_create(double sample_rate, uint32_t max_frames);
void earq_engine_destroy(earq_engine *engine);
earq_status earq_engine_set_sample_rate(earq_engine *engine, double sample_rate);

/* Atomic publish of a slot's chain. slot: 0 = A, 1 = B. Engine takes ownership
 * only on EARQ_OK; NULL clears a slot. Call reclaim periodically off-thread. */
earq_status earq_engine_publish(earq_engine *engine, uint32_t slot, earq_chain *chain);

/* Publish both slots, selection, and level-match trims as one RT snapshot.
 * Passing a slot's current pointer keeps it, NULL clears it; new pointers
 * are owned by the engine only on success. Gains must be in [0, 1].
 * Disabled matching preserves legacy Off (last selected program's preamp).
 * Matching affects music only, not pinned test tones. */
typedef struct {
    uint32_t state; /* 0 = A, 1 = B, 2 = Off */
    double crossfade_ms;
    bool level_match;
    double a_gain, b_gain, off_gain;
} earq_music_mix;
earq_status earq_engine_publish_pair(earq_engine *engine, earq_chain *a, earq_chain *b, earq_music_mix mix);
/* Control context only: the preamp Off uses when level matching is disabled. */
double earq_engine_retained_bypass_gain(const earq_engine *engine);
/* Select state: 0 = A, 1 = B, 2 = Off (flat with last selected preamp).
 * Positive crossfade_ms warms changed filter state if needed (up to 2 s),
 * then fades linearly. Zero switches immediately. Live edits use the last
 * configured fade time. Pending music transitions wait while a tone plays. */
earq_status earq_engine_set_state(earq_engine *engine, uint32_t state, double crossfade_ms);
/* Same selection, but transition_ms applies to this switch only: the live-edit
 * fade configured by set_state is kept (e.g. an immediate switch at startup). */
earq_status earq_engine_set_state_once(earq_engine *engine, uint32_t state, double transition_ms);
/* Free retired chains not referenced by a pending or in-flight publication.
 * Can reclaim superseded chains even with IO stopped. Returns number freed. */
uint32_t earq_engine_reclaim(earq_engine *engine);

/* Real-time render of up to max_frames planar float32 frames. NULL input
 * means silence, NULL output discards that channel, in-place use allowed. */
void earq_engine_render(earq_engine *engine, const float *in_l, const float *in_r, float *out_l, float *out_r,
                        uint32_t frames);

/* Tone/sweep/audition control is sample-counted. Music ramps out over 10 ms
 * before the first tone sample (at once if it is already silent), is inaudible
 * during the run, and ramps back in after the final sample unless hold_silence
 * is set (then after the stop that releases it). Stop cuts the tone at once.
 * Burst and pulse envelopes apply after the ceiling, so boosts keep soft edges.
 * A replacement fades the outgoing burst to zero (up to 50 ms), then starts
 * the latest requested run. Its mark clock starts with its first sample.
 * Fractional-octave requests are rejected if either upper edge reaches
 * Nyquist. Total sweep duration (all loops) is limited to 300 s (fixed frequency: 2.5 s per loop). */
typedef enum {
    EARQ_SIG_SINE = 0,
    EARQ_SIG_PINK_THIRD = 1,
    EARQ_SIG_PINK_OCT = 2,
    EARQ_SIG_PINK = 3,
    EARQ_SIG_WARBLE = 4,    /* sine, +/-5% FM at 8 Hz (audiometric warble) */
    EARQ_SIG_PINK_SIXTH = 5 /* 1/6-octave pink band */
} earq_signal;

/* Pin a base at start, independently of playback. CURRENT (zero/default)
 * snapshots the selected playback state, including Off's retained preamp.
 * OFF explicitly uses unity-gain flat passthrough. */
typedef enum {
    EARQ_TONE_BASE_CURRENT = 0,
    EARQ_TONE_BASE_A = 1,
    EARQ_TONE_BASE_B = 2,
    EARQ_TONE_BASE_OFF = 3
} earq_tone_base;

typedef struct {
    earq_signal signal;
    earq_channel channel;
    double from_hz;
    double to_hz;
    double octaves_per_second;
    double level_dbfs;
    bool hold_silence;
    earq_tone_base base;
    bool pulsed;     /* 2 Hz on/off gating with soft ramps */
    uint32_t loops;  /* repeat the sweep 1..8 times (0 = 1) with 1 s silence between */
    bool has_inject; /* training: hidden fault band added to this sweep only (never music) */
    earq_band inject;
} earq_sweep_params;

earq_status earq_tone_start_sweep(earq_engine *engine, const earq_sweep_params *p, uint64_t run_id);
/* Cancels tone/hold by the next render call, without allocating. */
earq_status earq_tone_stop(earq_engine *engine);
bool earq_tone_active(const earq_engine *engine);
double earq_tone_current_hz(const earq_engine *engine);
/* Snapshot a mark at the last sample of the latest completed render buffer.
 * Unavailable before rendering, after completion, or for broadband pink.
 * The caller owns mark history and any reaction-delay correction. */
typedef struct {
    uint64_t run_id;
    bool is_peak;
    double raw_hz;
    double timestamp_ms;
} earq_mark;
earq_status earq_tone_mark_at(const earq_engine *engine, bool is_peak, earq_mark *out);
earq_status earq_tone_mark(earq_engine *engine, bool is_peak, double *out_raw_hz);

/* Audition burst: OFF-vs-ON (candidate band_a), or bracket A-vs-B (band_a vs band_b),
 * or locate-only (has_band_a = false). Finite; auto-stops to silence. */
typedef enum { EARQ_ORDER_AB = 0, EARQ_ORDER_BA = 1, EARQ_ORDER_ABAB = 2 } earq_audition_order;

typedef enum {
    EARQ_AUD_CH_BOTH = 0,
    EARQ_AUD_CH_LEFT = 1,
    EARQ_AUD_CH_RIGHT = 2,
    EARQ_AUD_CH_ALT_LR = 3
} earq_audition_channel;

typedef struct {
    double at_hz;    /* center frequency (--at) */
    bool has_band_a; /* candidate overlay A (else locate burst) */
    earq_band band_a;
    bool has_band_b; /* --vs: bracket comparison against band_b */
    earq_band band_b;
    earq_audition_order order;
    earq_audition_channel channel;
    earq_signal signal;   /* any signal except broadband PINK */
    double width_octaves; /* --width; 0 = fixed tone */
    double level_dbfs;    /* clamped to the compiled post-DSP ceiling */
    bool hold_silence;
    earq_tone_base base;
    bool pulsed;          /* 2 Hz on/off gating with soft ramps */
    double burst_seconds; /* each half: 0 = default (2.5 s; 1.5 s for alt-lr), else 0.5..6 */
} earq_audition_params;

earq_status earq_tone_start_audition(earq_engine *engine, const earq_audition_params *p, uint64_t run_id);

/* Post-EQ, pre-guard music peak (linear, reset-on-read); tone samples are not metered. */
double earq_engine_read_peak(earq_engine *engine);
/* Monotonic counts of render calls, reset by a rate change: music_clips counts
 * calls where music exceeded full scale or was non-finite; tone_limits counts
 * calls where the compiled tone ceiling limited a tone. */
uint64_t earq_engine_music_clips(const earq_engine *engine);
uint64_t earq_engine_tone_limits(const earq_engine *engine);

/* Curve evaluations include preamp. BOTH means the larger of L and R. */
double earq_curve_db(const earq_chain_desc *desc, earq_channel channel, double freq_hz, double sample_rate);
/* Max |H| across a log grid, dB (steady-state peak boost). */
double earq_curve_peak_db(const earq_chain_desc *desc, earq_channel channel, double sample_rate);
/* Evaluate both channels at each frequency (DC and Nyquist allowed). Peak
 * is optional and is taken across both channels, not only the listed points. */
earq_status earq_dsp_eval_curve(const earq_chain_desc *desc, double sample_rate, const double *frequencies,
                                size_t count, double *left_db, double *right_db, double *peak_boost_db);

const char *earq_dsp_version(void);

#ifdef __cplusplus
}
#endif
#endif

/* Real-time Core Audio IOProc boundary (C11, Apple only). */
#include "earq_io.h"
