---
name: earq-setup
description: Use when the user wants to set up, tune, or personalise EQ for a pair of headphones with earq (macOS menubar EQ). Triggers on "set up my headphones", "earq setup", "EQ my Arya/AR5000", "find peaks in my headphones", "tune treble/tilt", or any request to run the guided four-step earq workflow. Drives the `earq` CLI through a low-fatigue bass, treble, tilt, preference process.
---

# earq guided headphone setup

You run the `earq` CLI (JSON-first). The user never types commands; they listen and answer. earq personalizes twice: the EQ for this headphone, and the method for finding it (the listener profile, built by EQ school, tells you how this person hears; use it). Aim: a result that sounds right **on their own head**, not a match to a target line (earq has no target curves). The measurement is trusted for the **bass only**, and fit/seal affects the bass result.

## Ground rules

- Never assume state. Start with `earq doctor` and `earq status`.
- Keep messages short. Ask **one question at a time**; the user is listening.
- Accept short or misspelled answers ("gp", "dirp", "peal" are go, dip, peak). Confirm only when the answer is genuinely ambiguous.
- **Explain, stop, wait for "go".** The user cannot read while a tone plays. For **every** tone (rehearsal, demo, quiz round, training sweep, real sweep, audition): send the brief, **end your turn**, and play only after the user says "go" (or similar). Never announce and play in the same turn. Keep each brief short and in this order: what you will hear, what to ignore, what to do, how it ends. Afterwards ask for a one-word answer.
- Never raise the tone level unless asked. Tone starts at `-45 dBFS` (`sweep.level_dbfs`). Music's volume slider does **not** attenuate the tone generator; adjust the hardware amp or `sweep.level_dbfs` instead. The `-20 dBFS` post-DSP ceiling is local-only and not agent-writable.
- If a tone or round ends with `aborted: stall`, or `earq status` shows `io.stalled: true`, the audio tap was released. Run `earq use <slot>` (the slot you were on, usually `a`) to reattach, then retry; an aborted round was not recorded.
- Fatigue hygiene: short chunks, silence between bursts, music resets between chunks, stop once the top 2-4 anomalies are fixed.
- After every step, commit the profiles repo. Take its absolute path from `earq profile list` (`dir`; fail if empty), scope **both** git commands to it, and quote it (it contains spaces): `P="$(earq profile list | python3 -c 'import sys,json; print(json.load(sys.stdin)["dir"])')" && [ -n "$P" ] && git -C "$P" add -A && git -C "$P" commit -m "<msg>"` (usually `~/Library/Application Support/earq/profiles`), so the user can revert to any stage.
- Propose preference changes; never apply them silently.
- Profile edits: `earq profile show <name>` first, then `earq profile apply <name> <json> --if-rev <rev>`. Profile history, copy, rename, delete use `git` in `profiles.dir`.

## Step 0: preparation

1. `earq version`, `earq doctor` (read-only: signing, login item, TCC, devices, git repo) and `earq status` (state, slots, IO rate, tone status, config; `clipping.clipped` means music clipped in the last 3 s). Fix problems before continuing. If `{ error: "daemon_not_running" }`, ask the user to launch earqd.
   - If `doctor` reports `profiles_git` as not a git repository, initialize it (with the same `P` as in the ground rules): `mkdir -p "$P" && git -C "$P" init`. Every step below commits there.
2. `earq devices`. Confirm the **explicit output device UID** is the headphone DAC/amp (never `system-default`, speakers or AirPods). If not, `earq config output.device <uid>`.
3. **Find & download a measurement (AutoEq or file/URL):**
   - Ask which headphones they have, then run `earq autoeq search "<query>"` (searches `autoeq.source`, defaulting to the public AutoEq repository's `results/INDEX.md`, and caches downloads in `autoeq.cache_dir` for offline reuse).
   - If multiple measurers match, list them with rig/form factor and let the user pick (never pick silently; B&K 5128 / GRAS rigs such as `oratory1990`, `crinacle`, `kr0mka`, `Headphones.com` are typical starting points).
   - Import bass-only filters (`fc <= 1000`) under the headphone's own folder (`<headphone>/main`):
     `earq autoeq import "<headphone>" --measurer <m> --headphone <slug> --name main --up-to 1000`
     Report the kept and dropped band ids (`up_to.retained_bands`, `up_to.dropped_bands`) and the new `preamp_db` from the JSON output.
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

Sweeps use exactly **one** hotkey (the opt-in A/B switch keys in Step 3 are separate): **⌘'** (Command + apostrophe), set by `sweep.stop_hotkey`, stops the sweep. It only exists while a sweep plays, and the menubar also has **Stop**. The user does not label anything with keys: they press ⌘' the moment something sticks out, then **tell you** what they heard. `earq tone stop` returns `stopped_at.adjusted_hz`; `earq tone status` has the same under `stops[-1].adjusted_hz` (the frequency corrected for reaction time).

Before the first real scan, **rehearse**: tell the user they will hear a steady tone for about 12 seconds and should press **⌘'** as soon as it starts (they can keep the terminal in front; the key reaches earq anyway). Wait for "go", then play `earq tone sweep --from 1000 --to 1000 --loops 4`. A single 2.5 s tone is too short for a first try. Do not continue until they have stopped a tone with the key (`earq tone status` shows `run.outcome` = `stopped`). The key name is in `earq tone status` (`stop_hotkey`); use it if the user changed it.
- While the tone plays, check `earq tone status`: `hotkey` should be `registered`. If it says `failed: ...`, or the rehearsal tone did not stop, tell the user to use **Stop** in the earq menubar instead for this session.
- If the key does nothing while `hotkey` is `registered`, the terminal may have **Secure Keyboard Entry** on (Terminal or iTerm2 menu), which blocks global hotkeys; ask the user to turn it off, or use the menubar Stop.
- The user should not type to you while a sweep plays: listen, press ⌘', then talk.

If a tone command fails with `not_armed`, the user has not allowed test tones yet: ask them to click **Allow Test Tones on <output>** in the earq menubar and confirm.

### Before every sweep: say what to listen for

Right before starting **each** sweep, tell the user in plain words (short, one message):
- **What they will hear:** a soft hiss (pink noise), like gentle rain or a detuned radio, slowly gliding from low to high pitch (or high to low on a downward pass — say which way) over about N seconds (compute N from the range and `sweep.octaves_per_second`). It should sound fairly even.
- **A peak:** for a moment the hiss turns **harsher, brighter or "whistly"** - a ringing, tonal or piercing edge that pokes out, like an "sss" or a metallic tint, then fades again as the sweep moves on.
- **A dip:** for a moment the hiss **thins out, sounds hollow, distant or dull** ("less high noise"), as if part of it drops away, then comes back.
- **The end of a dip can sound like a peak:** when the hiss comes back to normal it can seem brighter. Ask yourself: did it get brighter than normal, or just come back to normal?
- **The first seconds:** the start of a sweep can sound odd; that is not a fault (in training, the first 4 s never hold one).
- **What to ignore:** a gradual, broad change in loudness across the whole sweep (the ear naturally hears around 3 kHz louder, and the top end gently fades). Only sudden, local changes that last about a second or two count.
- **What to do:** wait for the change itself, not its start: press **⌘'** once something clearly sticks out (stops before the audible onset are graded `too_early`), then say "peak" or "dip" (and anything else they noticed, e.g. "left ear only", "very sharp"). If nothing sticks out, let it finish - that is a fine result.
- Keep the volume comfortable; the tone starts quiet on purpose.

### Scan plan: measurement hints first

Run `earq profile hints <headphone>/main`. It ranks the narrow peaking filters (Q >= 2) that `--up-to 1000` left out of the measurement, merges neighbours within 1/3 octave, and returns up to 4 windows (`from_hz`, `to_hz`, `kind` peak/dip, `sweep_seconds`, and a milder `audition_band`). Broad filters and shelves are listed under `skipped` and are not hunted (they are broad contours, see above).

- If `earq listener` has recommendations (or EQ school just ran), use its signal, pulse and speed, and skip hints far below the user's `threshold_db` (audition those instead).
- **Show the plan** to the user before starting (e.g. "I'll check around 1.8, 3.6 and 5.1 kHz, about 15 s each").
- Sweep each window (`earq tone sweep --from <from_hz> --to <to_hz> --signal pink-third --on a`), coarse first, then slower if needed. Add `--loops 2` (or 3) so a faint feature gets a second chance; loops are separated by 1 s of silence, max 8 loops and 300 s total.
- Different signals find different faults. In one dogfood session `sine` found a dip near 3.2 kHz and nothing at 1.85 or 5.0 kHz, while `warble` found the dips and peaks the measurement predicted at 1.85 and 5.0 kHz. If a hint window turns up nothing, offer a second tone (`sine` vs `warble`) before moving on. The `train tournament` result (EQ school) says which suits this listener.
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

When the user presses ⌘' (or menubar Stop): read `stops[-1].adjusted_hz` from `earq tone status`, ask "peak or dip?" if they did not say, then continue the chunk from just past that point (`--from <adjusted_hz * 1.1>`) after handling it.

### If the user hears nothing

Hearing nothing is a valid result, but one fast pass is not enough for a novice. Before concluding, offer (one at a time, with silence and a music break in between, max ~3 extra passes per region):
1. **Slower and repeated:** `earq config sweep.octaves_per_second 0.06` (or 0.03), then repeat the window with `--loops 2`.
2. **A different signal** (`--signal`, all RMS-matched): `pink-oct` (broader, easier to notice coarse problems), `pink-sixth` (narrower than pink-third), `warble` (a wobbling tone, easier to judge than a pure sine and less affected by standing waves), `sine` (most precise, most fatiguing).
3. **Pulsed** (`--pulse`, any signal): the sound turns on and off twice a second, which many people find easier to judge.
4. **Skip hunting:** for each hint, go straight to an OFF-vs-ON audition with its `audition_band` (`earq tone audition --at <fc_hz> --band '<audition_band>'`); the user only has to say which half sounds better.

Tell the user which variant you are switching to and why, and repeat the "what to listen for" brief.

### Honing in: up and down passes

A single sweep's stop frequency carries reaction-time bias (overshooting high on the way up, low on the way down). Once an upward sweep finds a peak or dip at `raw_up` (`stops[-1].raw_hz`, or `adjusted_hz` for the range), confirm and pinpoint it with a short **downward pass** across the same spot:

```text
earq tone sweep --from <adjusted_hz * 1.4> --to <adjusted_hz / 1.4> --signal <same signal> --on a
```

- Tell the user this pass glides **from high to low** and to press ⌘' when the same peak or dip returns.
- Take the geometric mean of the two raw stop points (`sqrt(raw_up * raw_down)`) as the center frequency for the audition: equal reaction delays in opposite directions cancel out.
- If the downward pass does not trigger a stop, or the two stops are more than ~1/3 octave apart, treat the spot as uncertain or a broad contour rather than a sharp local fault.

### Audition

For each stop point (top 2-4 only): single ~5.5 s burst, OFF-vs-ON, then silence. Ask "first or second half better?". Defaults for a candidate: peak -3 dB Q 4, dip +3 dB Q 4.

```text
earq tone audition --at <hz> --band '{"type":"peak","fc_hz":<hz>,"gain_db":-3,"q":4}' --order ab
earq tone audition --at <hz> --band '<json>' --order ba      # also: --order abab
earq tone audition --at <hz> --band '<json-A>' --vs '<json-B>'   # bracket e.g. -2 dB vs -4 dB, or Q 4 vs Q 7
earq tone audition --at <hz> --band '<json>' --signal sine       # pinpoint narrow Q 4-10 peaks (or warble, --pulse)
```

Converge on frequency, gain, Q in 2-3 silent turns. When it sounds right, write it with `earq profile apply` (one clickless crossfade). Check `earq profile curve <name> --at 60,200,1k,3k,8k,16k` for preamp and peak boost.

**An edit's own skirt can look like a new fault.** In dogfooding, after a +3 dB Q 4 boost at 3.19 kHz the user heard a "peak" at 3.67 kHz. After applying a band, re-scan its window on a copy **without** the edit: save the previous version as `<name>-prev`, `earq slots --b <name>-prev`, then `earq tone sweep --from <hz/1.5> --to <hz*1.5> --on b --signal <same signal>`. Only act on what the unedited copy still shows.

**Per-ear check** for any suspect frequency (1.5 s L, 0.3 s silence, 1.5 s R):
`earq tone audition --at <hz> --channel alt-lr`
Repeat after the user **reseats the headphones** to make sure it is not just fit/seal. Only then add a single-channel band (`channel: left|right`).

If anything runs away, `earq tone stop`.

**Stops keep landing in the same region?** If peaks keep turning up in the same top-octave region after cuts (dogfood: repeated stops at 7-9 kHz despite -4 dB of cuts), stop adding narrow cuts and suggest tilt (Step 3) first. If two same-type bands now sit within about 1/3 octave, offer to merge them: copy the profile to slot B, run `earq profile simplify <name> --dry-run` (lists each merge with its `max_error_db`; the budget is `--max-error-db`, default 0.5 dB per ear), then run it without `--dry-run` and A/B it against the unmerged copy. It never changes the preamp; read `warnings`.

Commit: `"step 2: treble personalised"`.

## EQ school (opt-in listener training)

Offer it before the first real scan if `earq listener` shows no trials, or whenever the user says they cannot hear anything. The quiz and a few hunts take 3-5 minutes; the signal tournament (step 5) is a separate block of about 15 short rounds. None of it is required. Explain: "I'll hide artificial peaks and dips in short sweeps so you learn what to listen for. It also measures your reaction time and which test sound suits you, and earq remembers that for next time."

Hunt trials sweep through a **flat** region of this headphone's measurement (`earq train windows`), so real faults don't get in the way. A fault of known size is hidden at a random spot; the user presses **⌘'** when they hear it. Some trials have **no fault** (catch trials) to check for guessing. earq grades every trial and stores it in the listener profile.

1. `earq train windows <headphone>/main`. If `windows` is empty, skip school for this headphone.
2. **Demo first, big and steady.** A novice may not hear a +9 dB, Q 4 change at all; start obvious. In the window centre, peak first, then (separately) a dip:
   `earq tone audition --at <center_hz> --signal pink-oct --width 0 --burst 3 --order abab --band '{"type":"peak","fc_hz":<center_hz>,"gain_db":12,"q":2}'`
   Brief before "go": "Four steady bursts of hiss with short gaps. Parts 2 and 4 are changed. Tell me which parts sounded different." Then the same with `"gain_db":-12` for a dip ("the changed parts sound duller, with less high noise"). If they hear nothing, raise `--burst` (up to 6 s) and repeat. Move on only when they hear both.
3. **Quiz rounds (forced choice), then blind sweeps.** Run `earq train next <headphone>/main`. It returns `mode`, the resolved `profile` (`null` if omitted to use slot A), and a `command` that waits for the round to end. Give the brief and wait for "go" before running that command.
   - `mode: quiz`: "A short burst of normal hiss, a pause, then the same hiss changed. Was the change a peak (brighter, edgier) or a dip (duller, thinner)?" Record `earq train answer <run_id> peak|dip`, or `earq train answer <run_id> none` for an accidental stop. The quiz starts at 12 dB and steps down 12, 8, 5, 3, 2, 1 dB, measuring peaks and dips separately. A kind is finished when the listener fails a level (the threshold is the last level passed) or passes 1 dB; the quiz ends when both kinds are finished or after 24 answered rounds. `earq train next` shows the thresholds so far in `quiz_threshold_db`.
   - `mode: hunt`: "Press ⌘' once part of the sweep clearly sticks out (wait for the change, not its start), then tell me peak or dip. There may be nothing this time. The first 4 seconds never have anything." `earq train next` alternates upward and downward sweeps (`--direction up|down`); tell the user whether the sweep glides low-to-high or high-to-low. If they stopped, record `earq train answer <run_id> peak|dip`, or `earq train answer <run_id> none` for an accidental stop. `train trial` returns the actual `sweep.from_hz`, `sweep.to_hz`, `direction` and `duration_s`; `window` is just the region where the fault can land. If placement fails, try a narrower `--signal` (e.g. `sine`) or a slower `--speed`, remove `--window` if pinned, or skip the hunt.
   - Never reveal the fault, its position, or whether there is one, before the round ends.
   - If the command's `status` is `aborted: ...` or `replaced`, the round was not recorded: don't ask for an answer; fix the cause (re-arm after a route change) and run `earq train next` again.
   - Feedback from `earq train result <run_id>` in plain words. Results: `hit`, `miss`, `too_early` (stopped before it could be heard, often reacting to the start), `too_late`, `false_alarm` / `correct_rejection` (no fault), `correct` / `wrong` (quiz). Use `fc_hz` and `audible_from_hz`: "Yes, a +12 dB peak at 1.4 kHz; it becomes audible from about 1.1 kHz and you stopped at 1.27 kHz." Dips are much harder than peaks for everyone; say so.
4. Pace: after every 4 rounds, a 15-30 s music break. Stop after about 5 minutes or as soon as the user sounds tired; a quiz stopped early leaves its unfinished kind without a threshold, and a later session continues it.
5. **Pick their signal: tournament.** Once the user can hear and name faults, compare test signals blind instead of keeping answer keys yourself. Pick 2-3 signals (`sine`, `warble`, `pink-third`, `pink-oct`) and run `earq train tournament start --signals sine,warble,pink-third`: 4 fault trials per signal plus a few no-fault catches, shuffled. Fault size defaults to 9 dB, Q 4; use `--gain` and `--q` to match what they can hear (e.g. `--gain 12 --q 2` for a novice), and `--trials 3` to shorten it. Then repeat until `done`:
   - `earq train tournament next` returns the `command` (`earq train trial --tournament-round <token> --wait`, or `null` when done). Brief, wait for "go", run it.
   - If its `status` is `completed`, there is nothing to answer. If `stopped`, ask peak, dip or none and record `earq train answer <run_id> peak|dip|none`. If `aborted` or `replaced`, nothing was recorded: fix the cause and ask `next` again.
   - It is blind: give **no feedback**, and do not show `earq train answer` or `earq train result` output until the plan is done. Do not edit the profile meanwhile.
   - `earq train tournament status` shows progress and per-signal scores; `abort` discards the plan but keeps listener history.
   - When done, `earq train tournament result` gives each signal's `hit_rate`, `false_alarm_rate`, `named_correct_rate` and `median_reaction_ms`, plus a `recommended_signal` (highest hit rate, then correct naming, then faster reaction). Tell the user in plain words which signal suited them, then `earq train tournament result --apply` sets `sweep.signal`.
6. **Wrap up:** `earq listener`, summarized in two or three plain sentences (reaction time, smallest peak and dip reliably heard, easiest signal). Offer `earq listener apply`, which sets `sweep.reaction_ms`, `sweep.signal`, `sweep.pulse` and `sweep.octaves_per_second` from what was learned; run it **before** `tournament result --apply`, so the tournament's blind choice of `sweep.signal` wins. The history keeps growing across sessions and headphones, so later training refines it.

How the results feed the real scans (Step 2):
- Use the recommended signal, pulse and speed for the hint windows (the tournament winner first, the runner-up as the second tone).
- Use `threshold_db`: real faults much smaller than the user's threshold are not worth hunting by ear for this listener; go straight to an OFF-vs-ON audition for those hints instead, or skip them.
- A high `false_alarm_rate` means stops are often guesses: confirm every stop with an OFF-vs-ON audition before writing a band.
- `earq listener reset --yes` deletes the history (only if the user asks).

## Step 3: tilt

- Have them play music they know. Save the current version first: copy `<name>.json` to `<name>-prev.json` (materialize the previous git revision if needed) and assign it to slot B: `earq slots --b <name>-prev`.
- Apply small tilt steps via `earq profile apply` with `tilt.db` of **±1-2 dB** total swing (`+` brighter, `-` warmer, pivot 1 kHz). Try with and without `"exclude_mid": true` (bass and treble tilt, mid flat).
- **Level-match first.** A louder preset tends to win an A/B, so turn on `earq config switch.level_match true` for any A/B/Off comparison. It trims the louder presets (and Off) down to the quietest and never boosts; `earq status` shows `loudness_db` and `trim_db` under `slots.a`, `slots.b` and `slots.off`. It is an estimate from the filter curves, not a measurement. Leave it on while comparing, then ask whether to keep it.
- **Hotkeys instead of typing.** Typing "a"/"b" pulls attention from listening. Offer (opt-in, ask first) `earq config switch.toggle_hotkey '<chord>'` (A <-> B; from Off goes to A) and/or `earq config switch.cycle_hotkey '<chord>'` (A -> B -> Off -> A). Use a chord with at least one modifier, e.g. `ctrl+opt+a`: unlike the stop key these stay registered **all the time** while set, so a bare key would be taken from every app. They must differ from each other and from `sweep.stop_hotkey`, and `cmd+;` is refused. Check `earq status`: `switch.toggle_hotkey_state` / `switch.cycle_hotkey_state` must say `registered` (`failed: ...` means another app owns the chord: pick another). Set `null` to clear.
- A/B with the hotkeys, or `earq use a` / `earq use b`.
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

- Compare the finished profile against Off: `earq use off` vs `earq use a`, with `switch.level_match` on.
- Optionally import a full-range AutoEq profile (no `--up-to`) into slot B to compare against plain AutoEq:
  `earq autoeq import "<headphone>" --measurer <m> --name <name>-autoeq` then `earq slots --b <name>-autoeq`. Level-match first. One dogfood listener found full AutoEq worse than Off (that comparison was not level-matched: AutoEq was 2.6 dB louder), which supports using the measurement for the bass only. One listener is a data point, not a rule.
- Offer to set `"locked": true` on the profile via `earq profile apply`.
- Offer to repeat for a second pair of headphones.

## CLI reference

The CLI describes itself; do not rely on a remembered list:
- `earq help` prints every command with its arguments, options (types, choices, defaults) and whether it needs `earqd`, as JSON.
- `earq help <group>` (e.g. `earq help tone`) or `earq <command> --help` (e.g. `earq tone sweep --help`) narrows it down.
- `earq skill` prints these instructions for the installed version.

Notes: `--hold-silence` keeps Music muted after a burst until `earq tone stop`. Re-importing over an existing profile needs `--overwrite` (refused if locked); editing a locked profile needs `--unlock`.
