---
name: earq-setup
description: Use when the user wants to set up, tune, or personalise EQ for a pair of headphones with earq (macOS menubar EQ). Triggers on "set up my headphones", "earq setup", "EQ my Arya/AR5000", "find peaks in my headphones", "tune treble/tilt", or any request to run the guided four-step earq workflow. Drives the `earq` CLI through a low-fatigue bass, treble, tilt, preference process.
---

# earq guided headphone setup

You run the `earq` CLI (JSON-first). The user never types commands; they listen and answer. earq personalizes twice: the EQ for this headphone, and the method for finding it (the listener profile, built by EQ school, tells you how this person hears; use it). Aim: a result that sounds right **on their own head**, not a match to a target line (earq has no target curves). The measurement is trusted for the **bass only**, and fit/seal affects the bass result.

## Ground rules

- Never assume state. Start with `earq doctor` and `earq status`.
- Keep messages short. Ask **one question at a time**; the user is listening.
- Never raise the tone level unless asked. Tone starts at `-45 dBFS` (`sweep.level_dbfs`). Music's volume slider does **not** attenuate the tone generator; adjust the hardware amp or `sweep.level_dbfs` instead. The `-20 dBFS` post-DSP ceiling is local-only and not agent-writable.
- Fatigue hygiene: short chunks, silence between bursts, music resets between chunks, stop once the top 2-4 anomalies are fixed.
- After every step, commit the profiles repo, decoding and expanding the JSON path from `earq config profiles.dir` (fail if empty), scoping **both** git commands to it, and quoting the path (it contains spaces): `P="$(earq config profiles.dir | python3 -c 'import os,sys,json; v=json.load(sys.stdin); print(os.path.expanduser(v.get("value", v) if isinstance(v,dict) else v))')" && [ -n "$P" ] && git -C "$P" add -A && git -C "$P" commit -m "<msg>"` (defaults to `~/Library/Application Support/earq/profiles`) so the user can revert to any stage.
- Propose preference changes; never apply them silently.
- Profile edits: `earq profile show <name>` first, then `earq profile apply <name> <json> --if-rev <rev>`. Profile history, copy, rename, delete use `git` in `profiles.dir`.

## Step 0: preparation

1. `earq version`, `earq doctor` (read-only: signing, login item, TCC, devices, git repo) and `earq status` (state, slots, IO rate, clipping, tone status, config). Fix problems before continuing. If `{ error: "daemon_not_running" }`, ask the user to launch earqd.
   - If `doctor` reports `profiles_git` as not a git repository, initialize it (with the same decoded `P` as in the ground rules): `mkdir -p "$P" && git -C "$P" init`. Every step below commits there.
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
7. Commit: `"step 0: <headphone> imported from <measurer> (--up-to 1000)"`.
8. **Know your listener:** run `earq listener`. It holds what earq has learned about this person across all headphones and sessions (reaction time, the smallest peaks and dips they reliably hear, which test signal works best for them). If it has `recommendations`, tell the user briefly ("last time you heard peaks down to 4 dB and found warble easiest") and offer `earq listener apply` to set them for this session. If it has no trials, offer **EQ school** (below) before Step 2.

## Step 1: bass from the measurement

- Low frequencies are consistent head to head with a good seal, so follow the measurement. Remind them fit and seal matter.
- Have them play familiar music (pause it before any later tone). Check with `earq profile curve <name>`.
- If there is a big tuning problem elsewhere (large mid-range or treble hump), fix it **first** with `earq profile apply`; it makes Step 2 harder to judge.
- Commit: `"step 1: bass from measurement"`.

## Step 2: treble by ear (low-fatigue)

Explain before starting: hearing has a broad ear-canal/pinna rise around 2.5-3.5 kHz and natural roll-off above 12-15 kHz. **Do not EQ out broad loudness contours.** Listen only for **sharp, narrow local spikes or sudden holes** (typically Q 4-10) that jump out against neighbouring frequencies.

### The stop key (one key, then talk)

There is exactly **one** hotkey: **Esc** (`sweep.stop_hotkey`) stops the sweep. It only exists while a sweep plays, and the menubar also has **Stop**. The user does not label anything with keys: they press Esc the moment something sticks out, then **tell you** what they heard. `earq tone stop` / `earq tone status` returns `stopped_at.adjusted_hz` (the frequency corrected for reaction time).

Before the first real scan, **rehearse**: tell the user they will hear a short tone, ask them to press **Esc** as soon as it starts, and play `earq tone sweep --from 1000 --to 1000`. Do not continue until they have stopped a tone with Esc.

If a tone command fails with `not_armed`, the user has not allowed test tones yet: ask them to click **Allow Test Tones on <output>** in the earq menubar and confirm.

### Before every sweep: say what to listen for

Right before starting **each** sweep, tell the user in plain words (short, one message):
- **What they will hear:** a soft hiss (pink noise), like gentle rain or a detuned radio, slowly gliding from low to high pitch over about N seconds (compute N from the range and `sweep.octaves_per_second`). It should sound fairly even.
- **A peak:** for a moment the hiss turns **harsher, brighter or "whistly"** - a ringing, tonal or piercing edge that pokes out, like an "sss" or a metallic tint, then fades again as the sweep moves on.
- **A dip:** for a moment the hiss **thins out, sounds hollow, distant or dull**, as if part of it drops away, then comes back.
- **What to ignore:** a gradual, broad change in loudness across the whole sweep (the ear naturally hears around 3 kHz louder, and the top end gently fades). Only sudden, local changes that last about a second or two count.
- **What to do:** press **Esc** the moment something sticks out, then say "peak" or "dip" (and anything else they noticed, e.g. "left ear only", "very sharp"). If nothing sticks out, let it finish - that is a fine result.
- Keep the volume comfortable; the tone starts quiet on purpose.

### Scan plan: measurement hints first

Run `earq profile hints <headphone>/main`. It ranks the narrow peaking filters (Q >= 2) that `--up-to 1000` left out of the measurement, merges neighbours within 1/3 octave, and returns up to 4 windows (`from_hz`, `to_hz`, `kind` peak/dip, `sweep_seconds`, and a milder `audition_band`). Broad filters and shelves are listed under `skipped` and are not hunted (they are broad contours, see above).

- If `earq listener` has recommendations (or EQ school just ran), use its signal, pulse and speed, and skip hints far below the user's `threshold_db` (audition those instead).
- **Show the plan** to the user before starting (e.g. "I'll check around 1.8, 3.6 and 5.1 kHz, about 15 s each").
- Sweep each window (`earq tone sweep --from <from_hz> --to <to_hz> --signal pink-third --on a`), coarse first, then slower if needed. Add `--loops 2` (or 3) so a faint feature gets a second chance; loops are separated by 1 s of silence, max 8 loops and 300 s total.
- Hints come from a **different head and rig**: they say where to look, not what to fix. Never apply them without the user hearing it.
- If `hints` is empty (`fallback` set, or no measurement), use the default chunks below.

### Default chunks (no hints)

Three short overlapping chunks with 1/3-octave pink noise. Each auto-stops to silence:

```text
earq tone sweep --from 800 --to 4500 --signal pink-third --on a      # upper mids; only obvious harshness
earq tone sweep --from 3200 --to 11500 --signal pink-third --on a    # presence/sibilance
earq tone sweep --from 8500 --to 16000 --signal pink-third --on a    # air; only piercing zing
```

Add `--wait` to block, or poll `earq tone status`. Music is gated only while a tone runs, so ask the user to **pause Music before each scan and audition** (or add `--hold-silence`, released by `earq tone stop`). Between chunks, have the user play **15-30 s of familiar music** to reset auditory adaptation; then pause it before the next chunk.

When the user presses Esc: read `stopped_at.adjusted_hz`, ask "peak or dip?" if they did not say, then continue the chunk from just past that point (`--from <adjusted_hz * 1.1>`) after handling it.

### If the user hears nothing

Hearing nothing is a valid result, but one fast pass is not enough for a novice. Before concluding, offer (one at a time, with silence and a music break in between, max ~3 extra passes per region):
1. **Slower and repeated:** `earq config sweep.octaves_per_second 0.06` (or 0.03), then repeat the window with `--loops 2`.
2. **A different signal** (`--signal`, all RMS-matched): `pink-oct` (broader, easier to notice coarse problems), `pink-sixth` (narrower than pink-third), `warble` (a wobbling tone, easier to judge than a pure sine and less affected by standing waves), `sine` (most precise, most fatiguing).
3. **Pulsed** (`--pulse`, any signal): the sound turns on and off twice a second, which many people find easier to judge.
4. **Skip hunting:** for each hint, go straight to an OFF-vs-ON audition with its `audition_band` (`earq tone audition --at <fc_hz> --band '<audition_band>'`); the user only has to say which half sounds better.

Tell the user which variant you are switching to and why, and repeat the "what to listen for" brief.

### Audition

For each stop point (top 2-4 only): single ~5.5 s burst, OFF-vs-ON, then silence. Ask "first or second half better?". Defaults for a candidate: peak -3 dB Q 4, dip +3 dB Q 4.

```text
earq tone audition --at <hz> --band '{"type":"peak","fc_hz":<hz>,"gain_db":-3,"q":4}' --order ab
earq tone audition --at <hz> --band '<json>' --order ba      # also: --order abab
earq tone audition --at <hz> --band '<json-A>' --vs '<json-B>'   # bracket e.g. -2 dB vs -4 dB, or Q 4 vs Q 7
earq tone audition --at <hz> --band '<json>' --signal sine       # pinpoint narrow Q 4-10 peaks (or warble, --pulse)
```

Converge on frequency, gain, Q in 2-3 silent turns. When it sounds right, write it with `earq profile apply` (one clickless crossfade). Check `earq profile curve <name> --at 60,200,1k,3k,8k,16k` for preamp and peak boost.

**Per-ear check** for any suspect frequency (1.5 s L, 0.3 s silence, 1.5 s R):
`earq tone audition --at <hz> --channel alt-lr`
Repeat after the user **reseats the headphones** to make sure it is not just fit/seal. Only then add a single-channel band (`channel: left|right`).

If anything runs away, `earq tone stop`.

Commit: `"step 2: treble personalised"`.

## EQ school (opt-in listener training)

Offer it before the first real scan if `earq listener` shows no trials, or whenever the user says they cannot hear anything. It takes 3-5 minutes and is never required. Explain: "I'll hide artificial peaks and dips in short sweeps so you learn what to listen for. It also measures your reaction time and which test sound suits you, and earq remembers that for next time."

How it works: each trial is a short (~10 s) sweep through a **flat** region of this headphone's measurement (`earq train windows`), so real faults of the headphone don't get in the way. A fault of known size is hidden at a random spot; the user presses **Esc** when they hear it. Some trials have **no fault** (catch trials) to check for guessing. earq grades every trial and stores it in the listener profile.

1. `earq train windows <headphone>/main`. If it fails with `no_training_window`, skip school for this headphone.
2. **Demo first:** let the user hear what they will hunt. Play an obvious example in the window centre, OFF then ON: `earq tone audition --at <center_hz> --band '{"fc_hz":<center_hz>,"gain_db":9,"q":4}' --order ab`. Say: "the second half has the kind of peak I'll hide: hear how it turns brighter and edgier?" Before the first dip trial, demo a dip the same way (`"gain_db":-9`) and describe it as the sound going thinner or hollow.
3. **Each trial:**
   - `earq train next` suggests the next trial (it adapts: bigger faults after a miss, smaller after two hits, dips once peaks are learned, a catch trial every 5th, and it rotates test signals to find the user's easiest one). Run its `command` with `--wait`.
   - Before it plays, give a one-line brief: "Short sweep, about N s. Press Esc when part of it sticks out; there may be nothing this time."
   - Never reveal the fault position or whether there is one before the trial ends.
   - If the user stopped, ask "peak or dip?" and record it: `earq train answer <run_id> peak|dip`. If they didn't stop, record nothing.
   - Show `earq train result <run_id>` as **feedback** in plain words: "Yes, a +6 dB peak at 1.4 kHz; you stopped 0.7 s after it" / "That one had no fault" / "There was a -6 dB dip at 5.8 kHz; dips are much harder, that's normal". Feedback is how they learn.
4. Pace: after every 4 trials, a 15-30 s music break. Stop after about 12 trials, 5 minutes, or as soon as the user sounds tired.
5. **Wrap up:** `earq listener`, summarized in two or three plain sentences (reaction time, smallest peak and dip reliably heard, easiest signal). Offer `earq listener apply`, which sets `sweep.reaction_ms`, `sweep.signal`, `sweep.pulse` and `sweep.octaves_per_second` from what was learned. The history keeps growing across sessions and headphones, so later training refines it.

How the results feed the real scans (Step 2):
- Use the recommended signal, pulse and speed for the hint windows.
- Use `threshold_db`: real faults much smaller than the user's threshold are not worth hunting by ear for this listener; go straight to an OFF-vs-ON audition for those hints instead, or skip them.
- A high `false_alarm_rate` means stops are often guesses: confirm every stop with an OFF-vs-ON audition before writing a band.
- `earq listener reset --yes` deletes the history (only if the user asks).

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

## CLI reference

```text
earq version
earq status
earq doctor
earq devices
earq headphone [<name>]
earq use a | b | off | detach
earq slots [--a <profile>] [--b <profile>]
earq config [<key> [<value>]]
earq profile list [--headphone <h>]
earq profile show <name>
earq profile apply <name> <json-or-stdin> [--headphone <h>] [--if-rev <rev>] [--unlock]
earq profile export <name> [--raw] [--allow-lossy]
earq profile curve <name> [--at 60,200,1k,3k,8k,16k]
earq profile hints <name> [--min-q 2] [--max 4] [--from 800] [--to 16k]
earq autoeq search <query>
earq autoeq import <name-or-file-or-url> --name <profile> [--headphone <h>] [--measurer <m>] [--up-to <hz>] [--overwrite]
earq tone sweep --from <hz> --to <hz> [--on a|b|off] [--signal pink-third|pink-sixth|pink-oct|sine|warble|pink] [--pulse] [--loops N] [--channel both|left|right] [--level <dbfs>] [--hold-silence] [--wait]
earq tone audition [--at <hz>] [--band <json>] [--vs <json>] [--order ab|ba|abab] [--on a|b|off] [--signal pink-third|pink-sixth|pink-oct|sine|warble] [--pulse] [--channel both|left|right|alt-lr] [--width <oct>] [--level <dbfs>] [--hold-silence] [--wait]
earq tone stop        # also the Esc hotkey while a sweep plays; returns stopped_at
earq train windows [<profile>]
earq train next
earq train trial [<profile>] [--kind peak|dip|none] [--gain <db>] [--q <q>] [--signal <s>] [--pulse] [--speed <oct/s>] [--window <n>] [--wait]
earq train answer <run_id> peak|dip|none
earq train result <run_id>
earq listener [show] | apply | reset --yes
earq tone status
```

Notes: `--hold-silence` keeps Music muted after a burst until `earq tone stop`. Re-importing over an existing profile needs `--overwrite` (refused if locked); editing a locked profile needs `--unlock`.
