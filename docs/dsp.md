# DSP Design & Tradeoffs

This document describes what `Sources/earq_dsp/` implements today, how accurate it is, and the real engineering tradeoffs between compute, latency, phase behavior, and audio fidelity.

---

## 1. What `earq_dsp` implements

All real-time audio processing lives in a zero-dependency C11 target (`Sources/earq_dsp/`) invoked directly from Core Audio's `AudioDeviceIOProc` (`earq_io_render`). No Swift runtime, ARC, locks, or heap allocations run on the audio thread.

- **64-bit Cytomic TPT-SVF (`svf.c`):** Every peaking, low-shelf, and high-shelf filter (up to 64 bands per channel, plus the tilt shelf pair) is computed in IEEE-754 `double` precision using Andrew Simper's Topology-Preserving Transform State Variable Filter.
  - Matches the exact analog-derived RBJ Audio EQ Cookbook transfer functions (magnitude and phase).
  - Avoids the low-frequency coefficient-quantization noise of Direct Form I/II biquads (e.g., 20–40 Hz bass shelves at 192 kHz, where Direct Form poles crowd `z = 1`).
  - Unconditionally stable under per-sample frequency modulation—used directly for swept bandpass pink noise.
- **Shelf-based voicing tilt:** Two opposing low/high shelves pivoted at 1 kHz (`tilt.db`, `+` = brighter, `-` = warmer). Mid-included uses low-Q (~0.6) shelves at 1 kHz; `exclude_mid` separates them to ~200 Hz and ~5 kHz.
- **Clickless parallel crossfading (`engine.c`):**
  - Filter chains are built off the audio thread, published via C11 atomics, and reclaimed via epoch/acknowledgement once the IOProc advances past them.
  - Switching presets (A ↔ B ↔ Off) or editing bands runs old and new chains in parallel with **complementary linear weights** (`1 - t`, `t`) over `switch.crossfade_ms` (default 10 ms). Linear weights guarantee 0 dB midpoint overshoot on identical/correlated signals (equal-power weights overshoot by +3.01 dB).
  - New chains warm their filter state (or copy state when band layout matches) so high-Q bass filters (e.g. 30 Hz, Q 4, ~42 ms time constant) do not thump during a 10 ms fade.
- **Tone & sweep generator (`pink.c`, `engine.c`):**
  - Sample-rate-invariant pink-noise generator feeding 2–3 cascaded TPT-SVF bandpass stages (`pink-third` / `pink-oct`) for steeper IEC 61260-style skirts than a single 6 dB/oct stage.
  - Sample-counted finite durations and 50 ms fade-in/out envelopes inside `earq_io_render`.
  - Deterministic PRNG replay and fixed baseline gain across both halves of OFF-vs-ON and `--vs` auditions.
  - Compiled, non-agent-overridable **-20 dBFS post-DSP peak ceiling** for tones, plus a pre-guard peak meter for music clipping detection (the flag means music clipped in the last 3 s; tone-ceiling hits do not count).

---

## 2. Precision and noise floor

| Stage | Format | Dynamic range |
| --- | --- | --- |
| `earq_dsp` internal filters | 64-bit `double` | ~319 dB (53-bit significand) |
| Core Audio IOProc / macOS mixer | 32-bit `float` | ~144 dB (24-bit significand) |
| State-of-the-art USB DAC | 24/32-bit hardware | ~125–132 dB SINAD |
| Human hearing threshold → pain | acoustic | ~120 dB |

`earq_dsp`'s numerical precision is already far below both hardware and human limits. **No dithering is applied** because Core Audio hands `float32` buffers to the HAL/DAC driver, well above 24-bit integer conversion.

---

## 3. Compute vs. accuracy tradeoffs

### A. Minimum-phase IIR (`earq`) vs. Linear-phase FIR / Convolution ("taps")

Parametric EQ is **IIR** (2-pole/2-zero feedback): it has no FIR tap count to turn up for "higher fidelity."

- **Minimum-phase IIR (what `earq` uses):** Near-zero latency, tiny CPU (<0.5% of one Apple silicon efficiency core), no pre-ringing. Because headphone driver and cup resonances are physically **minimum-phase**, a minimum-phase IIR cut cancels *both* the amplitude spike and the driver's time-domain phase ringing.
- **Linear-phase FIR / Convolution (thousands–hundreds of thousands of taps):** Shapes magnitude without shifting phase, or matches an arbitrary measured curve to <0.1 dB. Tradeoffs: high latency (tens to hundreds of milliseconds at bass-resolving tap counts) and **pre-ringing** before transients on sharp bass or treble corrections.

For headphone EQ, minimum-phase IIR is usually the better acoustic match, not a compromise.

### B. Nyquist cramping — the one real IIR accuracy limit at 44.1 / 48 kHz

Standard bilinear-transform filters (both RBJ biquads and Cytomic TPT-SVF) map infinite analog frequency to Nyquist (`fs / 2`). At **44.1 kHz or 48 kHz**, a treble peaking filter at **12–16 kHz** has its upper skirt asymmetrically squeezed ("cramped") toward 22.05 / 24 kHz.

Three ways to handle this (from simplest to most compute):
1. **Run the DAC at 88.2 kHz or 96 kHz in Audio MIDI Setup (zero code):** Moves Nyquist to 44.1 / 48 kHz, so everything up to 20 kHz is effectively uncramped.
   - **Implication for 44.1 kHz music & the macOS mixer:** Most music (CD / standard Apple Music Lossless) is **44.1 kHz**. Running the DAC at **96 kHz** means macOS Core Audio resamples every 44.1 kHz track through its built-in SRC (a non-integer ratio) before the tap sees it. The resampling is done by the OS and earq does not measure it; 96 kHz also plays 48/96 kHz Hi-Res Lossless without downsampling. If your DAC supports **88.2 kHz**, that is an exact 2× integer multiple of 44.1 kHz (though 48/96 kHz tracks still resample). Conversely, staying at **44.1 kHz** avoids OS SRC on standard tracks at the cost of mild upper-skirt cramping above ~10–12 kHz—which is largely absorbed anyway when you tune treble by ear.
2. **Matched-Z / Vicanek or Orfanidis filter design (future option, ~same CPU):** Adjusts digital filter zeros to match the analog magnitude response all the way to Nyquist without oversampling or OS SRC.
3. **2× internal oversampling (future option, ~2.5× CPU + small latency):** Upsample `<= 48 kHz` audio inside `earq_dsp` through a short half-band FIR filter, run the TPT-SVF chain at 88.2 / 96 kHz, and downsample back—uncramping treble while keeping the DAC at 44.1 kHz.

**Recommendation:** Set your USB DAC to **96 kHz** in Audio MIDI Setup and leave it there. You get uncramped treble EQ up to 20 kHz, native playback for 48/96 kHz Hi-Res Lossless without downsampling, and the OS resamples 44.1 kHz tracks (not measured by earq). If you listen *exclusively* to 44.1 kHz sources and prefer integer-ratio resampling, **88.2 kHz** is the purist alternative; if you want zero OS SRC on 44.1 kHz tracks, **44.1 kHz** is also fine since ear-tuned treble naturally compensates for mild skirt cramping.

### C. Ultra-high-tap PCM upsampling (e.g. 7.3M taps @ 768 kHz)

Software upsamplers (such as HQPlayer) are **not EQ**—they replace your DAC's built-in ~1,000-tap oversampling reconstruction filter with a much steeper software sinc filter. That only makes sense with **exclusive bit-perfect output** straight to a DAC running at 384–768 kHz. Because `earq` taps audio after the macOS mixer, software upsampling is out of scope.

### D. Headroom: steady-state gain vs. L1 peak vs. dynamic limiting

- **`max |H(f)|` is not a worst-case sample-peak bound.** Even a *cut-only* minimum-phase filter (for example `-3 dB` at 1 kHz, Q 4) shifts phase across frequencies so its impulse-response L1 norm exceeds 1.0 (~1.36), meaning a worst-case bounded waveform can exceed 0 dBFS.
- **Inter-sample peaks (ISP):** Even if every digital sample is `<= 0 dBFS`, analog reconstruction inside a DAC can overshoot by +0.5 to +2 dB on hot masters.
- **Tradeoff:**
  - *Dynamic peak attenuation* (reactive limiters / automatic headroom reduction) prevents clipping automatically, but silently changes playback loudness mid-track and biases A/B comparisons.
  - *Static steady-state attenuation* (`-max(|H_L|, |H_R|) - 1.0 dB`, what `earq` uses) keeps A/B loudness completely stable and predictable, paired with post-DSP peak monitoring (`earq status` / menubar clipping flag). Leave an extra 1–2 dB of preamp margin if listening to heavily compressed masters. Preamp only stabilizes loudness for one profile; to compare different presets or Off at equal estimated loudness, turn on `switch.level_match` (an analytic estimate that only attenuates, see the [spec](specs/earq.md)).

### E. Upstream macOS mixer vs. exclusive bit-perfect driver

The actual fidelity boundary in `earq` is **not** `earq_dsp`—it is the macOS Core Audio mixer upstream of the process tap:
- Music mixes in 32-bit float and, if a track's sample rate differs from your DAC's Audio MIDI Setup rate, macOS performs sample-rate conversion (SRC).
- This is the deliberate architectural tradeoff that buys **zero virtual audio driver**, **zero paid software**, and **native Apple Music support**. In practice, getting the EQ curve right on your own head matters orders of magnitude more than mixer vs. exclusive mode.
