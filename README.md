# earq

**Headphone EQ for macOS—with no virtual audio driver, no paid software, and no slider UI.**

`earq` is a lightweight macOS menubar app (`earqd`) paired with an agent-driven JSON CLI (`earq`) that applies 64-bit parametric EQ to Apple Music (or any app) and routes it to your USB DAC via Core Audio process taps.

Instead of dragging tiny dots on a graph, you talk to your coding agent while you listen. Your menubar is a clean **Preset A / Preset B / Off** switch. Everything lives in plain, git-versioned JSON files.

---

## Why earq

- **No virtual audio driver.** Uses macOS 14.4+ Core Audio process taps (`AudioHardwareCreateProcessTap`) with a private aggregate device—zero kexts, zero AudioServerPlugIns, zero leftover system audio devices if it crashes.
- **No paid software, zero dependencies.** Pure Swift + a tiny C11 real-time DSP engine (`earq_dsp`) built against macOS system frameworks.
- **64-bit Cytomic TPT-SVF DSP.** Double-precision State Variable Filters in a lock-free C11 IOProc (zero Swift/ARC/allocations on the audio thread), with linear parallel crossfading so A/B/Off switching and live edits never click or overshoot.
- **Personalised to *your* head, without ear fatigue.** Uses a four-step workflow—measurement-based bass (`--up-to 1000` from AutoEq), then by-ear treble personalisation using short overlapping `1/3`-octave pink-noise chunks, mark-on-the-fly hotkeys, and auto-stopping OFF-vs-ON audition bursts so you think and reply in silence.
- **Built for hearing safety.** Independent sweep level starting at `-45 dBFS`, a non-agent-overridable `-20 dBFS` post-DSP tone ceiling, route-bound local arming in the menubar, and automatic abort on sleep or DAC unplug.
- **Inspectable & git-native.** Every profile is a readable `<name>.json` file in `~/Library/Application Support/earq/profiles/` (a standard git repo). AutoEq `ParametricEQ.txt` import/export included.

---

## Quick start

```bash
# 1. Build earqd.app and the earq CLI (see docs/building.md for self-signed TCC signing)
SIGN_IDENTITY="earq-dev" ./scripts/bundle-earqd.sh

# 2. Launch the menubar daemon
open build/earqd.app

# 3. Verify install, signing, devices, and permissions
./build/earq doctor
./build/earq devices
```

Then point your agent at `skills/earq-setup/SKILL.md` and say *"set up my headphones"*.

---

## Menubar & CLI at a glance

- **Menubar (`earqd.app`):** Switch **Preset A / Preset B / Off / Detach**, pick **Slot A / Slot B** profiles and your **Output** DAC, arm tones locally for the active route, and inspect live sample rate, status, and all CLI-managed config values (ghosted with tooltips).
- **CLI (`earq`):** 18 JSON-first commands driven by the agent (`status`, `doctor`, `devices`, `use`, `slots`, `config`, `profile list|show|apply|export|curve`, `autoeq search|import`, `tone sweep|audition|mark|stop|status`).

---

## Documentation

- [Usage guide](docs/usage.md) — daily menubar listening, tuning headphones with your agent, hotkeys, safety, and troubleshooting.
- [Building, signing & installing](docs/building.md) — SwiftPM build, creating a free local self-signed cert so macOS TCC permissions survive rebuilds, and hardware verification.
- [Architecture](docs/architecture.md) — Core Audio private aggregate/tap lifecycle, C11 real-time DSP boundary, IPC, and safety invariants.
- [DSP design & tradeoffs](docs/dsp.md) — 64-bit Cytomic TPT-SVF, IIR vs. FIR taps, Nyquist cramping, headroom/L1 peaks, and mixer vs. bit-perfect tradeoffs.
- [Full specification](docs/specs/earq.md) — complete feature inventory, DSP math, CLI contracts, and design rationale.
- [Guided setup skill](skills/earq-setup/SKILL.md) — the 4-step agent workflow for tuning any pair of headphones.
