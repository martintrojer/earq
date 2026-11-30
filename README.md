<p align="center">
  <img src="assets/icon.png" width="96" alt="earq icon">
</p>

# earq

**Headphone EQ for macOS — no virtual audio driver, no paid software, no slider UI.**

`earq` pairs a minimal macOS menubar app (`earqd`) with an agent-driven JSON CLI (`earq`) to apply 64-bit parametric EQ to Apple Music (or any app) and route it to your USB DAC. Talk to your agent while you listen; switch **Preset A / Preset B / Off** from the menubar.

## Why earq

- **No virtual driver.** Uses macOS 14.4+ Core Audio process taps with a private aggregate device — zero kexts or leftover system devices on crash.
- **Zero dependencies.** Pure Swift + a small C11 DSP engine built against system frameworks.
- **64-bit TPT-SVF DSP.** Lock-free C11 IOProc (no Swift/ARC on the audio thread) with clickless linear crossfading on preset switches and live edits.
- **Low-fatigue by-ear tuning.** Uses a 4-step method: AutoEq bass (`--up-to 1000`), short overlapping pink-noise chunks with mark hotkeys, and auto-stopping OFF-vs-ON audition bursts so you reply in silence.
- **Hearing safety built in.** Tones start at `-45 dBFS`, require local menubar arming per output route, abort on sleep/unplug, and pass a hard `-20 dBFS` post-DSP ceiling the agent cannot raise.
- **Plain, git-native profiles.** Readable JSON files in `~/Library/Application Support/earq/profiles/`, with AutoEq `ParametricEQ.txt` import/export.

## Quick start

1. Download the latest `.dmg` from [GitHub Releases](../../releases), open it, and drag **`earqd.app`** to **Applications**.
2. Clear Gatekeeper quarantine (ad-hoc signed release), link the CLI, and launch:

```bash
xattr -dr com.apple.quarantine /Applications/earqd.app
ln -sf /Applications/earqd.app/Contents/MacOS/earq /usr/local/bin/earq
open /Applications/earqd.app
earq doctor && earq devices
```

Point your agent at `skills/earq-setup/SKILL.md` (also inside the DMG) and say *"set up my headphones"*. See [Building & signing](docs/building.md) to build from source or optionally sign with a local certificate.

## Menubar & CLI

- **Menubar (`earqd.app`):** Switch **Preset A / Preset B / Off / Detach**, assign **Slot A / B** and **Output**, arm tones for the current route, and inspect live rate/status/config.
- **CLI (`earq`):** 18 JSON-first commands for the agent (`status`, `doctor`, `devices`, `use`, `slots`, `config`, `profile`, `autoeq`, `tone`).

## Docs

- [Usage guide](docs/usage.md) — daily listening, tuning workflow, hotkeys, safety, troubleshooting.
- [Building & signing](docs/building.md) — build/test commands, local self-signed cert for TCC, install steps.
- [Architecture](docs/architecture.md) — Core Audio tap lifecycle, C11 RT boundary, IPC, invariants.
- [DSP & tradeoffs](docs/dsp.md) — TPT-SVF, IIR vs. FIR taps, Nyquist cramping, 44.1 vs. 96 kHz, headroom.
- [Full spec](docs/specs/earq.md) — complete feature inventory and contracts.
- [Setup skill](skills/earq-setup/SKILL.md) — 4-step guided tuning skill for your agent.
