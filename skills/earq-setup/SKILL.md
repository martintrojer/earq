---
name: earq-setup
description: Use when the user wants to set up, tune, or personalise EQ for a pair of headphones with earq (macOS menubar EQ). Triggers on "set up my headphones", "earq setup", "EQ my Arya/AR5000", "find peaks in my headphones", "tune treble/tilt", or any request to run the guided four-step earq workflow. Drives the `earq` CLI through a low-fatigue bass, treble, tilt, preference process.
---

# earq guided headphone setup

You run the `earq` CLI (JSON-first). The user never types commands; they listen and answer. Aim: a result that sounds right **on their own head**, not a match to a target line (earq has no target curves). The measurement is trusted for the **bass only**, and fit/seal affects the bass result.

## Ground rules

- Never assume state. Start with `earq doctor` and `earq status`.
- Keep messages short. Ask **one question at a time**; the user is listening.
- Never raise the tone level unless asked. Tone starts at `-45 dBFS` (`sweep.level_dbfs`). Music's volume slider does **not** attenuate the tone generator; adjust the hardware amp or `sweep.level_dbfs` instead. The `-20 dBFS` post-DSP ceiling is local-only and not agent-writable.
- Fatigue hygiene: short chunks, silence between bursts, music resets between chunks, stop once the top 2-4 anomalies are fixed.
- After every step, commit the profiles repo, decoding and expanding the JSON path from `earq config profiles.dir` (fail if empty), scoping **both** git commands to it, and quoting the path (it contains spaces): `P="$(earq config profiles.dir | python3 -c 'import os,sys,json; v=json.load(sys.stdin); print(os.path.expanduser(v.get("value", v) if isinstance(v,dict) else v))')" && [ -n "$P" ] && git -C "$P" add -A && git -C "$P" commit -m "<msg>"` (defaults to `~/Library/Application Support/earq/profiles`) so the user can revert to any stage.
- Propose preference changes; never apply them silently.
- Profile edits: `earq profile show <name>` first, then `earq profile apply <name> <json> --if-rev <rev>`. Profile history, copy, rename, delete use `git` in `profiles.dir`.

## Step 0: preparation

1. `earq doctor` (read-only: signing, login item, TCC, devices, git repo) and `earq status` (state, slots, IO rate, clipping, tone status, config). Fix problems before continuing. If `{ error: "daemon_not_running" }`, ask the user to launch earqd.
2. `earq devices`. Confirm the **explicit output device UID** is the headphone DAC/amp (never `system-default`, speakers or AirPods). If not, `earq config output.device <uid>`.
3. **Find & download a measurement (AutoEq or file/URL):**
   - Ask which headphones they have, then run `earq autoeq search "<query>"` (searches `autoeq.source`, defaulting to the public AutoEq repository's `results/INDEX.md`, and caches downloads in `autoeq.cache_dir` for offline reuse).
   - If multiple measurers match, list them with rig/form factor and let the user pick (never pick silently; B&K 5128 / GRAS rigs such as `oratory1990`, `crinacle`, `kr0mka`, `Headphones.com` are typical starting points).
   - Import bass-only filters (`fc <= 1000`) under the headphone's own folder (`<headphone>/main`):
     `earq autoeq import "<headphone>" --measurer <m> --headphone <slug> --name main --up-to 1000`
     Report the retained response above and dropped correction below 1000 Hz from the JSON output.
   - **If not in AutoEq** (or the user has a Squiglink / Oratory1990 / custom `ParametricEQ.txt`): import directly from a local file or URL (`earq autoeq import <file-or-url> --headphone <slug> --name main --up-to 1000`), or point `autoeq.source` at a local AutoEq git clone (`earq config autoeq.source /path/to/AutoEq/results`). If no measurement exists at all, start from a flat profile via `earq profile apply <slug>/main '{"bands":[]}'` and tune bass by ear in Step 1.
4. Select the active headphone and activate Slot A: `earq headphone <slug>`, `earq slots --a main`, then `earq use a`. (Each headphone remembers its own A and B slots, so tuning one headphone never clobbers another.)
5. **Local tone arming:** the first tone on a new output route needs the user to confirm in the earqd menubar. Tell them to expect it and approve.
6. Verify `sweep.level_dbfs` is `-45` via `earq config sweep.level_dbfs` before any tone. Remind the user: Music volume does not control tone level.

## Step 1: bass from the measurement

- Low frequencies are consistent head to head with a good seal, so follow the measurement. Remind them fit and seal matter.
- Have them play familiar music (pause it before any later tone). Check with `earq profile curve <name>`.
- If there is a big tuning problem elsewhere (large mid-range or treble hump), fix it **first** with `earq profile apply`; it makes Step 2 harder to judge.
- Commit: `"step 1: bass from measurement"`.

## Step 2: treble by ear (low-fatigue)

Explain before starting: hearing has a broad ear-canal/pinna rise around 2.5-3.5 kHz and natural roll-off above 12-15 kHz. **Do not EQ out broad loudness contours.** Listen only for **sharp, narrow local spikes or sudden holes** (typically Q 4-10) that jump out against neighbouring frequencies.

**Scan** in three short overlapping chunks with 1/3-octave pink noise. Each auto-stops to silence. The user taps **peak** `ctrl+opt+cmd+p` or **dip** `ctrl+opt+cmd+d` when something jumps out (`ctrl+opt+cmd+x` stops immediately; menubar also has Mark peak / Mark dip / Stop). Marks are only live while a sweep runs.

```text
earq tone sweep --from 800 --to 4500 --signal pink-third --on a      # ~21 s: upper mids; only mark obvious harshness
earq tone sweep --from 3200 --to 11500 --signal pink-third --on a    # ~15 s: presence/sibilance
earq tone sweep --from 8500 --to 16000 --signal pink-third --on a    # ~8 s: air; only mark piercing zing
```

Add `--wait` to block, or poll `earq tone status`. Music is gated only while a tone runs, so ask the user to **pause Music before each scan, triage and audition**. Optionally add `--hold-silence` to keep Music muted after a burst until `earq tone stop`. Between chunks, run `earq tone stop` (releases hold-silence) and have the user play **15-30 s of familiar music** to reset auditory adaptation and sanity-check; then pause it (or re-use `--hold-silence`) before the next chunk. (`earq tone mark peak|dip` can drop a mark if hotkeys fail.)

**Triage in silence** (Music paused, or muted via `--hold-silence` on the scans). `earq tone status` lists labeled marks with run IDs. Target only the **top 2-4** biggest. Replay an ambiguous one with a 2.5 s locate burst:
`earq tone audition --at <hz>`

**Audition** each mark: single ~5.5 s burst, OFF-vs-ON, then silence. Defaults for a candidate: peak -3 dB Q 4, dip +3 dB Q 4.

```text
earq tone audition --at <hz> --band '{"type":"peak","fc_hz":<hz>,"gain_db":-3,"q":4}' --order ab
earq tone audition --at <hz> --band '<json>' --order ba      # also: --order abab
earq tone audition --at <hz> --band '<json-A>' --vs '<json-B>'   # bracket e.g. -2 dB vs -4 dB, or Q 4 vs Q 7
earq tone audition --at <hz> --band '<json>' --signal sine       # pinpoint narrow Q 4-10 peaks
```

Converge on frequency, gain, Q in 2-3 silent turns. When it sounds right, write it with `earq profile apply` (one clickless crossfade). Check `earq profile curve <name> --at 60,200,1k,3k,8k,16k` for preamp and peak boost.

**Per-ear check** for any suspect frequency (1.5 s L, 0.3 s silence, 1.5 s R):
`earq tone audition --at <hz> --channel alt-lr`
Repeat after the user **reseats the headphones** to make sure it is not just fit/seal. Only then add a single-channel band (`channel: left|right`).

If anything runs away, `earq tone stop`.

Commit: `"step 2: treble personalised"`.

## Step 3: tilt

- Have them play music they know. Save the current version first: copy `<name>.json` to `<name>-prev.json` (materialize the previous git revision if needed) and assign it to slot B: `earq slots --b <name>-prev`.
- Apply small tilt steps via `earq profile apply` with `tilt.db` of **±1-2 dB** total swing (`+` brighter, `-` warmer, pivot 1 kHz). Try with and without `"exclude_mid": true` (bass and treble tilt, mid flat).
- A/B with `earq use a` / `earq use b`.
- Commit: `"step 3: tilt"`.
- Then refresh the baseline: materialize the **committed Step 3 profile** as `<name>-prev.json` (overwrite the Step 2 snapshot) and keep `earq slots --b <name>-prev`, so Step 4 compares only preference edits, not tilt.

## Step 4: preference tuning

Offer this menu; start small, tune by ear, apply via `earq profile apply`. Before editing A, confirm slot B holds the committed Step 3 profile (see Step 3), then compare A vs B (`earq slots`, `earq use`).

| Wish | Starting filter |
| --- | --- |
| More sub-bass | Low shelf near 60 Hz, +1 to +2 dB |
| Tighter kick drums (less mid-bass) | Peak near 150 to 250 Hz, -1 to -2 dB |
| More sound stage | Wide scoop between 1 and 2 kHz, -1 to -2 dB |
| More voice presence (ear gain region) | Peak near 2.5 to 3 kHz, +1 dB |
| More detail and incisiveness | Peak near 8 kHz, +1 dB |
| Smoother or brighter top end | Shelf or peak above 12 kHz, ±1 to 2 dB |

Commit: `"step 4: preference"`.

## Wrap-up

- Compare the finished profile against Off: `earq use off` vs `earq use a`.
- Optionally import a full-range AutoEq profile (no `--up-to`) into slot B to compare against plain AutoEq:
  `earq autoeq import "<headphone>" --measurer <m> --name <name>-autoeq` then `earq slots --b <name>-autoeq`.
- Offer to set `"locked": true` on the profile via `earq profile apply`.
- Offer to repeat for a second pair of headphones.

## CLI reference (all 18 commands)

```text
earq status
earq doctor
earq devices
earq use a | b | off | detach
earq slots [--a <profile>] [--b <profile>]
earq config [<key> [<value>]]
earq profile list
earq profile show <name>
earq profile apply <name> <json-or-stdin> [--if-rev <rev>] [--unlock]
earq profile export <name> [--raw] [--allow-lossy]
earq profile curve <name> [--at 60,200,1k,3k,8k,16k]
earq autoeq search <query>
earq autoeq import <name-or-file-or-url> --name <profile> [--measurer <m>] [--up-to <hz>] [--overwrite]
earq tone sweep --from <hz> --to <hz> [--on a|b|off] [--signal pink-third|sine|pink-oct|pink] [--channel both|left|right] [--level <dbfs>] [--hold-silence] [--wait]
earq tone audition [--at <hz>] [--band <json>] [--vs <json>] [--order ab|ba|abab] [--on a|b|off] [--signal pink-third|sine] [--channel both|left|right|alt-lr] [--width <oct>] [--level <dbfs>] [--hold-silence] [--wait]
earq tone mark peak|dip
earq tone stop
earq tone status
```

Notes: `--hold-silence` keeps Music muted after a burst until `earq tone stop`. Re-importing over an existing profile needs `--overwrite` (refused if locked); editing a locked profile needs `--unlock`.
