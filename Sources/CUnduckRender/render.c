#include "render.h"
#include <math.h>

// Coefficient for a one-pole filter that settles in roughly `seconds`.
static float one_pole_coeff(float seconds, float sampleRate) {
    return 1.0f - expf(-1.0f / (seconds * sampleRate));
}

// What "as fast as it can without a click" means: 1 dB per millisecond.
static const float kFastestDbPerSecond = 1000.0f;

void unduck_init(UnduckRenderState* s, float sampleRate, float gainLinear, float ceilingLinear) {
    const float sr = sampleRate > 0.0f ? sampleRate : 48000.0f;
    s->sampleRate    = sr;
    s->targetGain    = gainLinear;
    s->currentGain   = gainLinear;
    s->ceilingLinear = ceilingLinear;
    s->envelope      = 1.0f;
    s->atkCoeff      = one_pole_coeff(0.002f, sr);
    s->relCoeff      = one_pole_coeff(0.120f, sr);
    s->peak          = 0.0f;
    s->limitDB       = 0.0f;
    unduck_set_gain(s, gainLinear, kFastestDbPerSecond);
}

void unduck_set_gain(UnduckRenderState* s, float gainLinear, float dbPerSecond) {
    const float rate = (dbPerSecond > 0.0f && dbPerSecond < kFastestDbPerSecond) ? dbPerSecond : kFastestDbPerSecond;
    const float up = powf(10.0f, rate / (20.0f * s->sampleRate));
    // Rate first, then the target: the audio thread may read between the two
    // stores, and an old target at the new rate is harmless.
    s->rampUp     = up;
    s->rampDown   = 1.0f / up;
    s->targetGain = gainLinear > 0.0f ? gainLinear : 0.0f;
}

void unduck_set_ceiling(UnduckRenderState* s, float ceilingLinear){ s->ceilingLinear = ceilingLinear; }

// One sample of the ramp: a constant ratio per sample is a constant number of
// dB per second. Zero is reached through the floor rather than approached
// forever, and left the same way.
static inline float ramp_step(float g, float target, float up, float down) {
    if (g < target) {
        g = g < UNDUCK_GAIN_FLOOR ? UNDUCK_GAIN_FLOOR : g * up;
        return g > target ? target : g;
    }
    g *= down;
    if (g < target) return target;
    return g < UNDUCK_GAIN_FLOOR ? target : g;
}

void unduck_render(UnduckRenderState* s,
                   UnduckSrc inL, UnduckSrc inR, int inFrames,
                   UnduckDst outL, UnduckDst outR, int outFrames) {
    if (!outL.base || outFrames <= 0) return;

    const int monoOut = (outR.base == 0);
    const int monoIn  = (inR.base  == 0);

    int n = inFrames < outFrames ? inFrames : outFrames;
    if (n < 0) n = 0;

    const float atkCoeff  = s->atkCoeff;
    const float relCoeff  = s->relCoeff;
    const float ceiling   = s->ceilingLinear > 1e-6f ? s->ceilingLinear : 1e-6f;

    float g = s->currentGain;
    const float tg   = s->targetGain;
    const float up   = s->rampUp;
    const float down = s->rampDown;
    float env = s->envelope;
    float blockPeak = 0.0f;
    float minEnv = 1.0f;

    for (int i = 0; i < n; ++i) {
        if (g != tg) g = ramp_step(g, tg, up, down);

        const float l = inL.base ? inL.base[(long)i * inL.stride] : 0.0f;
        const float r = monoIn ? l : inR.base[(long)i * inR.stride];

        float bl = l * g;
        float br = r * g;
        // A mono sink gets the downmix rather than half the programme material.
        if (monoOut) { bl = 0.5f * (bl + br); br = bl; }

        // peak limiter: keep our (pre-system-duck) output at/below the ceiling so
        // that after the system attenuates it, the final level lands under 0 dBFS.
        const float al = fabsf(bl);
        const float ar = fabsf(br);
        const float amax = al > ar ? al : ar;

        const float desired = amax > ceiling ? ceiling / amax : 1.0f;
        env += (desired - env) * (desired < env ? atkCoeff : relCoeff);  // fast attack, slow release
        if (env < minEnv) minEnv = env;

        outL.base[(long)i * outL.stride] = bl * env;
        if (!monoOut) outR.base[(long)i * outR.stride] = br * env;

        // env is non-negative, so the post-limiter peak is just amax scaled by it.
        const float op = amax * env;
        if (op > blockPeak) blockPeak = op;
    }

    // Whatever the tap did not cover: silence, not the buffer's previous contents.
    // The ramp keeps moving through it, so a fade takes the time it says even
    // when the tap comes up short.
    for (int i = n; i < outFrames; ++i) {
        if (g != tg) g = ramp_step(g, tg, up, down);
        outL.base[(long)i * outL.stride] = 0.0f;
        if (!monoOut) outR.base[(long)i * outR.stride] = 0.0f;
    }

    s->currentGain = g;
    s->envelope    = env;
    s->peak        = blockPeak;
    s->limitDB     = (minEnv < 1.0f && minEnv > 1e-6f) ? (-20.0f * log10f(minEnv)) : 0.0f;
}
