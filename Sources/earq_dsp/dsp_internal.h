#ifndef EARQ_DSP_INTERNAL_H
#define EARQ_DSP_INTERNAL_H
#include "earq_dsp.h"
#include <math.h>

#define EARQ_PI     3.14159265358979323846264338327950288
#define EQ_CAPACITY (EARQ_MAX_BANDS_PER_CHANNEL + 2) /* two voicing shelves */

/* Analog prototype 1/(s² + k*s + 1) after prewarping by g. */
typedef struct {
    double g, k, a1, a2, a3, m0, m1, m2;
} svf;
typedef struct {
    double s1, s2;
} svf_state;
typedef struct {
    double gain;
    uint32_t count[2];
    svf section[2][EQ_CAPACITY];
    uint32_t settle[2][EQ_CAPACITY];
} eq_program;
typedef struct {
    eq_program program;
    svf_state state[2][EQ_CAPACITY];
} eq_path;

struct earq_chain {
    double sample_rate;
    earq_chain_desc desc;
    eq_program program;
    struct earq_chain *next_retired;
    bool retired;
};

bool valid_rate(double sr);
bool valid_band(const earq_band *band, double sr);
svf svf_band(const earq_band *band, double sr);
svf svf_bandpass(double g, double k);
void build_program(eq_program *p, const earq_chain_desc *desc, double sr);
double svf_magnitude(const svf *c, double warped);
double svf_settle_samples(const svf *c);

/* Suppress subnormals without changing the host's floating-point environment. */
static inline double clean_state(double x) { return fabs(x) >= 1e-100 ? x : 0; }

static inline double svf_tick(const svf *c, svf_state *s, double x) {
    double v3 = x - s->s2;
    double v1 = c->a1 * s->s1 + c->a2 * v3;
    double v2 = s->s2 + c->a2 * s->s1 + c->a3 * v3;
    s->s1 = clean_state(2 * v1 - s->s1);
    s->s2 = clean_state(2 * v2 - s->s2);
    return c->m0 * x + c->m1 * v1 + c->m2 * v2;
}

static inline double eq_tick(eq_path *p, unsigned ch, double x) {
    for (uint32_t i = 0; i < p->program.count[ch]; ++i)
        x = svf_tick(&p->program.section[ch][i], &p->state[ch][i], x);
    return p->program.gain * x;
}

#define PINK_POLES       9
#define TONE_NORM_POINTS 129
#define TONE_BP_STAGES   3

typedef struct {
    double pole, zero, gain;
} pink_section;
typedef struct {
    double previous[PINK_POLES + 1];
    uint64_t rng;
} pink_state;
void pink_design(pink_section c[PINK_POLES], double sr);
double pink_tick(const pink_section c[PINK_POLES], pink_state *state);
svf pink_bandpass(double center, double sr, double edge_ratio);
double pink_inverse_rms(const pink_section c[PINK_POLES], double sr, double center, double edge_ratio);
#endif
