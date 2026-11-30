#include "earq_dsp.h"
#include <stdlib.h>
#include <math.h>

/* Stub implementation so everything links; real DSP lands in dsp_engine. */

struct earq_chain { earq_chain_desc desc; double sample_rate; };
struct earq_engine { double sample_rate; uint32_t max_frames; };

earq_status earq_chain_validate(const earq_chain_desc *desc, double sample_rate) {
    if (!desc || !(sample_rate > 0) || desc->band_count > EARQ_MAX_BANDS) return EARQ_ERR_INVALID;
    uint32_t l = 0, r = 0;
    for (uint32_t i = 0; i < desc->band_count; i++) {
        if (!desc->bands[i].enabled) continue;
        if (desc->bands[i].channel != EARQ_CH_RIGHT) l++;
        if (desc->bands[i].channel != EARQ_CH_LEFT) r++;
    }
    if (l > EARQ_MAX_BANDS_PER_CHANNEL || r > EARQ_MAX_BANDS_PER_CHANNEL) return EARQ_ERR_INVALID;
    return EARQ_OK;
}
earq_chain *earq_chain_create(const earq_chain_desc *desc, double sample_rate) {
    if (earq_chain_validate(desc, sample_rate) != EARQ_OK) return NULL;
    earq_chain *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->desc = *desc; c->sample_rate = sample_rate;
    return c;
}
void earq_chain_destroy(earq_chain *chain) { free(chain); }
earq_engine *earq_engine_create(double sample_rate, uint32_t max_frames) {
    earq_engine *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->sample_rate = sample_rate; e->max_frames = max_frames;
    return e;
}
void earq_engine_destroy(earq_engine *engine) { free(engine); }
earq_status earq_engine_set_sample_rate(earq_engine *engine, double sr) {
    if (!engine || !(sr > 0)) return EARQ_ERR_INVALID;
    engine->sample_rate = sr; return EARQ_OK;
}
earq_status earq_engine_publish(earq_engine *engine, uint32_t slot, earq_chain *chain) {
    (void)engine; (void)slot; earq_chain_destroy(chain); return EARQ_ERR_NOT_IMPLEMENTED;
}
earq_status earq_engine_set_state(earq_engine *engine, uint32_t state, double ms) {
    (void)engine; (void)state; (void)ms; return EARQ_ERR_NOT_IMPLEMENTED;
}
uint32_t earq_engine_reclaim(earq_engine *engine) { (void)engine; return 0; }
void earq_engine_render(earq_engine *engine, const float *in_l, const float *in_r,
                        float *out_l, float *out_r, uint32_t frames) {
    (void)engine;
    for (uint32_t i = 0; i < frames; i++) {
        out_l[i] = in_l ? in_l[i] : 0.f;
        out_r[i] = in_r ? in_r[i] : 0.f;
    }
}
earq_status earq_tone_start_sweep(earq_engine *e, const earq_sweep_params *p, uint64_t id) {
    (void)e; (void)p; (void)id; return EARQ_ERR_NOT_IMPLEMENTED;
}
earq_status earq_tone_start_audition(earq_engine *e, const earq_audition_params *p, uint64_t id) {
    (void)e; (void)p; (void)id; return EARQ_ERR_NOT_IMPLEMENTED;
}
earq_status earq_tone_stop(earq_engine *e) { (void)e; return EARQ_OK; }
bool earq_tone_active(const earq_engine *e) { (void)e; return false; }
double earq_tone_current_hz(const earq_engine *e) { (void)e; return 0.0; }
earq_status earq_tone_mark(earq_engine *e, bool is_peak, double *out) {
    (void)e; (void)is_peak; if (out) *out = 0.0; return EARQ_ERR_NOT_IMPLEMENTED;
}
double earq_engine_read_peak(earq_engine *e) { (void)e; return 0.0; }
bool earq_engine_clipped(const earq_engine *e) { (void)e; return false; }
double earq_curve_db(const earq_chain_desc *d, earq_channel ch, double f, double sr) {
    (void)ch; (void)f; (void)sr; return d ? d->preamp_db : 0.0;
}
double earq_curve_peak_db(const earq_chain_desc *d, earq_channel ch, double sr) {
    (void)ch; (void)sr; return d ? d->preamp_db : 0.0;
}
const char *earq_dsp_version(void) { return "0.0.0-stub"; }
