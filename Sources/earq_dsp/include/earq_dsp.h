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

#define EARQ_MAX_BANDS 64

typedef enum {
    EARQ_BAND_PEAK = 0,
    EARQ_BAND_LOWSHELF = 1,
    EARQ_BAND_HIGHSHELF = 2
} earq_band_type;

typedef enum {
    EARQ_CH_BOTH = 0,
    EARQ_CH_LEFT = 1,
    EARQ_CH_RIGHT = 2
} earq_channel;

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

typedef enum {
    EARQ_OK = 0,
    EARQ_ERR_INVALID = 1,
    EARQ_ERR_NOT_IMPLEMENTED = 2,
    EARQ_ERR_BUSY = 3
} earq_status;

/* Validate a description (finite gain, 0<q<=bounded, fc<Nyquist, <=64 bands). */
earq_status earq_chain_validate(const earq_chain_desc *desc, double sample_rate);

/* Chain lifecycle (non-realtime). */
earq_chain *earq_chain_create(const earq_chain_desc *desc, double sample_rate);
void earq_chain_destroy(earq_chain *chain);

/* Engine lifecycle (non-realtime). */
earq_engine *earq_engine_create(double sample_rate, uint32_t max_frames);
void earq_engine_destroy(earq_engine *engine);
earq_status earq_engine_set_sample_rate(earq_engine *engine, double sample_rate);

/* Atomic publish of a slot's chain. slot: 0 = A, 1 = B. Engine takes ownership;
 * retired chains are reclaimed via epoch/ack (see earq_engine_reclaim). */
earq_status earq_engine_publish(earq_engine *engine, uint32_t slot, earq_chain *chain);
/* Select active state: 0 = A, 1 = B, 2 = Off (flat). Crossfade over crossfade_ms. */
earq_status earq_engine_set_state(earq_engine *engine, uint32_t state, double crossfade_ms);
/* Free retired chains the IOProc has advanced past. Returns number freed. */
uint32_t earq_engine_reclaim(earq_engine *engine);

/* Real-time render. Interleaved or non-interleaved is the caller's choice:
 * this takes non-interleaved float32 channel buffers, in place allowed. */
void earq_engine_render(earq_engine *engine,
                        const float *in_l, const float *in_r,
                        float *out_l, float *out_r, uint32_t frames);

/* Tone / sweep / audition control (sample-counted, auto-stopping). */
typedef enum {
    EARQ_SIG_SINE = 0,
    EARQ_SIG_PINK_THIRD = 1,
    EARQ_SIG_PINK_OCT = 2,
    EARQ_SIG_PINK = 3
} earq_signal;

typedef struct {
    earq_signal signal;
    earq_channel channel;
    double from_hz;
    double to_hz;
    double octaves_per_second;
    double level_dbfs;
    bool hold_silence;
} earq_sweep_params;

earq_status earq_tone_start_sweep(earq_engine *engine, const earq_sweep_params *p, uint64_t run_id);
earq_status earq_tone_stop(earq_engine *engine);
bool earq_tone_active(const earq_engine *engine);
double earq_tone_current_hz(const earq_engine *engine);
/* Records a mark against the rendered sweep clock; returns raw_hz via out param. */
earq_status earq_tone_mark(earq_engine *engine, bool is_peak, double *out_raw_hz);

/* Peak metering (post-DSP). Reset-on-read. */
double earq_engine_read_peak(earq_engine *engine); /* linear peak since last read */
bool earq_engine_clipped(const earq_engine *engine);

/* Curve evaluation (non-realtime): magnitude in dB of the combined chain at freq. */
double earq_curve_db(const earq_chain_desc *desc, earq_channel channel,
                     double freq_hz, double sample_rate);
/* Max |H| across a log grid, dB (steady-state peak boost). */
double earq_curve_peak_db(const earq_chain_desc *desc, earq_channel channel, double sample_rate);

const char *earq_dsp_version(void);

#ifdef __cplusplus
}
#endif
#endif
