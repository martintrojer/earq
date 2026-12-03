#include "dsp_internal.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define TONE_CEILING ((double)0x1.999998p-4f) /* largest float <= 0.1 */
#define FIXED_SEED   UINT64_C(0x731d43f618a8d791)

/* Control builds a complete pinned tone; all sections except the swept
 * bandpass are prepared off-thread. Clock and segment lengths are in frames. */
typedef struct {
    eq_program variants[2];
    pink_section pink[PINK_POLES];
    double gain[TONE_NORM_POINTS];
    double from_hz, to_hz, step_oct, edge_ratio;
    uint64_t run_id, start_epoch;
    uint32_t serial, burst, gap, total, envelope;
    unsigned segment_count;
    unsigned variant[8];
    earq_channel channel[8];
    earq_signal signal;
    uint32_t pulse_period, pulse_ramp; /* 0 = continuous */
    bool sweep, hold_silence;
} tone_program;

typedef struct {
    tone_program program;
    eq_path path;
    pink_state pink;
    svf_state bp[TONE_BP_STAGES];
    double phase;
    uint32_t frame, offset;
    unsigned segment;
} tone_render;

typedef struct request {
    struct request *next;
    uint64_t epoch;
    const earq_chain *music;
    double music_gain;
    uint32_t fade;
    tone_program tone;
} request;

struct earq_engine {
    double sr;
    uint32_t max_frames;

    /* Shared: only lock-free atomics. The mailbox's exchange transfers the
     * unread request to either render or control, never both. */
    _Atomic(request *) mailbox;
    _Atomic(uint64_t) ack, clock, peak, stop_epoch, music_clips, tone_limits;

    /* Serialized control context. */
    earq_chain *slots[2], *retired;
    request *requests;
    uint64_t epoch;
    uint32_t state;
    double off_gain, fade_ms;
    bool level_match;
    double trims[3];
    tone_program tone;

    /* Render-owned; no heap pointers into any publication survive an ack. */
    eq_path paths[2];
    eq_program wanted;
    unsigned active_path;
    uint32_t wanted_fade, warm_left, fade_left, fade_total;
    bool dirty, resuming;
    tone_render playing;
    tone_program queued_tone;
    uint32_t tone_tail_left, tone_tail_length;
    /* Music gain around tones: ramps to 0 before a tone's first sample and
     * back to 1 after it ends (or its hold is released). */
    uint32_t music_level, music_ramp; /* gain = level / ramp */
    bool music_was_zero;              /* the last music sample written was silent */
};

#define MUSIC_RAMP_S 0.010

static void reset_music_ramp(earq_engine *e) {
    e->music_ramp = (uint32_t)fmax(1, round(MUSIC_RAMP_S * e->sr));
    e->music_level = e->music_ramp;
    e->music_was_zero = true;
}

static const earq_chain *selected(const earq_engine *e) { return e->state < 2 ? e->slots[e->state] : NULL; }

static void reap_requests(earq_engine *e, uint64_t ack) {
    request **p = &e->requests;
    while (*p && (*p)->epoch > ack)
        p = &(*p)->next;
    while (*p) {
        request *old = *p;
        *p = old->next;
        free(old);
    }
}

static void publish_fade(earq_engine *e, request *p, double fade_ms) {
    p->epoch = ++e->epoch;
    p->music = selected(e);
    if (p->music) {
        p->music_gain = p->music->program.gain * (e->level_match ? e->trims[e->state] : 1);
    } else {
        p->music_gain = e->level_match ? e->trims[e->state] : e->state == 2 ? e->off_gain : 1;
    }
    p->fade = (uint32_t)ceil(e->sr * (fade_ms / 1000));
    p->tone = e->tone;
    request *unread = atomic_exchange_explicit(&e->mailbox, p, memory_order_acq_rel);
    if (unread) {
        // The unread request, if any, is the previous head. Render never
        // touched it, so superseding work does not accumulate in the mailbox.
        e->requests = unread->next;
        free(unread);
    }
    p->next = e->requests;
    e->requests = p;
    reap_requests(e, atomic_load_explicit(&e->ack, memory_order_acquire));
}

static void publish(earq_engine *e, request *p) { publish_fade(e, p, e->fade_ms); }

earq_engine *earq_engine_create(double sr, uint32_t max_frames) {
    if (!valid_rate(sr) || !max_frames) return NULL;
    earq_engine *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->sr = sr;
    e->max_frames = max_frames;
    e->state = 2;
    e->fade_ms = 10;
    e->off_gain = 1;
    e->trims[0] = e->trims[1] = e->trims[2] = 1;
    e->paths[0].program.gain = e->wanted.gain = 1;
    reset_music_ramp(e);
    atomic_init(&e->mailbox, NULL);
    atomic_init(&e->ack, 0);
    atomic_init(&e->clock, 0);
    atomic_init(&e->peak, 0);
    atomic_init(&e->stop_epoch, 0);
    atomic_init(&e->music_clips, 0);
    atomic_init(&e->tone_limits, 0);
    if (!atomic_is_lock_free(&e->mailbox) || !atomic_is_lock_free(&e->ack) || !atomic_is_lock_free(&e->clock) ||
        !atomic_is_lock_free(&e->peak) || !atomic_is_lock_free(&e->stop_epoch) ||
        !atomic_is_lock_free(&e->music_clips) || !atomic_is_lock_free(&e->tone_limits)) {
        free(e);
        return NULL;
    }
    return e;
}

static uint32_t reap_chains(earq_engine *e) {
    uint32_t freed = 0;
    earq_chain **p = &e->retired;
    while (*p) {
        earq_chain *old = *p;
        // Unread superseded snapshots were dropped by publish; consumed
        // snapshots may still be in flight until their epoch is acknowledged.
        const request *r = e->requests;
        while (r && r->music != old)
            r = r->next;
        if (r) {
            p = &old->next_retired;
        } else {
            *p = old->next_retired;
            earq_chain_destroy(old);
            ++freed;
        }
    }
    return freed;
}

uint32_t earq_engine_reclaim(earq_engine *e) {
    if (!e) return 0;
    uint64_t ack = atomic_load_explicit(&e->ack, memory_order_acquire);
    reap_requests(e, ack);
    return reap_chains(e);
}

static void discard_requests(earq_engine *e) { // IO quiesced
    atomic_store_explicit(&e->mailbox, NULL, memory_order_relaxed);
    reap_requests(e, UINT64_MAX);
    reap_chains(e);
}

void earq_engine_destroy(earq_engine *e) {
    if (!e) return;
    discard_requests(e);
    earq_chain_destroy(e->slots[0]);
    earq_chain_destroy(e->slots[1]);
    free(e);
}

earq_status earq_engine_set_sample_rate(earq_engine *e, double sr) {
    if (!e || !valid_rate(sr)) return EARQ_ERR_INVALID;
    if (sr == e->sr) return EARQ_OK;
    for (unsigned i = 0; i < 2; ++i)
        if (e->slots[i] && earq_chain_validate(&e->slots[i]->desc, sr) != EARQ_OK) return EARQ_ERR_INVALID;
    request *p = malloc(sizeof *p);
    if (!p) return EARQ_ERR_BUSY;
    discard_requests(e);
    e->sr = sr;
    for (unsigned i = 0; i < 2; ++i) {
        if (!e->slots[i]) continue;
        e->slots[i]->sample_rate = sr;
        build_program(&e->slots[i]->program, &e->slots[i]->desc, sr);
    }
    e->tone = (tone_program){0};
    e->playing = (tone_render){0};
    e->queued_tone = (tone_program){0};
    e->tone_tail_left = 0;
    memset(e->paths, 0, sizeof e->paths);
    e->wanted = (eq_program){0};
    e->active_path = e->warm_left = e->fade_left = 0;
    e->dirty = false;
    e->resuming = true;
    reset_music_ramp(e);
    atomic_store_explicit(&e->clock, 0, memory_order_relaxed);
    atomic_store_explicit(&e->peak, 0, memory_order_relaxed);
    atomic_store_explicit(&e->music_clips, 0, memory_order_relaxed);
    atomic_store_explicit(&e->tone_limits, 0, memory_order_relaxed);
    publish(e, p);
    return EARQ_OK;
}

static bool valid_slot(const earq_engine *e, uint32_t slot, const earq_chain *c) {
    return !c || (c->sample_rate == e->sr && !c->retired && c != e->slots[1 - slot]);
}

static void replace_slot(earq_engine *e, uint32_t slot, earq_chain *c) {
    earq_chain *old = e->slots[slot];
    if (c == old) return;
    e->slots[slot] = c;
    if (old) {
        old->retired = true;
        old->next_retired = e->retired;
        e->retired = old;
    }
}

earq_status earq_engine_publish(earq_engine *e, uint32_t slot, earq_chain *c) {
    if (!e || slot > 1 || !valid_slot(e, slot, c)) return EARQ_ERR_INVALID;
    if (c == e->slots[slot]) return EARQ_OK;
    request *p = malloc(sizeof *p);
    if (!p) return EARQ_ERR_BUSY;
    replace_slot(e, slot, c);
    if (e->state == slot) e->off_gain = c ? c->program.gain : 1;
    publish(e, p);
    return EARQ_OK;
}

static bool valid_trim(double gain) { return gain >= 0 && gain <= 1; }

earq_status earq_engine_publish_pair(earq_engine *e, earq_chain *a, earq_chain *b, earq_music_mix mix) {
    if (!e || (a && a == b) || !valid_slot(e, 0, a) || !valid_slot(e, 1, b) || mix.state > 2 ||
        !(mix.crossfade_ms >= 0 && mix.crossfade_ms <= 10000) || !valid_trim(mix.a_gain) || !valid_trim(mix.b_gain) ||
        !valid_trim(mix.off_gain))
        return EARQ_ERR_INVALID;
    if (e->slots[0] == a && e->slots[1] == b && e->state == mix.state && e->fade_ms == mix.crossfade_ms &&
        e->level_match == mix.level_match && e->trims[0] == mix.a_gain && e->trims[1] == mix.b_gain &&
        e->trims[2] == mix.off_gain)
        return EARQ_OK;
    request *p = malloc(sizeof *p);
    if (!p) return EARQ_ERR_BUSY;
    replace_slot(e, 0, a);
    replace_slot(e, 1, b);
    e->state = mix.state;
    e->fade_ms = mix.crossfade_ms;
    e->level_match = mix.level_match;
    e->trims[0] = mix.a_gain;
    e->trims[1] = mix.b_gain;
    e->trims[2] = mix.off_gain;
    if (e->state < 2) e->off_gain = selected(e) ? selected(e)->program.gain : 1;
    publish(e, p);
    return EARQ_OK;
}

double earq_engine_retained_bypass_gain(const earq_engine *e) { return e ? e->off_gain : 1; }

static earq_status select_state(earq_engine *e, uint32_t state, double ms, bool keep_fade) {
    if (!e || state > 2 || !(ms >= 0 && ms <= 10000)) return EARQ_ERR_INVALID;
    request *p = malloc(sizeof *p);
    if (!p) return EARQ_ERR_BUSY;
    e->state = state;
    if (!keep_fade) e->fade_ms = ms;
    if (state < 2) e->off_gain = selected(e) ? selected(e)->program.gain : 1;
    publish_fade(e, p, ms);
    return EARQ_OK;
}

earq_status earq_engine_set_state(earq_engine *e, uint32_t state, double ms) {
    return select_state(e, state, ms, false);
}

earq_status earq_engine_set_state_once(earq_engine *e, uint32_t state, double ms) {
    return select_state(e, state, ms, true);
}

static bool same_section(const svf *a, const svf *b) {
    return a->g == b->g && a->k == b->k && a->m0 == b->m0 && a->m1 == b->m1 && a->m2 == b->m2;
}

static uint32_t common_prefix(const eq_program *a, const eq_program *b, unsigned ch) {
    uint32_t length = 0;
    while (length < a->count[ch] && length < b->count[ch] &&
           same_section(&a->section[ch][length], &b->section[ch][length]))
        ++length;
    return length;
}

static bool same_sections(const eq_program *a, const eq_program *b) {
    for (unsigned ch = 0; ch < 2; ++ch)
        if (a->count[ch] != b->count[ch] || common_prefix(a, b, ch) != a->count[ch]) return false;
    return true;
}

static void prepare_transition(earq_engine *e) {
    if (!e->dirty || e->fade_left) return;
    e->dirty = false;
    e->warm_left = 0; // a newer target can replace one still inaudibly warming
    eq_path *active = &e->paths[e->active_path], *new = &e->paths[1 - e->active_path];
    if (active->program.gain == e->wanted.gain && same_sections(&active->program, &e->wanted)) return;
    new->program = e->wanted;
    for (unsigned ch = 0; ch < 2; ++ch) {
        uint32_t prefix = common_prefix(&active->program, &new->program, ch);
        memcpy(new->state[ch], active->state[ch], prefix * sizeof(svf_state));
        memset(new->state[ch] + prefix, 0, (new->program.count[ch] - prefix) * sizeof(svf_state));
        for (uint32_t i = prefix; i < new->program.count[ch]; ++i)
            if (new->program.settle[ch][i] > e->warm_left) e->warm_left = new->program.settle[ch][i];
    }
    // After a rate change there is no audible old path to preserve. Start
    // the fade-in immediately, and keep that policy until a path takes over
    // in case a tone interrupts this fade and it must restart.
    if (e->resuming) e->warm_left = 0;
    e->fade_total = e->wanted_fade;
    if (!e->fade_total) {
        e->active_path ^= 1;
        e->resuming = false;
        e->warm_left = 0;
    } else if (!e->warm_left) {
        e->fade_left = e->fade_total;
    }
}

#define WARBLE_DEPTH 0.05
#define WARBLE_HZ    8.0

/* 50% duty raised-cosine gate: on for the first half of each period. */
static double pulse_gate(const tone_program *t, uint32_t i) {
    uint32_t half = t->pulse_period / 2, pos = i % t->pulse_period;
    if (pos >= half) return 0;
    uint32_t edge = pos < half - 1 - pos ? pos : half - 1 - pos;
    if (edge >= t->pulse_ramp) return 1;
    return 0.5 - 0.5 * cos(EARQ_PI * edge / t->pulse_ramp);
}

static void set_pulse(tone_program *t, bool pulsed, double sr) {
    t->pulse_period = pulsed ? (uint32_t)round(0.5 * sr) : 0; /* 2 Hz */
    t->pulse_ramp = pulsed ? (uint32_t)round(0.025 * sr) : 0; /* 25 ms */
}

static double burst_frequency(const tone_program *t, uint32_t offset) {
    if (!offset) return t->from_hz;
    if (offset == t->burst - 1) return t->to_hz;
    double hz = t->from_hz * exp2(t->step_oct * offset);
    if (t->from_hz < t->to_hz) return fmin(hz, t->to_hz);
    return fmax(hz, t->to_hz);
}

static void reset_segment(tone_render *r) {
    r->path.program = r->program.variants[r->program.variant[r->segment]];
    memset(r->path.state, 0, sizeof r->path.state);
    memset(r->bp, 0, sizeof r->bp);
    r->pink = (pink_state){.rng = FIXED_SEED};
    r->phase = 0;
    r->offset = 0;
}

static void receive_request(earq_engine *e) {
    const request *p = atomic_exchange_explicit(&e->mailbox, NULL, memory_order_acquire);
    if (!p) return;
    if (p->music) {
        if (!same_sections(&e->wanted, &p->music->program)) {
            e->wanted = p->music->program;
            e->dirty = true;
        }
    } else if (e->wanted.count[0] || e->wanted.count[1]) {
        e->wanted.count[0] = e->wanted.count[1] = 0;
        e->dirty = true;
    }
    if (e->wanted.gain != p->music_gain) {
        e->wanted.gain = p->music_gain;
        e->dirty = true;
    }
    e->wanted_fade = p->fade;
    if (p->tone.total && p->tone.start_epoch != e->playing.program.start_epoch &&
        p->tone.start_epoch != e->queued_tone.start_epoch)
        e->queued_tone = p->tone;
    // Release only after the last dereference of the request and its chain.
    atomic_store_explicit(&e->ack, p->epoch, memory_order_release);
}

static void prepare_tone_handoff(earq_engine *e) {
    uint64_t stop = atomic_load_explicit(&e->stop_epoch, memory_order_acquire);
    tone_render *r = &e->playing;
    if (r->program.start_epoch <= stop) {
        r->program.total = 0;
        r->program.hold_silence = false;
        e->tone_tail_left = 0;
    }
    if (e->queued_tone.start_epoch <= stop) e->queued_tone.total = 0;
    if (e->queued_tone.total && !e->tone_tail_left && r->frame < r->program.total && r->offset > 0 &&
        r->offset < r->program.burst) {
        // Keep the current generator/filters running; don't extend the fade
        // past the current burst or restart it when a newer request arrives.
        uint32_t remaining = r->program.burst - r->offset;
        uint32_t limit = r->program.envelope;
        e->tone_tail_left = e->tone_tail_length = remaining < limit ? remaining : limit;
    }
}

static void start_queued_tone(earq_engine *e) {
    tone_render *r = &e->playing;
    r->program = e->queued_tone;
    e->queued_tone.total = 0;
    r->segment = r->frame = 0;
    reset_segment(r);
}

static const earq_chain *tone_base(const earq_engine *e, earq_tone_base base, double *flat) {
    *flat = 1;
    switch (base) {
    case EARQ_TONE_BASE_CURRENT:
        if (e->state == 2) *flat = e->off_gain;
        return selected(e);
    case EARQ_TONE_BASE_A: return e->slots[0];
    case EARQ_TONE_BASE_B: return e->slots[1];
    default: return NULL;
    }
}

static bool valid_base(earq_tone_base base) { return base >= EARQ_TONE_BASE_CURRENT && base <= EARQ_TONE_BASE_OFF; }

static bool configure_tone(const earq_engine *e, tone_program *t, double level_dbfs) {
    double sr = e->sr;
    if (!isfinite(level_dbfs) || !(t->from_hz / sr >= 1e-8 && t->to_hz / sr >= 1e-8)) return false;
    t->edge_ratio = t->signal == EARQ_SIG_PINK_THIRD   ? exp2(1.0 / 6)
                    : t->signal == EARQ_SIG_PINK_SIXTH ? exp2(1.0 / 12)
                    : t->signal == EARQ_SIG_PINK_OCT   ? sqrt(2)
                    : t->signal == EARQ_SIG_WARBLE     ? 1 + WARBLE_DEPTH
                                                       : 1;
    // Reject the entire request if either endpoint would lose its upper edge.
    if (!(fmax(t->from_hz, t->to_hz) * t->edge_ratio < sr / 2)) return false;
    t->step_oct = log2(t->to_hz / t->from_hz) / (t->burst - 1);
    t->envelope = (uint32_t)fmin(round(0.05 * sr), t->burst / 2);
    t->total = t->segment_count * t->burst + (t->segment_count - 1) * t->gap;
    double level = pow(10, fmin(level_dbfs, -20) / 20);
    if (t->signal == EARQ_SIG_SINE || t->signal == EARQ_SIG_WARBLE) {
        t->gain[0] = sqrt(2) * level;
    } else {
        pink_design(t->pink, sr);
        if (t->edge_ratio == 1 || t->from_hz == t->to_hz) {
            t->gain[0] = level * pink_inverse_rms(t->pink, sr, t->from_hz, t->edge_ratio);
            for (unsigned i = 1; i < TONE_NORM_POINTS; ++i)
                t->gain[i] = t->gain[0];
        } else {
            for (unsigned i = 0; i < TONE_NORM_POINTS; ++i) {
                double fraction = (double)i / (TONE_NORM_POINTS - 1);
                double center =
                    i == TONE_NORM_POINTS - 1 ? t->to_hz : t->from_hz * pow(t->to_hz / t->from_hz, fraction);
                center = fmin(center, fmax(t->to_hz, t->from_hz));
                t->gain[i] = level * pink_inverse_rms(t->pink, sr, center, t->edge_ratio);
            }
        }
    }
    return true;
}

static earq_status publish_tone(earq_engine *e, tone_program *t) {
    request *cmd = malloc(sizeof *cmd);
    if (!cmd) return EARQ_ERR_BUSY;
    t->serial = e->tone.serial + 1;
    if (!t->serial) t->serial = 1;
    t->start_epoch = e->epoch + 1;
    e->tone = *t;
    publish(e, cmd);
    return EARQ_OK;
}

static bool overlay(eq_program *out, const earq_chain *base, double flat, const earq_band *candidate, double sr);

earq_status earq_tone_start_sweep(earq_engine *e, const earq_sweep_params *p, uint64_t id) {
    if (!e || !p || !valid_base(p->base) || p->signal < EARQ_SIG_SINE || p->signal > EARQ_SIG_PINK_SIXTH ||
        p->channel < EARQ_CH_BOTH || p->channel > EARQ_CH_RIGHT || !(p->octaves_per_second > 0) ||
        !isfinite(p->octaves_per_second) || !(p->from_hz > 0 && p->to_hz > 0))
        return EARQ_ERR_INVALID;
    unsigned loops = p->loops ? p->loops : 1;
    if (loops > 8) return EARQ_ERR_INVALID;
    double seconds = p->from_hz == p->to_hz ? 2.5 : fabs(log2(p->to_hz / p->from_hz)) / p->octaves_per_second;
    if (!(seconds * loops + (loops - 1) * 1.0 <= 300)) return EARQ_ERR_INVALID;
    uint32_t burst = (uint32_t)round(seconds * e->sr);
    if (p->from_hz != p->to_hz) ++burst; // include both endpoints
    if (burst < 2) return EARQ_ERR_INVALID;
    tone_program t = {.from_hz = p->from_hz,
                      .to_hz = p->to_hz,
                      .run_id = id,
                      .burst = burst,
                      .gap = loops > 1 ? (uint32_t)round(e->sr) : 0,
                      .segment_count = loops,
                      .signal = p->signal,
                      .sweep = true,
                      .hold_silence = p->hold_silence};
    for (unsigned i = 0; i < loops; ++i) {
        t.channel[i] = p->channel;
        t.variant[i] = 0;
    }
    set_pulse(&t, p->pulsed, e->sr);
    if (!configure_tone(e, &t, p->level_dbfs)) return EARQ_ERR_INVALID;
    double flat;
    const earq_chain *base = tone_base(e, p->base, &flat);
    t.variants[0] = base ? base->program : (eq_program){.gain = flat};
    if (p->has_inject && !overlay(&t.variants[0], base, flat, &p->inject, e->sr)) return EARQ_ERR_INVALID;
    return publish_tone(e, &t);
}

static bool overlay(eq_program *out, const earq_chain *base, double flat, const earq_band *candidate, double sr) {
    earq_chain_desc d = {0};
    if (base) d = base->desc;
    if (d.band_count == EARQ_MAX_BANDS) {
        uint32_t live = 0;
        for (uint32_t i = 0; i < d.band_count; ++i)
            if (d.bands[i].enabled) d.bands[live++] = d.bands[i];
        d.band_count = live;
    }
    if (d.band_count == EARQ_MAX_BANDS) return false;
    d.bands[d.band_count++] = *candidate;
    if (earq_chain_validate(&d, sr) != EARQ_OK) return false;
    build_program(out, &d, sr);
    if (!base) out->gain = flat;
    return true;
}

earq_status earq_tone_start_audition(earq_engine *e, const earq_audition_params *p, uint64_t id) {
    if (!e || !p || !valid_base(p->base) || p->signal < EARQ_SIG_SINE || p->signal > EARQ_SIG_PINK_SIXTH ||
        p->signal == EARQ_SIG_PINK || p->channel < EARQ_AUD_CH_BOTH || p->channel > EARQ_AUD_CH_ALT_LR ||
        p->order < EARQ_ORDER_AB || p->order > EARQ_ORDER_ABAB || !(p->width_octaves >= 0 && p->width_octaves <= 64) ||
        (p->has_band_b && !p->has_band_a) ||
        !(p->burst_seconds == 0 || (p->burst_seconds >= 0.5 && p->burst_seconds <= 6)))
        return EARQ_ERR_INVALID;
    bool alt = p->channel == EARQ_AUD_CH_ALT_LR;
    double center = p->at_hz == 0 && p->has_band_a ? p->band_a.fc_hz : p->at_hz;
    double ratio = exp2(p->width_octaves / 2);
    tone_program t = {.from_hz = center / ratio,
                      .to_hz = center * ratio,
                      .run_id = id,
                      .burst = (uint32_t)round(e->sr * (p->burst_seconds > 0 ? p->burst_seconds
                                                        : alt                ? 1.5
                                                                             : 2.5)),
                      .gap = (uint32_t)round(e->sr * (alt ? 0.3 : 0.4)),
                      .signal = p->signal,
                      .hold_silence = p->hold_silence};
    set_pulse(&t, p->pulsed, e->sr);
    unsigned comparisons = !p->has_band_a ? 1 : p->order == EARQ_ORDER_ABAB ? 4 : 2;
    t.segment_count = comparisons * (alt ? 2 : 1);
    for (unsigned i = 0; i < t.segment_count; ++i) {
        unsigned comparison = alt ? i / 2 : i;
        t.variant[i] = p->has_band_a ? (comparison + (p->order == EARQ_ORDER_BA)) % 2 : 0;
        t.channel[i] = alt ? (i % 2 ? EARQ_CH_RIGHT : EARQ_CH_LEFT) : (earq_channel)p->channel;
    }
    double flat;
    const earq_chain *base = tone_base(e, p->base, &flat);
    t.variants[0] = base ? base->program : (eq_program){.gain = flat};
    if (p->has_band_b && !overlay(&t.variants[0], base, flat, &p->band_a, e->sr)) return EARQ_ERR_INVALID;
    if (p->has_band_a && !overlay(&t.variants[1], base, flat, p->has_band_b ? &p->band_b : &p->band_a, e->sr))
        return EARQ_ERR_INVALID;
    if (!configure_tone(e, &t, p->level_dbfs)) return EARQ_ERR_INVALID;
    return publish_tone(e, &t);
}

earq_status earq_tone_stop(earq_engine *e) {
    if (!e) return EARQ_ERR_INVALID;
    // Stop must not depend on allocating a mailbox request. Cancel every
    // run published so far, without touching a later start's pinned program.
    e->tone.total = 0;
    e->tone.hold_silence = false;
    atomic_store_explicit(&e->stop_epoch, e->epoch, memory_order_release);
    return EARQ_OK;
}

static uint32_t rendered_frames(const earq_engine *e) {
    uint64_t clock = atomic_load_explicit(&e->clock, memory_order_acquire);
    return (uint32_t)(clock >> 32) == e->tone.serial ? (uint32_t)clock : 0;
}

bool earq_tone_active(const earq_engine *e) { return e && rendered_frames(e) < e->tone.total; }

double earq_tone_current_hz(const earq_engine *e) {
    if (!e) return 0;
    uint32_t frame = rendered_frames(e);
    if (!frame || frame >= e->tone.total || e->tone.signal == EARQ_SIG_PINK) return 0;
    uint32_t offset = (frame - 1) % (e->tone.burst + e->tone.gap);
    return offset < e->tone.burst ? burst_frequency(&e->tone, offset) : 0;
}

earq_status earq_tone_mark_at(const earq_engine *e, bool peak, earq_mark *out) {
    if (!e || !out || !e->tone.sweep || e->tone.signal == EARQ_SIG_PINK) return EARQ_ERR_INVALID;
    uint32_t frame = rendered_frames(e);
    if (!frame || frame >= e->tone.total) return EARQ_ERR_INVALID;
    uint32_t offset = (frame - 1) % (e->tone.burst + e->tone.gap);
    if (offset >= e->tone.burst) offset = e->tone.burst - 1; /* in the silence after a loop: end of that loop */
    *out = (earq_mark){e->tone.run_id, peak, burst_frequency(&e->tone, offset), 1000.0 * (frame - 1) / e->sr};
    return EARQ_OK;
}

earq_status earq_tone_mark(earq_engine *e, bool peak, double *raw) {
    if (!raw) return EARQ_ERR_INVALID;
    earq_mark mark;
    earq_status status = earq_tone_mark_at(e, peak, &mark);
    if (status == EARQ_OK) *raw = mark.raw_hz;
    return status;
}

/* One tone sample before the ceiling; *env is the burst/pulse envelope that the
 * caller applies after limiting, so heavy boosts cannot flatten the soft edges. */
static void tone_tick(tone_render *r, double sr, double y[2], double *env_out) {
    const tone_program *t = &r->program;
    uint32_t i = r->offset++;
    ++r->frame;
    y[0] = y[1] = 0;
    *env_out = 0;
    if (i < t->burst) {
        double hz = burst_frequency(t, i), x;
        if (t->signal == EARQ_SIG_SINE || t->signal == EARQ_SIG_WARBLE) {
            if (t->signal == EARQ_SIG_WARBLE) hz *= 1 + WARBLE_DEPTH * sin(2 * EARQ_PI * WARBLE_HZ * i / sr);
            x = sin(r->phase) * t->gain[0];
            r->phase += (2 * EARQ_PI / sr) * hz;
            if (r->phase >= 2 * EARQ_PI) r->phase -= 2 * EARQ_PI;
        } else {
            x = pink_tick(t->pink, &r->pink);
            if (t->edge_ratio > 1) {
                svf c = pink_bandpass(hz, sr, t->edge_ratio);
                for (unsigned stage = 0; stage < TONE_BP_STAGES; ++stage)
                    x = svf_tick(&c, &r->bp[stage], x);
            }
            double pos = (double)i * (TONE_NORM_POINTS - 1) / (t->burst - 1);
            unsigned j = (unsigned)pos;
            double gain = t->gain[j];
            if (j + 1 < TONE_NORM_POINTS) gain += (t->gain[j + 1] - gain) * (pos - j);
            x *= gain;
        }
        // The identical envelope follows each pinned EQ (including its
        // ringing tail) and the ceiling, so every burst reaches zero on its last sample.
        uint32_t edge = i < t->burst - 1 - i ? i : t->burst - 1 - i;
        double env = edge < t->envelope ? (double)edge / t->envelope : 1;
        if (t->pulse_period) env *= pulse_gate(t, i);
        *env_out = env;
        earq_channel ch = t->channel[r->segment];
        if (ch != EARQ_CH_RIGHT) y[0] = eq_tick(&r->path, 0, x);
        if (ch != EARQ_CH_LEFT) y[1] = eq_tick(&r->path, 1, x);
    }
    if (r->offset == t->burst + t->gap && r->frame < t->total) {
        ++r->segment;
        reset_segment(r);
    }
}

static uint64_t peak_bits(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof bits);
    return bits;
}

static void meter(earq_engine *e, double peak, bool clipped, bool limited) {
    uint64_t bits = peak_bits(peak);
    uint64_t old = atomic_load_explicit(&e->peak, memory_order_relaxed);
    if (bits > old &&
        !atomic_compare_exchange_strong_explicit(&e->peak, &old, bits, memory_order_relaxed, memory_order_relaxed)) {
        // Only this consumer can raise the peak. A racing read reset it to
        // zero; store our block's peak in the next window without retrying.
        atomic_store_explicit(&e->peak, bits, memory_order_relaxed);
    }
    // Single producer: a relaxed read-modify-write is enough for these monotonic counts.
    if (clipped) atomic_fetch_add_explicit(&e->music_clips, 1, memory_order_relaxed);
    if (limited) atomic_fetch_add_explicit(&e->tone_limits, 1, memory_order_relaxed);
}

double earq_engine_read_peak(earq_engine *e) {
    if (!e) return 0;
    uint64_t bits = atomic_exchange_explicit(&e->peak, 0, memory_order_relaxed);
    double value;
    memcpy(&value, &bits, sizeof value);
    return value;
}

uint64_t earq_engine_music_clips(const earq_engine *e) {
    return e ? atomic_load_explicit(&e->music_clips, memory_order_relaxed) : 0;
}

uint64_t earq_engine_tone_limits(const earq_engine *e) {
    return e ? atomic_load_explicit(&e->tone_limits, memory_order_relaxed) : 0;
}

void earq_engine_render(earq_engine *e, const float *in_l, const float *in_r, float *out_l, float *out_r,
                        uint32_t frames) {
    if (!e || frames > e->max_frames || !frames) return;
    receive_request(e);
    prepare_tone_handoff(e);
    const tone_program *t = &e->playing.program;
    bool clipped = false, limited = false;
    double peak = 0;
    for (uint32_t i = 0; i < frames; ++i) {
        // A replacement follows a playing run once its fade-out tail is done;
        // a first run waits below until the music has ramped out.
        if (e->queued_tone.total && !e->tone_tail_left && e->playing.frame < t->total) start_queued_tone(e);
        bool tone_playing = e->playing.frame < t->total;
        bool pending = !tone_playing && e->queued_tone.total;
        if (!tone_playing) {
            if (!pending) prepare_transition(e);
        } else if (e->warm_left || e->fade_left) {
            // Keep the outgoing music path hot, but defer parallel music
            // work during the tone so at most two EQ paths run per sample.
            e->warm_left = e->fade_left = 0;
            e->dirty = true;
        }
        double x[2] = {in_l ? in_l[i] : 0, in_r ? in_r[i] : 0}, y[2];
        eq_path *active = &e->paths[e->active_path];
        eq_path *next = &e->paths[1 - e->active_path];
        for (unsigned ch = 0; ch < 2; ++ch) {
            if (!isfinite(x[ch])) x[ch] = 0;
            y[ch] = eq_tick(active, ch, x[ch]);
            if (e->warm_left || e->fade_left) {
                double newer = eq_tick(next, ch, x[ch]);
                if (e->fade_left == 1)
                    y[ch] = newer;
                else if (e->fade_left) {
                    double w = (double)(e->fade_total - e->fade_left + 1) / e->fade_total;
                    y[ch] += w * (newer - y[ch]);
                }
            }
        }
        if (e->warm_left && !--e->warm_left)
            e->fade_left = e->fade_total;
        else if (e->fade_left && !--e->fade_left) {
            e->active_path ^= 1;
            e->resuming = false;
        }
        // Start once the music is out, or at once if it is already silent.
        if (pending && (!e->music_level || (e->music_was_zero && y[0] == 0 && y[1] == 0))) {
            start_queued_tone(e);
            tone_playing = true;
            pending = false;
            if (e->warm_left || e->fade_left) {
                e->warm_left = e->fade_left = 0;
                e->dirty = true;
            }
        }

        double ceiling = 1, tail_gain = 1, env = 1;
        if (tone_playing) {
            tone_tick(&e->playing, e->sr, y, &env);
            e->music_level = 0;
            ceiling = TONE_CEILING;
            // Fade the limited waveform so heavy boosts cannot pin the tail
            // to the ceiling until its last sample.
            if (e->tone_tail_left) {
                uint32_t left = --e->tone_tail_left;
                tail_gain = left ? (double)left / (e->tone_tail_length - 1) : 0;
            }
        } else {
            if (!pending && t->hold_silence)
                e->music_level = 0;
            else if (!pending && e->music_level < e->music_ramp)
                ++e->music_level; // ramp in after a run (or its hold) ends
            // The ramp multiplies the guarded music (below), as the envelope does for tones:
            // ramping before the guard would leave a hot preset pinned at the ceiling.
            env = (double)e->music_level / e->music_ramp;
            if (pending) --e->music_level; // ramp out before the first tone sample (level > 0 here)
        }
        // The meter and clip count describe audible music only (silenced music is neither);
        // ceiling hits on a tone are counted apart.
        bool audible = tone_playing || env > 0;
        for (unsigned ch = 0; ch < 2; ++ch) {
            if (!isfinite(y[ch])) {
                if (tone_playing) {
                    limited = true;
                } else if (audible) {
                    clipped = true;
                    peak = INFINITY;
                }
                y[ch] = 0;
            } else {
                double magnitude = fabs(y[ch]);
                if (!tone_playing && audible && magnitude > peak) peak = magnitude;
                if (magnitude > ceiling) {
                    if (tone_playing)
                        limited = true;
                    else if (audible)
                        clipped = true;
                    y[ch] = copysign(ceiling, y[ch]);
                }
            }
        }
        double out[2] = {env * tail_gain * y[0], env * tail_gain * y[1]};
        e->music_was_zero = tone_playing || (out[0] == 0 && out[1] == 0);
        if (out_l) out_l[i] = (float)out[0];
        if (out_r) out_r[i] = (float)out[1];
    }
    meter(e, peak, clipped, limited);
    atomic_store_explicit(&e->clock, ((uint64_t)e->playing.program.serial << 32) | e->playing.frame,
                          memory_order_release);
}

const char *earq_dsp_version(void) { return "1.0.0"; }
