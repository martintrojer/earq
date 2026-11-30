<p align="center">
  <img src="assets/icon.png" width="96" alt="earq icon">
</p>

# earq

**Every head and ear is different.** Measurement rigs get the bass right, but above 1 kHz your headphones behave differently on *your* head than on any dummy rig. To get the most out of your headphones, tune them to your own ears — not a target line.

`earq` is a free, zero-driver macOS menubar EQ (`earqd`) driven by your coding agent (`earq` JSON CLI): talk while you listen, switch **Preset A / Preset B / Off** from the menubar.

## Why earq

- **No virtual driver.** Uses macOS 14.4+ Core Audio process taps with a private aggregate device — zero kexts or leftover system devices on crash.
- **Zero dependencies.** Pure Swift + a small C11 DSP engine built against system frameworks.
- **64-bit TPT-SVF DSP.** Lock-free C11 IOProc (no Swift/ARC on the audio thread) with clickless linear crossfading on preset switches and live edits.
- **Low-fatigue by-ear tuning.** Uses a 4-step method: AutoEq bass (`--up-to 1000`), measurement-guided short sweeps with a single Esc stop key, and auto-stopping OFF-vs-ON audition bursts so you reply in silence.
- **Learns how you listen.** Optional EQ school hides known peaks and dips for you to find, then remembers your reaction time, what you can hear, and which test sounds suit you, and tunes every later session to you.
- **Hearing safety built in.** Tones start at `-45 dBFS`, require local menubar arming per output route, abort on sleep/unplug, and pass a hard `-20 dBFS` post-DSP ceiling the agent cannot raise.
- **Plain, git-native profiles.** Readable JSON files in `~/Library/Application Support/earq/profiles/`, with AutoEq `ParametricEQ.txt` import/export.

## Quick start

1. Download the latest `.dmg` from [GitHub Releases](../../releases), double-click it to open, and drag **`earqd.app`** to **Applications**.
2. Open macOS **Terminal** (press `⌘ Space`, type `Terminal`, press Return) and paste:

```bash
bash /Volumes/earq*/install.sh
```

This clears Gatekeeper quarantine, links the `earq` CLI onto your `PATH`, installs the `earq-setup` skill for Claude Code / Codex / Cursor / pi, and launches `earqd.app`.

3. Open your AI coding agent (**Claude Code**, **Codex**, **Cursor**, **pi**, etc.) and say *"set up my headphones with earq"*.

See [Usage guide](docs/usage.md) for daily listening and [Building & signing](docs/building.md) to build from source or optionally sign with a local certificate.

## Menubar & CLI

- **Menubar (`earqd.app`):** Pick your **Headphone** (unlimited headphones, each remembering its own A/B slots), switch **Preset A / Preset B / Off / Detach**, assign **Slot A / B** and **Output**, arm tones for the current route, and inspect live rate/status/config.
- **CLI (`earq`):** JSON-first commands for the agent (`version`, `status`, `doctor`, `devices`, `headphone`, `use`, `slots`, `config`, `profile`, `autoeq`, `tone`).

## Docs

- [Usage guide](docs/usage.md) — daily listening, tuning workflow, hotkeys, safety, troubleshooting.
- [Building & signing](docs/building.md) — build/test commands, local self-signed cert for TCC, install steps.
- [Architecture](docs/architecture.md) — Core Audio tap lifecycle, C11 RT boundary, IPC, invariants.
- [DSP & tradeoffs](docs/dsp.md) — TPT-SVF, IIR vs. FIR taps, Nyquist cramping, 44.1 vs. 96 kHz, headroom.
- [Full spec](docs/specs/earq.md) — complete feature inventory and contracts.
- [Setup skill](skills/earq-setup/SKILL.md) — 4-step guided tuning skill for your agent.
