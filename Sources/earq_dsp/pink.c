#include "dsp_internal.h"

void pink_design(pink_section c[PINK_POLES], double sr) {
    // Matched pole/zero cascade: poles spaced two octaves apart, each zero
    // one octave above its pole. This averages -3 dB/octave between the
    // lowest pole and the audio band, with corners defined in Hz, not samples.
    double pole_hz = 8;
    for (unsigned i = 0; i < PINK_POLES; ++i, pole_hz *= 4) {
        double p = -2 * EARQ_PI * pole_hz / sr;
        c[i] = (pink_section){exp(p), exp(2 * p), expm1(p) / expm1(2 * p)};
    }
}

double pink_tick(const pink_section c[PINK_POLES], pink_state *s) {
    uint64_t n = s->rng;
    n ^= n >> 12;
    n ^= n << 25;
    n ^= n >> 27;
    s->rng = n;
    double x = (double)((n * UINT64_C(2685821657736338717)) >> 11) * 0x1p-52 - 1;
    for (unsigned i = 0; i < PINK_POLES; ++i) {
        double y = c[i].gain * (x - c[i].zero * s->previous[i]) +
                   c[i].pole * s->previous[i + 1];
        s->previous[i] = x;
        x = y;
    }
    s->previous[PINK_POLES] = x;
    return x;
}

svf pink_bandpass(double center, double sr, double ratio) {
    double lo = tan(EARQ_PI * ((center / ratio) / sr));
    double hi = tan(EARQ_PI * ((center * ratio) / sr));
    double g = sqrt(lo * hi);
    // Prewarp both edges. Three identical sections have a combined -3 dB
    // response at those edges, rather than -9 dB from three nominal stages.
    return svf_bandpass(g, (hi - lo) / (g * 0.5098245285339587)); // sqrt(2^(1/3)-1)
}

double pink_inverse_rms(const pink_section c[PINK_POLES], double sr,
                        double center, double ratio) {
    // Integrate power over the positive digital spectrum (white variance 1/3).
    // For narrow bands, integrate around the actual warped passband to keep
    // the quadrature accurate even with an edge very close to Nyquist.
    svf bp = {0};
    double lo = -24, hi = 24;
    if (ratio > 1) {
        bp = pink_bandpass(center, sr, ratio);
        double mid = log(bp.g), half = 3 + log1p(bp.k);
        lo = mid - half;
        hi = mid + half;
    }
    double step = (hi - lo) / 512, sum = 0;
    for (unsigned i = 0; i < 512; ++i) {
        double w = exp(lo + (i + 0.5) * step);
        double sin2 = w * w / (1 + w * w), power = 1;
        for (unsigned j = 0; j < PINK_POLES; ++j) {
            double p = c[j].pole, z = c[j].zero, a = c[j].gain;
            power *= a * a * ((1 - z) * (1 - z) + 4 * z * sin2) /
                             ((1 - p) * (1 - p) + 4 * p * sin2);
        }
        if (ratio > 1) {
            double m = svf_magnitude(&bp, w), m2 = m * m;
            power *= m2 * m2 * m2;
        }
        sum += power * w / (1 + w * w);
    }
    return 1 / sqrt(sum * step * (2 / (3 * EARQ_PI)));
}
