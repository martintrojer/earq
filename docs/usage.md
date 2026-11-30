# Usage Guide

`earq` has two halves: the **menubar app (`earqd.app`)** that you click during daily listening, and the **agent-driven CLI (`earq`)** that your coding agent runs when setting up or tweaking headphones.

---

Every ear is different, so earq personalizes twice: it finds **your** EQ for each headphone, and it adapts **its own testing** to how you hear (via the optional EQ school and your listener profile). You never need to touch sliders; your agent drives everything while you listen.

## 1. First-time setup

1. **Install from the prebuilt DMG** (recommended): download `earq-<version>-macos-<arch>.dmg` from GitHub Releases, double-click it, and drag **`earqd.app`** to **Applications**. Then open the macOS **Terminal** app (`⌘ Space` → type `Terminal` → press Return) and run:
   ```bash
   bash /Volumes/earq*/install.sh
   ```
   This clears the macOS quarantine flag (ad-hoc signed release), links `/usr/local/bin/earq`, installs the `earq-setup` skill into `~/.agents/skills/` and `~/.claude/skills/` (a small stub that runs `earq skill`, so it stays current with the app), initializes the profiles git repo, and launches `earqd.app`. *(Prefer building from source or keeping TCC grants across upgrades? See [Building & signing](building.md).)*
2. **Set your DAC sample rate:** Open **Audio MIDI Setup**, pick your USB DAC, and set it to **96 kHz** (see [DSP design & tradeoffs](dsp.md) for why 96 kHz is the recommended default).
3. **Launch `earqd.app`** — it appears in the macOS menubar with no dock icon.
4. **Pick your output DAC:** Open the menubar → **Output** → select your USB DAC. `earq` requires an explicit output device so headphone EQ never silently applies to laptop speakers or AirPods.
5. **Grant System Audio Recording permission:** Start a track in **Music**, switch `earq` to **Off** or **Preset A**, and approve the macOS System Audio Recording prompt. *(Note: after upgrading an ad-hoc signed release, you may need to re-toggle `earqd` in System Settings → Privacy & Security → Screen & System Audio Recording.)*
6. **Verify everything:** In `earq status`, check `config.output.device` (your DAC UID), `io.sample_rate` and `tcc: "granted"`. In `earq doctor`, look for the `checks[]` entry with `check: "tcc"` and `status: "ok"`.

---

## 2. Everyday listening (the menubar)

| Menu item | What it does |
| --- | --- |
| **Preset A / Preset B** | Applies Slot A or Slot B for the **active headphone** with a clickless 10 ms linear crossfade. |
| **Off (bypass)** | Flat passthrough on your configured DAC, using the previously active slot's preamp so A ↔ Off comparisons don't jump in volume. |
| **Headphone** | Switch between any number of headphones (`arya`, `ar5000`, `hd650`, …). Each headphone remembers its own **Preset A** and **Preset B** slots. |
| **Slot A / Slot B** | Assign any two profiles belonging to the active headphone (e.g. `main` vs `warm` or `autoeq`) for A/B testing without touching your other headphones. |
| **Output** | Choose the target USB DAC. If the DAC is unplugged, `earq` releases the tap so Music isn't silenced, and reattaches when it returns. |
| **Allow Test Tones** | Local safety confirmation required once per output route before any sweep or audition tone can play. |
| **Detach audio tap (global off)** | Global earq off (in the bottom section above Quit): releases the Core Audio tap completely regardless of headphone, so macOS plays Music directly to the system output. |
| **Ghosted items** | Live read-only view of sample rate, input source, headroom, and CLI-managed settings (hover any item to see the `earq config` command that changes it). |

**Volume:** Leave your DAC at maximum and control music volume in **Music** (or your hardware headphone amp) as usual.

---

## 3. Tuning a pair of headphones with your agent

Make sure `earqd.app` is running and the skill is installed (Step 1 above; `earq skill install` does it any time). Open your coding agent (**Claude Code**, **Codex**, **Cursor**, **pi**, etc.), put on your headphones, and say:

> *"Set up my headphones with earq."*

The agent drives the CLI while you listen and answer short questions:

1. **Step 1 — Bass from measurement:** The agent searches AutoEq (`earq autoeq search`), lets you pick a measurer, and imports only the bass-region filters (`--up-to 1000`), since headphone bass is consistent from head to head when the seal is good.
2. **Step 2 — Treble by ear (low-fatigue):**
   - Click **Allow Test Tones on …** in the menubar.
   - The agent runs three short overlapping `1/3`-octave pink-noise chunks (`800–4500`, `3200–11500`, `8500–16000 Hz`). Each stops automatically to silence.
   - Before each sweep the agent tells you what you'll hear and what a peak (a harsh, whistly or ringing edge poking out of the hiss) or a dip (the hiss briefly thinning or going hollow) sounds like.
   - Press **⌘'** (Command + apostrophe) the moment something sticks out, then just tell the agent "peak" or "dip". It is the only hotkey, it works whichever app is in front, and it exists only while a sweep plays (the menubar also has **Stop**). The agent rehearses it once with a short tone before the first scan. If it doesn't work, turn off **Secure Keyboard Entry** in your terminal's menu, or use the menubar Stop.
   - The agent starts from **measurement hints** (`earq profile hints`): narrow problem areas from the AutoEq data for your headphone, scanned as short windows (optionally repeated with `--loops`). If you hear nothing, it slows down, repeats, or switches signal (`pink-oct`, `pink-sixth`, `warble`, `sine`, `--pulse`) — or skips hunting and plays an OFF-vs-ON burst at the hint.
   - Ignore broad ear-canal loudness (~3 kHz rise, >12 kHz natural roll-off)—only mark sharp local spikes/holes.
   - In silence, the agent plays short ~5.5 s **OFF-vs-ON** (or **A-vs-B** bracket) audition bursts that auto-stop to silence so you can dial in the top 2–4 anomalies without ear fatigue.
   - Play 15–30 s of familiar music between chunks to reset your ears. Optionally run a quick L/R alternating check (`--channel alt-lr`) and reseat the headphones to confirm per-ear differences.
3. **Step 3 — Tilt:** Play familiar music while the agent applies small shelf-voicing tilt steps (`+` brighter, `-` warmer, with or without excluding the midrange) and compares against Step 2 in Slot B.
4. **Step 4 — Preference tweaks:** Pick from common taste adjustments (sub-bass, tighter kick drums, soundstage, voice presence, detail, air), compare A vs. B, and optionally lock the finished profile.

---

### EQ school (optional)

Before the first real scan, the agent can offer a few minutes of training. It starts with obvious examples and a quiz: you hear a normal burst of sound, then the same sound changed, and say whether the change was a peak (brighter) or a dip (duller). Once you can tell them apart, it hides peaks and dips of known size in short sweeps through a smooth region of your headphone's measurement; you press **⌘'** when you hear one, and the agent tells you afterwards what was there. Some sweeps have nothing hidden, to check for guessing. The agent always explains first and waits for you to say "go" before playing anything.

Everything is stored in your **listener profile** (`~/Library/Application Support/earq/listener.json`): your reaction time, the smallest peaks and dips you reliably hear, and which test sound and speed work best for you. It carries over to every headphone and future session, and the agent uses it to tune the real scans (for example your own reaction delay instead of a guess, and your easiest signal). Ask the agent "what have you learned about my hearing?" to see it, or "reset my listener profile" to start over.

## 4. Hearing safety during sweeps & auditions

- **Music's volume slider does not attenuate tones.** Tones are generated inside `earqd` and sent directly to your DAC.
- Tones always start conservatively at **`-45 dBFS`** with a 50 ms fade-in/fade-out and auto-stop by sample count.
- `earqd` enforces a compiled **`-20 dBFS` post-DSP peak ceiling** that neither the agent nor `config.json` can raise. (Note: dBFS is a digital ceiling, not an SPL guarantee—turn down your hardware amp if using very sensitive headphones or IEMs.)
- Local tone arming is bound to the current output route and automatically resets on route change, DAC unplug, Mac sleep, or daemon restart.

---

## 5. Profiles, history, and syncing

Profiles live as plain JSON files grouped by headphone in `~/Library/Application Support/earq/profiles/<headphone>/<profile>.json` (for example `arya/main.json`, `arya/warm.json`, `ar5000/main.json`).

- **Undo / history:** The agent commits the profiles git repo after each setup step (`"step 1: bass from measurement"`, etc.). Use standard `git log` / `git checkout` in `profiles/` to inspect or revert any stage.
- **Sync across Macs:** Add a git remote to `~/Library/Application Support/earq/profiles/` and push/pull like any repo.
- **Import / export:** Use `earq autoeq import <name-or-file-or-url> --name <profile>` to bring in any AutoEq `ParametricEQ.txt`, and `earq profile export <name> --raw` to share it with other tools.

---

## 6. Troubleshooting

| Symptom | Check / fix |
| --- | --- |
| `daemon_not_running` from CLI | Launch `earqd.app` (`open /Applications/earqd.app`). |
| Audio is silent when Preset A or Off is active | Run `earq doctor`. If the `tcc` check reports permission denied while Music is playing, re-enable `earqd` in *System Settings → Privacy & Security → Screen & System Audio Recording* and make sure `earqd.app` is signed with a stable self-signed certificate ([Building & signing](building.md)). |
| Tone command refused with `not_armed` | Click **Allow Test Tones on …** in the menubar (required again after sleep, DAC reconnect, or restart). |
| `config_invalid` on status line | A hand-edit to `~/Library/Application Support/earq/config.json` has invalid JSON or out-of-range values. `earqd` keeps the last good config until you fix or delete the file. |
| Clipping warning on status line (music clipped in the last 3 s) | Lower `preamp_db` in the active profile (or switch `headroom.mode` to `auto`). |
