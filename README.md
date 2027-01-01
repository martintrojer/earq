<p align="center">
  <img src="assets/icon.png" width="96" alt="earq icon">
</p>

# earq

*Headphone EQ that learns your ears, and how you hear.*

**Every ear is different, in two ways:**

1. **Your headphones sound different on your head.** Measurement rigs get the bass right, but above 1 kHz a headphone behaves differently on *your* head than on any dummy head. A published AutoEq curve is a starting point, not your answer.
2. **You hear differently from everyone else.** Some people catch small peaks right away while others miss even large dips (dips are harder for everyone); reaction times vary a lot; some hear faults best in pink noise, others in a wobbling tone. A one-size-fits-all sweep tool fails most listeners.

**earq adapts to both.** An optional **EQ school** hides known peaks and dips for you to find, measures what you can hear, how fast you react and which test sounds work for you, and remembers it across every headphone you tune.

**Setup is guided by an AI agent** (Claude Code, Codex, Cursor, pi) — say *"set up my headphones with earq"*. Instead of sliders and frequency graphs, the agent imports your headphone's measurement, teaches you what to listen for, plays short test sounds, asks what you heard, and builds the EQ from your answers. Afterwards earq sits in the menubar: **Preset A / Preset B / Off**.

## Why earq

- **Personal EQ per headphone.** Measurement for the bass, your ears for the treble: the agent imports the AutoEq data for your headphone, then hunts the narrow peaks and dips that are specific to your head, guided by where the measurement says to look.
- **A tool that learns you.** A persistent **listener profile** (reaction time, the smallest peaks and dips you reliably hear, your easiest test signal and sweep speed) feeds every scan. Faults you can't hear by ear are auditioned A/B instead of hunted; your stops are corrected by your own reaction time, not a guess.
- **Low-fatigue by design.** Short sweeps, one **⌘'** key to stop, then just say "peak" or "dip". Auto-stopping OFF-vs-ON bursts let you answer in silence.
- **Compare instantly.** Unlimited headphones, each remembering its own **A/B** pair, with clickless switching against **Off**. Optional loudness matching keeps a louder preset from winning by volume, and opt-in global hotkeys switch A/B/Off while you listen.
- **Hearing safety built in.** Tones start at `-45 dBFS`, need your local OK per output, abort on sleep/unplug, and pass a hard `-20 dBFS` ceiling the agent cannot raise.
- **Yours, in plain files.** Profiles and your listener profile are readable JSON in a git repo; AutoEq `ParametricEQ.txt` import/export.

**Under the hood:** no virtual audio driver (macOS 14.4+ Core Audio process taps, private aggregate device), zero dependencies, and a 64-bit TPT-SVF DSP engine in a lock-free C11 audio callback. See [Architecture](docs/architecture.md) and [DSP & tradeoffs](docs/dsp.md).

## Quick start

### Homebrew (recommended)

```bash
brew install --cask martintrojer/tap/earq
```

Then launch **earqd.app** from Applications (and optionally run `earq skill install`).

### Manual DMG install

1. Download the latest `.dmg` from [GitHub Releases](../../releases), double-click it to open, and drag **`earqd.app`** to **Applications**.
2. Open macOS **Terminal** (press `⌘ Space`, type `Terminal`, press Return) and paste:

```bash
bash /Volumes/earq*/install.sh
```

This clears Gatekeeper quarantine, links the `earq` CLI onto your `PATH`, installs the `earq-setup` skill for Claude Code / Codex / Cursor / pi, and launches `earqd.app`. The skill's instructions are built into the CLI (`earq skill`), so updating earq updates them; nothing else to reinstall.

3. Open your AI coding agent (**Claude Code**, **Codex**, **Cursor**, **pi**, etc.) and say *"set up my headphones with earq"*.

See [Usage guide](docs/usage.md) for daily listening and [Building & signing](docs/building.md) to build from source or optionally sign with a local certificate.

## Menubar & CLI

- **Menubar (`earqd.app`):** Pick your **Headphone** (unlimited headphones, each remembering its own A/B slots), switch **Preset A / Preset B / Off / Detach**, assign **Slot A / B** and **Output**, arm tones for the current route, and inspect live rate/status/config.
- **CLI (`earq`):** JSON-first and self-describing: `earq help` lists every command, option and default as JSON; `earq <command> --help` explains one. Agents explore it instead of relying on docs.

## Docs

- [Usage guide](docs/usage.md) — daily listening, tuning workflow, EQ school, safety, troubleshooting.
- [Building & signing](docs/building.md) — build/test commands, local self-signed cert for TCC, install steps.
- [Architecture](docs/architecture.md) — Core Audio tap lifecycle, C11 RT boundary, IPC, invariants.
- [DSP & tradeoffs](docs/dsp.md) — TPT-SVF, IIR vs. FIR taps, Nyquist cramping, 44.1 vs. 96 kHz, headroom.
- [Full spec](docs/specs/earq.md) — complete feature inventory and contracts.
- [Roadmap](docs/roadmap.md) — deferred ideas (blind A/B and more), not commitments.
- [Setup skill](skills/earq-setup/SKILL.md) — the guided tuning workflow, also served by `earq skill`.
