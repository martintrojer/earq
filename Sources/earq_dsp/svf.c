#include "dsp_internal.h"
#include <stdlib.h>

static svf design(double g, double k, double m0, double m1, double m2) {
    double a1 = 1 / (1 + g * (g + k));
    double a2 = g * a1;
    return (svf){g, k, a1, a2, g * a2, m0, m1, m2};
}

svf svf_band(const earq_band *b, double sr) {
    const double g = tan(EARQ_PI * (b->fc_hz / sr));
    const double a = pow(10, b->gain_db / 40);
    const double k = 1 / b->q;
    // Cytomic mixes of the input, bandpass and lowpass outputs. With the
    // bilinear prewarp these give RBJ peak/shelves (shelf alpha = sin(w)/(2Q)).
    switch (b->type) {
    case EARQ_BAND_LOWSHELF:
        return design(g / sqrt(a), k, 1, k * (a - 1), a * a - 1);
    case EARQ_BAND_HIGHSHELF:
        return design(g * sqrt(a), k, a * a, k * (1 - a) * a, 1 - a * a);
    default:
        return design(g, k / a, 1, k * (a - 1 / a), 0);
    }
}

svf svf_bandpass(double g, double k) { return design(g, k, 0, k, 0); }

static double dc_gain(const svf *c) { return c->m0 + c->m2; }

double svf_magnitude(const svf *c, double warped) {
    // Divide numerator/denominator by x² above the pole frequency. This
    // evaluates the two endpoints without a singularity or complex arithmetic.
    double x = warped / c->g;
    double u = fmin(x, 1), v = fmin(1 / x, 1);
    double re = (v - u) * (v + u), im = u * v;
    return hypot(dc_gain(c) * v * v - c->m0 * u * u,
                 (c->m0 * c->k + c->m1) * im) / hypot(re, c->k * im);
}

double svf_settle_samples(const svf *c) {
    // Largest digital pole radius under the bilinear transform. Use 1-r²
    // rather than subtracting a rounded pole radius from 1 near DC/Nyquist.
    double g = c->g, k = c->k, loss;
    if (k <= 2) {
        loss = 2 * g * k / (1 + g * (g + k));
    } else {
        double slow = 2 / (k + sqrt(k * k - 4));
        double a = g * slow, b = g / slow;
        loss = fmin(4 * a / ((1 + a) * (1 + a)), 4 * b / ((1 + b) * (1 + b)));
    }
    return -18 / log1p(-fmin(loss, 1)); // about nine e-foldings
}

bool valid_rate(double sr) { return sr >= 1000 && sr <= 768000; }

bool valid_band(const earq_band *b, double sr) {
    return b->type >= EARQ_BAND_PEAK && b->type <= EARQ_BAND_HIGHSHELF &&
           b->channel >= EARQ_CH_BOTH && b->channel <= EARQ_CH_RIGHT &&
           b->fc_hz / sr >= 1e-8 && b->fc_hz < sr / 2 &&
           fabs(b->gain_db) <= 60 && b->q >= 0.01 && b->q <= 50;
}

static earq_band tilt_band(const earq_chain_desc *d, unsigned high) {
    double f = d->tilt_exclude_mid ? (high ? 5000 : 200) : 1000;
    return (earq_band){high ? EARQ_BAND_HIGHSHELF : EARQ_BAND_LOWSHELF,
                       EARQ_CH_BOTH, f, d->tilt_db * (high ? 0.5 : -0.5), 0.6, true};
}

earq_status earq_chain_validate(const earq_chain_desc *d, double sr) {
    if (!d || !valid_rate(sr) || !(fabs(d->preamp_db) <= 120) ||
        !(fabs(d->tilt_db) <= 120) || d->band_count > EARQ_MAX_BANDS)
        return EARQ_ERR_INVALID;
    unsigned count[2] = {0};
    for (uint32_t i = 0; i < d->band_count; ++i) {
        const earq_band *b = &d->bands[i];
        if (!valid_band(b, sr)) return EARQ_ERR_INVALID;
        if (!b->enabled) continue;
        count[0] += b->channel != EARQ_CH_RIGHT;
        count[1] += b->channel != EARQ_CH_LEFT;
    }
    if (count[0] > EARQ_MAX_BANDS_PER_CHANNEL || count[1] > EARQ_MAX_BANDS_PER_CHANNEL)
        return EARQ_ERR_INVALID;
    if (d->tilt_db != 0) {
        earq_band high = tilt_band(d, 1);
        if (!valid_band(&high, sr)) return EARQ_ERR_INVALID;
    }
    return EARQ_OK;
}

static void append_band(eq_program *p, const earq_band *b, double sr) {
    if (!b->enabled || b->gain_db == 0) return;
    svf c = svf_band(b, sr);
    uint32_t settle = (uint32_t)ceil(fmin(2 * sr, svf_settle_samples(&c)));
    for (unsigned ch = 0; ch < 2; ++ch) {
        if (b->channel == (ch == 0 ? EARQ_CH_RIGHT : EARQ_CH_LEFT)) continue;
        uint32_t i = p->count[ch]++;
        p->section[ch][i] = c;
        p->settle[ch][i] = settle;
    }
}

void build_program(eq_program *p, const earq_chain_desc *d, double sr) {
    *p = (eq_program){.gain = pow(10, d->preamp_db / 20)};
    for (uint32_t i = 0; i < d->band_count; ++i) append_band(p, &d->bands[i], sr);
    if (d->tilt_db == 0) return;
    for (unsigned i = 0; i < 2; ++i) {
        earq_band b = tilt_band(d, i);
        append_band(p, &b, sr);
    }
}

earq_chain *earq_chain_create(const earq_chain_desc *d, double sr) {
    if (earq_chain_validate(d, sr) != EARQ_OK) return NULL;
    earq_chain *c = malloc(sizeof *c);
    if (c) {
        c->sample_rate = sr;
        c->desc = *d;
        c->next_retired = NULL;
        c->retired = false;
        build_program(&c->program, d, sr);
    }
    return c;
}

void earq_chain_destroy(earq_chain *c) { free(c); }

static double response(const eq_program *p, unsigned ch, double w) {
    double db = 20 * log10(p->gain);
    for (uint32_t i = 0; i < p->count[ch]; ++i)
        db += 20 * log10(svf_magnitude(&p->section[ch][i], w));
    return db;
}

static double refine_peak(const eq_program *p, unsigned ch, double lo, double hi) {
    for (unsigned i = 0; i < 24; ++i) {
        double a = (2 * lo + hi) / 3, b = (lo + 2 * hi) / 3;
        if (response(p, ch, exp(a)) < response(p, ch, exp(b))) lo = a;
        else hi = b;
    }
    return response(p, ch, exp((lo + hi) / 2));
}

static double peak_db(const eq_program *p, unsigned ch) {
    double peak = fmax(response(p, ch, 0), response(p, ch, INFINITY));
    if (!p->count[ch]) return peak;
    // Scan prewarped frequency so high-Q sections near either endpoint don't
    // fall between a pair of grid points. Refine local maxima off-thread.
    const double lo = -24, step = 1.0 / 128;
    double left = response(p, ch, exp(lo)), mid = response(p, ch, exp(lo + step));
    for (int i = 2; i <= 64 * 128; ++i) {
        double x = lo + i * step, right = response(p, ch, exp(x));
        if (mid >= left && mid >= right && (mid > left || mid > right)) {
            peak = fmax(peak, mid);
            peak = fmax(peak, refine_peak(p, ch, x - 2 * step, x));
        }
        left = mid; mid = right;
    }
    for (uint32_t i = 0; i < p->count[ch]; ++i) {
        double x = log(p->section[ch][i].g);
        peak = fmax(peak, response(p, ch, exp(x)));
        peak = fmax(peak, refine_peak(p, ch, x - step, x + step));
    }
    return peak;
}

static double at_frequency(const eq_program *p, earq_channel ch, double f, double sr) {
    double w = f == sr / 2 ? INFINITY : tan(EARQ_PI * (f / sr));
    if (ch == EARQ_CH_LEFT) return response(p, 0, w);
    if (ch == EARQ_CH_RIGHT) return response(p, 1, w);
    return fmax(response(p, 0, w), response(p, 1, w));
}

double earq_curve_db(const earq_chain_desc *d, earq_channel ch, double f, double sr) {
    if (earq_chain_validate(d, sr) != EARQ_OK || ch < EARQ_CH_BOTH || ch > EARQ_CH_RIGHT ||
        !(f >= 0 && f <= sr / 2)) return NAN;
    eq_program p;
    build_program(&p, d, sr);
    return at_frequency(&p, ch, f, sr);
}

double earq_curve_peak_db(const earq_chain_desc *d, earq_channel ch, double sr) {
    if (earq_chain_validate(d, sr) != EARQ_OK || ch < EARQ_CH_BOTH || ch > EARQ_CH_RIGHT)
        return NAN;
    eq_program p;
    build_program(&p, d, sr);
    if (ch == EARQ_CH_LEFT) return peak_db(&p, 0);
    if (ch == EARQ_CH_RIGHT) return peak_db(&p, 1);
    return fmax(peak_db(&p, 0), peak_db(&p, 1));
}

earq_status earq_dsp_eval_curve(const earq_chain_desc *d, double sr,
                               const double *frequencies, size_t count,
                               double *left_db, double *right_db, double *peak_boost_db) {
    if (earq_chain_validate(d, sr) != EARQ_OK ||
        (count && (!frequencies || !left_db || !right_db))) return EARQ_ERR_INVALID;
    for (size_t i = 0; i < count; ++i)
        if (!(frequencies[i] >= 0 && frequencies[i] <= sr / 2)) return EARQ_ERR_INVALID;
    eq_program p;
    build_program(&p, d, sr);
    for (size_t i = 0; i < count; ++i) {
        double f = frequencies[i];
        left_db[i] = at_frequency(&p, EARQ_CH_LEFT, f, sr);
        right_db[i] = at_frequency(&p, EARQ_CH_RIGHT, f, sr);
    }
    if (peak_boost_db) *peak_boost_db = fmax(peak_db(&p, 0), peak_db(&p, 1));
    return EARQ_OK;
}
