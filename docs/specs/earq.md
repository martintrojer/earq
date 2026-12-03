# earq: spec

Status: draft. Last updated 2026-11-30.

## Summary

**Positioning.** Every ear is different, which means two things: each user needs a personalized EQ for each headphone, and each user needs a personalized *method* for finding it (listeners differ in which faults they hear, how fast they react, and which test signals suit them). earq addresses both: per-headphone profiles tuned by ear on top of measurement data, and a persistent per-user listener profile, built by an opt-in EQ school, that shapes every scan. The second half is what sets earq apart.

earq is a macOS menubar app that applies a parametric EQ to the Music app's audio and sends the result to a USB DAC. There is no editor UI. The user sets everything up by talking to an agent, which edits profile files through a CLI. The menubar is a three-way switch: **Preset A**, **Preset B**, or **Off**. A and B are slots assigned to profiles, so the same switch compares two versions of one headphone's profile, or two different profiles. The dropdown also shows every setting. The few that make sense to change from the menu (slot profiles, output device) are live items, and the rest are ghosted (greyed out) and can only be changed with the CLI or by editing the config file.

The workflow starts from a measurement-based bass correction, then personalises treble on the listener's own head with sweeps and A/B auditions, then adjusts tilt and taste. It uses macOS Core Audio process taps rather than a custom driver, and an agent + CLI rather than a graph UI.

## Goals

- Correct any headphones the user owns, with a profile each. No headphone model, measurer or profile is built into the app. The user's current pair (HIFIMAN Arya Organic and AUNE AR5000) are only test fixtures.
- Personalise each profile by ear, using a sweep tone and the agent to place filters.
- Run with no paid software and no virtual audio driver.
- Keep everything inspectable: profiles are plain files in a git-friendly format.

## Non-goals

- Bit-perfect playback or exclusive mode. Music goes through the macOS mixer, and the tap sees the mixed signal.
- A graphical band editor, response graph, or volume control.
- Cross-platform support. macOS 14.4 or later only, Apple silicon or Intel.

## Feature scope

Status is **v1** (built), **later** (wanted, not yet built), or **skip** (out of scope).

- **Audio path and output** — static worst-case headroom computed from the combined curve rather than dynamic peak attenuation.
- **Tone generator** — supports sine, warble, and band-limited pink noise (1/3-octave, 1/6-octave, 1-octave, full), per-channel (left/both/right) output, and pulsed/looped sweeps.

### Audio path and output

| Feature | Status | Notes |
| --- | --- | --- |
| Virtual audio device as input, enabling bit-perfect input | skip | Needs a driver. earq uses a Core Audio process tap instead. |
| Exclusive-mode output to the DAC | skip | Not possible with a tap. The mixer is upstream. |
| Automatic sample-rate switching to match the source | skip | The user sets the DAC rate in Audio MIDI Setup. earq follows the aggregate IOProc's nominal sample rate. |
| Option to use the OS mixer instead | skip | earq always uses the mixer. |
| Ask to switch output when a DAC is connected | v1 (changed) | No prompt. earq reattaches to the configured output device UID when it appears, and releases it when it disappears. See Robustness. |
| App keeps running with the window closed | v1 | The menubar app is the only UI. Launch at login moves from later to v1 (`SMAppService.mainApp`). |
| 64-bit floating-point DSP | v1 | 64-bit (`double`) Cytomic TPT-SVF (State Variable Filter) in a small C11 target inside the Swift package. |
| Output device selection | v1 | Configurable (`output.device` UID), selectable from the menubar. Requires an explicit device UID (never silently follows `system-default` onto speakers or AirPods). |
| Capture a single app only | v1 | Configurable (`input.source`). Default is `com.apple.Music`. Note: apps that play from helper processes with different bundle IDs are not matched by parent bundle ID alone. |
| System volume keys control the app's volume | skip | Volume stays in Music. The DAC stays at maximum. |
| On-screen volume overlay and step size | skip | See above. |
| Software volume control | skip | Not needed. |

### Editing

| Feature | Status | Notes |
| --- | --- | --- |
| Peaking filters | v1 | Frequency, gain, Q. |
| Low and high shelf filters | v1 | Also the basis for tilt. |
| Unlimited number of filters | v1 | No cap beyond CPU. |
| Add band by button or double-click | skip | The agent edits the profile JSON via `earq profile apply`. |
| Drag bands on a graph | skip | No graph UI. |
| Scroll to change Q, dials, sliders, shift for precision | skip | Replaced by exact values in `earq profile apply`. |
| Type exact values | v1 | The agent sets exact values in profile JSON. |
| Real-time changes with no apply step | v1 | `earq profile apply` (and file-watcher reloads) crossfade immediately with no restart. |
| Floating panel with filter type, delete, band select | skip | No UI. |
| Delete a band | v1 | Remove the band from the profile JSON via `earq profile apply` (bands have stable IDs). |
| Enable / disable a band | v1 | Toggle `enabled` on a band in profile JSON. |
| Reset everything | v1 | Empty `bands` via `earq profile apply`; restore earlier states with `git` in the profiles repo. |
| Sort bands by frequency | skip | Displayed sorted by frequency; bands keep stable IDs so editing `fc` never renumbers other bands. |
| Lock controls | v1 | Advisory `locked` flag in `<name>.json`; `earq profile apply` refuses writes while set unless `--unlock` is passed (git/hand-edits bypass it). |
| Per-ear (left or right only) filters | v1 | Each band has `channel` (`both`, `left`, `right`). |
| Link a band back to both channels | v1 | Set `channel: "both"` on the band. |
| Undo and redo with full edit history | v1 | Step-level history via `git` commits in the profiles repo (not per-keystroke undo within a step). |

### Tilt

| Feature | Status | Notes |
| --- | --- | --- |
| Tilt control across 20 Hz to 20 kHz | v1 | **Shelf-based voicing tilt** specified as total low-to-high swing in `db` (`+` = brighter, `-` = warmer, pivoted at 1 kHz). Mid-included uses low-Q (~0.5–0.7) opposing shelves around 1 kHz (an S-curve voicing control, not a strict constant `dB/octave` slope). |
| Option to exclude the mid-range | v1 | Widely spaced opposing shelves (~200 Hz low shelf and ~5 kHz high shelf) that tilt bass and treble while leaving the midrange flat. |

### Measurements, targets and personalisation

| Feature | Status | Notes |
| --- | --- | --- |
| Show or hide headphone response, overlay original vs EQ'd | skip | No graph. In its place, `earq profile curve` prints the combined L/R response of a profile as JSON (gain at chosen frequencies, peak boost, auto-preamp), so the agent can check what a profile does without a picture. |
| Import your own measurements with smoothing and rig compensation | skip | Out of scope for v1. Raw measurements are not needed because AutoEq files exist. |
| Built-in target curves, custom targets | skip | The user's target is their ear. AutoEq profiles already include a target. |
| Auto EQ (precise convolution mode, traditional band mode) | skip | Replaced by AutoEq import. |
| Import an AutoEq `ParametricEQ.txt` | v1 | Starting point for each headphone. Configurable: search AutoEq by name, choose the measurer, or import a local file or URL. Nothing is hard-coded. See AutoEq import. |
| Tone generator: sweep a sine (or pink noise) through the chain | v1, top priority | Finite, auto-stopping chunked sweeps (1/3-octave pink noise or sine, L/R/both) and short OFF-vs-ON audition bursts with independent software level control. Works even when Music is not playing. See Sweep UX. |
| "I hear a peak" and "I hear a dip" buttons | v1, top priority | A single **⌘'** stop key during a short sweep records the reaction-adjusted stop point; the user then tells the agent "peak" or "dip", followed by auto-stopping OFF-vs-ON audition bursts (`earq tone audition`). See Sweep UX. |
| The four-step workflow (low frequencies, treble personalisation, tilt, taste) | v1, top priority | Shipped as an agent skill that walks the user through it. See Guided setup. |
| Fix big tuning problems first (a large mid-range or treble hump) | v1 | A skill step before personalisation, using ordinary filter commands. |
| Auto EQ limited to low frequencies (up to 1 kHz by default) | v1 | Approximated by `earq autoeq import --up-to <hz>`, which filters by center frequency (`fc <= hz`) and reports the retained and dropped band ids and the new preamp (the range fields `retained_response_above` / `dropped_correction_below` are near zero by construction and only a split sanity check). |

### Chain features

| Feature | Status | Notes |
| --- | --- | --- |
| Convolution (mono or stereo impulse responses) | skip | Large feature. Revisit only if needed. |
| Upsampling to 768 kHz, up to 7.3 million taps | skip | Large DSP project. Not needed for EQ. |
| A/B compare against another preset or no EQ | v1 | Menubar switch with three states: Preset A, Preset B, Off. Switching mid-playback crossfades parallel filter chains with complementary linear weights over `switch.crossfade_ms`. |
| Hold-to-compare while playing | skip | The menubar switch replaces it. |
| Loudness-matched A/B/Off | v1 (opt-in) | `switch.level_match` (default `false`). Each preset's loudness is estimated analytically from its filter curves: stereo pink-noise power over 50 Hz to min(16 kHz, Nyquist), weighted by a 150 Hz high-pass and 6 kHz low-pass, including preamp, enabled bands and tilt. Louder presets and Off are attenuated to the quietest estimate, never boosted; the trims are published with the chains and use the existing crossfade. `earq status` reports `loudness_db` and `trim_db` per `slots.a`, `slots.b`, `slots.off` (`null` for an unloaded preset). Off's estimate is 0 dB when matching is on. It is an estimate, not a measurement, and there is no manual offset. With matching off, Off applies the previously active slot's effective preamp (`0 dB` on cold start in Off). |
| Global A/B/Off hotkeys | v1 (opt-in) | `switch.toggle_hotkey` (A ↔ B; Off goes to A) and `switch.cycle_hotkey` (A → B → Off → A); both start at A from Detached. Default `null`. See Instant controls. |
| Trim (manual gain) | v1 | The preamp value in the profile. `earq profile apply` warns if `preamp_db` is less than the curve's steady-state peak boost. |
| Automatic headroom | v1 | Static **steady-state attenuation** computed from `-max(max_f \|H_L(f)\|, max_f \|H_R(f)\|) - 1.0 dB` across enabled bands plus tilt. Not a mathematical worst-case sample-peak bound (impulse-response L1 norm can still exceed 0 dBFS on transient signals); paired with a post-DSP peak guard. |
| Clipping indicator | v1 | Flags the status line if music clipped in the last 3 s. Tone ceiling hits do not count. |
| Mute | skip | Music has its own pause. |
| Bypass | v1 | **Off** is a clickless flat passthrough (keeping the configured output device and active-slot preamp reference). **Detach** (menubar item / CLI / Quit) releases the tap completely; macOS then routes Music to the system default output at Music's own volume. |

### Presets and sync

| Feature | Status | Notes |
| --- | --- | --- |
| Save, load and update presets | v1 | Profiles on disk. |
| Import and export presets | v1 | Copy the file. |
| Cloud sync across devices | skip | Use git. |
| Subscription, lifetime licence, three-computer limit | skip | Not applicable. |
| Menubar presence | v1 | A switch with Preset A, Preset B and Off, plus the settings display described under Configuration. |
| Configurable settings | v1 | A config file, a `config` CLI, and a menubar display that ghosts out CLI-only settings. |

## Architecture

Single Swift package with no third-party dependencies, containing Swift targets (`earqd` and `earq`) plus a small **C11 DSP target** (`earq_dsp`) for the hard real-time audio callback. Packaged as a signed `.app` bundle (`earqd.app`) containing the `earq` CLI binary. Prebuilt releases are ad-hoc signed (`SIGN_IDENTITY="-"`), while local builds can use a **stable self-signed signing identity** so System Audio Recording (TCC) grants persist across rebuilds. An `.app` bundle with `Info.plist` (`NSAudioCaptureUsageDescription`) is required on macOS 14.4+ for both TCC permissions and `SMAppService.mainApp` (`launch_at_login`).

- **earqd (menubar app, `.app` bundle, Swift):** an `NSStatusItem` whose menu has Preset A, Preset B, Off, Detach, and the settings display (see Configuration). The app owns Core Audio lifecycle, is the single writer for runtime state and `config.json`, and keeps the chosen state across restarts.
  - **Main-thread isolation:** Unix socket IPC and file watching run on dedicated background queues, never the main run loop, so AppKit menu-tracking mode cannot stall IPC or audio control.
- **Audio engine & DSP (`earq_dsp`, C11):**
  - **Private aggregate + dynamic tap list:** `earqd` creates a **private** aggregate device (`kAudioAggregateDeviceIsPrivateKey = 1`) containing the configured `output.device` (clock master) and dynamically attaches/detaches a **private** Core Audio process tap (`CATapDescription.privateTap = true`, `CATapMuteBehavior.mutedWhenTapped`, `kAudioSubTapDriftCompensationKey = 1`) via `kAudioAggregateDevicePropertyTapList`. Keeping the output aggregate independent of the tap means tones and sweeps work even when Music is not running or when detached.
  - **Idle-sleep gating:** Because `kAudioHardwarePropertySleepingIsAllowed` defaults to `0` (blocking Mac idle sleep while any IOProc runs), `earqd` only runs the IOProc when either the tapped process has `kAudioProcessPropertyIsRunningOutput == 1` or a tone/sweep is active, and stops IO promptly when idle. Because Core Audio can accept `kAudioProcessPropertyIsRunningOutput` listeners without delivering callbacks, `earqd` also polls tracked process objects every 100 ms (and reconciles missed device/process-list changes on a 1 s cadence).
  - **Why C11 for the IOProc:** Guarantees zero ARC, zero Swift runtime calls, and zero heap allocations on the real-time audio thread. Swift never reads C `_Atomic` fields directly; all publication and reclamation go through C functions.
  - **Why 64-bit Cytomic TPT-SVF:** Exact RBJ peaking/shelving/bandpass transfer functions, zero heap allocations, better low-frequency numerical precision at 192 kHz than Direct Form II, and unconditionally stable under per-sample frequency modulation. All parameters are validated off the audio thread (finite gain, positive bounded Q, `fc < Nyquist`, capped at 64 bands/channel for a bounded 2-chain CPU budget).
  - **Swept fractional-octave pink noise:** Uses 2–3 cascaded TPT-SVF bandpass sections (IEC 61260-style skirts, not a single 6 dB/oct stage) fed by a sample-rate-invariant pinking filter (not fixed 44.1 kHz Kellet coefficients). Requests whose upper band edge exceeds Nyquist (e.g. `17 kHz ±1/3 oct` at 44.1/48 kHz) are rejected or explicitly clamped.
  - **Self-exclusion:** When `input.source` is `system`, `earqd` excludes its own Core Audio process object ID (`initStereoGlobalTapButExcludeProcesses`) to prevent an instant feedback loop (note: `system` captures all apps regardless of which device they targeted).
  - **Clickless switching, state warming, and reclamation:** State switches (A ↔ B ↔ Off) and live edits build the new chain off the audio thread and publish it via C11 atomics with **epoch/acknowledgement reclamation** (retired chains are never freed until the IOProc has advanced past them; rapid updates arriving mid-fade coalesce into a pending slot). Crossfades use **complementary linear weights** (avoiding the +3.01 dB equal-power bump on correlated signals) and warm new chain state (or copy state / per-sample smooth TPT-SVF coefficients when band layout matches) to avoid cold bass thumps.
  - **Auto-stop in the render callback:** Tone/sweep durations and fade-in/fade-out envelopes (50 ms) are counted in samples inside `earq_dsp`, never on main-thread timers.
- **earq (CLI):** agent-only, JSON-first CLI that talks to `earqd` over a Unix domain socket (`~/Library/Application Support/earq/earqd.sock`) for state changes, config updates, tone/audition bursts, and status queries. `earq profile apply` validates schema, checks `locked` and optional `--if-rev` (preventing stale-read overwrites), writes atomically, and notifies `earqd` via a single deduplicated reload path (distinguishing `saved` from `active`).
- **File watching:** `earqd` watches the profiles *directory* (not individual file descriptors, which break on atomic rename) for hand edits or `git checkout`, debouncing reloads and keeping the last good profile on parse/missing-file errors.

## Robustness

- **Off vs Detach.** In **Off**, the tap stays attached when Music is playing and passes audio through flat using the previously active slot's effective preamp (`0 dB` on cold start in Off), keeping the configured output device and clickless linear crossfade. With `switch.level_match` on, Off is instead trimmed to the quietest preset's estimated loudness. **Detach** (or quitting `earqd`) releases the tap completely; macOS then routes Music to the system default output at Music's own volume (note: removing `|preamp|` attenuation can raise volume).
- **Idle sleep.** `earqd` starts/stops the IOProc based on `kAudioProcessPropertyIsRunningOutput` (and active tone bursts) so it never blocks Mac idle sleep or streams idle zeros to the DAC 24/7.
- **Format & sample-rate changes.** Coefficients follow the aggregate IOProc's effective nominal sample rate. On a format-generation change, `earqd` quiesces/gates IO, validates the new ASBD, channel mapping, and non-null buffers, recomputes all TPT-SVF coefficients off the audio thread, and resumes with a short fade-in. (Note: `kAudioSubTapDriftCompensationKey` corrects ppm clock drift; nominal rate mismatch between Music's output and the USB DAC has not been verified.)
- **Output hot-plug.** When the configured `output.device` UID disappears, `earqd` aborts any active tone, stops IO, and releases the tap so Music is not silenced. When the device returns, `earqd` reattaches (never resuming an aborted tone).
- **Sleep and wake.** On `NSWorkspace.willSleepNotification` / `didWakeNotification`, `earqd` aborts any active tone and tears down/rebuilds the aggregate and tap cleanly after wake.
- **Music launches and quits.** Because `CATapDescription.processRestoreEnabled` is macOS 26+ only, on macOS 14.4–15.x `earqd` listens to `kAudioHardwarePropertyProcessObjectList`, resolves `kAudioProcessPropertyBundleID`, attaches the tap when the source appears, and removes it cleanly when it quits.
- **Crash and hang safety.** Because both the aggregate device and tap are **private**, a crash tears them down automatically with the process. A background watchdog monitors IOProc heartbeats and detaches the tap if rendering stalls, preventing silent lockups. A stall aborts any active tone (`aborted: stall`) and shows as `io.stalled` in `earq status`; `earq use <slot>` reattaches.
- **Clipping & post-DSP safety guard.** `earq_dsp` enforces a non-agent-overridable post-DSP peak ceiling during tones and monitors music peaks before the guard; `clipping.clipped` means music clipped in the last 3 s.

## Profiles

Location: `~/Library/Application Support/earq/profiles/` (a git repository; `earq doctor` checks whether it is initialized without mutating disk).

- `<headphone>/<profile>.json`: one plain JSON file per profile, grouped by headphone (unlimited headphones; each headphone remembers its own Slot A and Slot B in `config.json`). Flat `<name>.json` files also work.
- Step-level version history, revert, copy, rename, and delete use standard `git` commands in the profiles repo. To A/B compare two git revisions of the same headphone, the agent materializes the older revision as a second file (e.g. `<name>-prev.json`) and assigns it to slot B. If a slotted file is renamed/deleted or invalid, `earqd` keeps the last good chain and flags the status line.

Profile contents:

- `name`, `preamp_db`, `locked`, `rev` (monotonic or hash revision for `--if-rev` optimistic concurrency)
- `tilt`: `db` (total low-to-high shelf swing in dB; `+` = brighter, `-` = warmer, pivot 1 kHz) and `exclude_mid` (boolean)
- `bands`: a list of `{ id, type: peak | lowshelf | highshelf, fc_hz, gain_db, q, channel: both | left | right, enabled }`. Stable short `id` (e.g. `b1`, `b2`, ...) so editing `fc_hz` never renumbers other bands. Display commands sort bands by `fc_hz`.
- `source`: where the base came from, such as the AutoEq measurer

`earq profile simplify <profile>` fits adjacent enabled bands of the same type and channel (centres within `--within-octaves`, default 0.33) into one band, as long as the cumulative worst-case response error per ear stays within `--max-error-db` (default 0.5). It leaves the preamp alone and recomputes the warnings. It respects `locked` and `--if-rev`; `--dry-run` reports the merges (`inputs`, `output`, `max_error_db`) without writing or reloading.

Import (`earq autoeq import`) and export (`earq profile export`) use AutoEq's `ParametricEQ.txt` subset. Because `ParametricEQ.txt` cannot represent per-ear `channel` or `tilt`, `earq profile export` refuses lossy export unless `--flatten` or `--allow-lossy` is passed.

## AutoEq import

AutoEq is the source of starting profiles, but earq contains no headphone data. The user says which headphones they have, and the agent imports the right correction.

### Sources

Import accepts any of:

- **A headphone name:** earq searches the AutoEq results and lists matches, with the measurer and form factor of each (for example over-ear or in-ear). If there is one clear match it can be imported directly.
- **A specific entry:** a measurer plus a headphone name, for when several measurers have measured the same model.
- **A local file or URL:** an AutoEq `ParametricEQ.txt` (explicit supported grammar: `Preamp: <dB> dB` and `Filter <n>: ON|OFF PK|LSC|HSC|LS|HS Fc <Hz> Hz Gain <dB> dB [Q <q>]`). Unsupported Equalizer APO directives (`Channel:`, `Include:`, `BW Oct`, `LSC 12dB`, low/high pass, notch, etc.) are rejected with line numbers rather than silently ignored.

### Behaviour

- The imported file becomes a new profile, named by the user, with the `source` field recording the measurer, the headphone name and where it came from.
- If the name is ambiguous, import lists the choices and stops. It never picks silently.
- Filter mapping: `PK` -> `peak`, `LSC` -> `lowshelf` (using its Q and center frequency), `HSC` -> `highshelf` (using its Q and center frequency), and `LS`/`HS` (Equalizer APO fixed-slope shelves, default `S = 0.9`, corner frequency) -> `lowshelf`/`highshelf` converting corner frequency to center frequency and `S = 0.9` to gain-dependent Q via the RBJ relation `1/Q = sqrt((A + 1/A)(1/S - 1) + 2)`.
- On a full import, the AutoEq preamp line is kept as `preamp_db`. When `--up-to <hz>` filters bands by center frequency (`fc <= hz`), `preamp_db` is recomputed at a reference rate (48 kHz) from the remaining bands, and the JSON output lists the retained and dropped band ids and the new `preamp_db`.
- Re-importing into an existing profile name fails unless `--overwrite` is passed (and refuses if `locked: true`), preventing accidental loss of Steps 2–4 edits.
- Downloaded files are cached locally, so a profile can be re-imported offline.

### Configuration

| Key | Default | Notes |
| --- | --- | --- |
| `autoeq.source` | the public AutoEq repository | A base URL or a local clone of the AutoEq results folder, so it can work offline or against a fork. |
| `autoeq.measurers` | empty (no preference) | Ordered preference of measurers, used only to rank search results. Never filters. |
| `autoeq.form_factor` | empty (any) | Optionally restrict search to over-ear or in-ear. |
| `autoeq.cache_dir` | `~/Library/Application Support/earq/autoeq-cache` | |

These are config keys like any other, and show in the menu as ghosted items.

### Example (not built in)

The user's two headphones would be imported like this. These commands are an example, not a default.

```text
earq autoeq search "arya organic"
earq autoeq import "HIFIMAN Arya Organic" --measurer kr0mka --name arya
earq autoeq import "AUNE AR5000" --measurer kr0mka --name ar5000
```

## Sweep UX (low-fatigue, agent-driven)

The CLI is driven exclusively by the agent—the user never types `earq` commands or learns a TUI. To avoid ear fatigue and LLM round-trip frustration, the workflow follows two rules:

1. **Silence-first:** No tone or sweep drones indefinitely while the user thinks or waits on the agent. Every sweep chunk and audition burst is **finite and auto-stops to silence**.
2. **Pink noise before sine, bursts before loops:** Continuous pure sine waves cause rapid auditory adaptation (numbing your ears at the peak frequency) and exaggerate hair-thin standing-wave nulls. Sweeping **1/3-octave band-limited pink noise** in short chunks finds the real, musical anomalies with far less fatigue; **short OFF-vs-ON audition bursts** let the user converge on frequency, gain, and Q in 2–3 silent conversational turns.

The tone engine runs inside `earqd` on its persistent private output aggregate and works even when Music is not running. While a sweep or audition runs, `earqd` gates Music's captured samples to zero (and optionally keeps Music muted after the burst with `--hold-silence` until `earq tone stop` so Music doesn't interrupt silent triage).

### Flow

1. **Chunked scan with overlap and mark-on-the-fly.** Instead of one exhausting 60-second sweep, the agent scans treble in three short (~8–21 s at `0.12 oct/s`) **overlapping** chunks using `1/3`-octave pink noise (2–3 cascaded TPT-SVF stages) for coarse detection, followed by `sine` auditions for pinpointing narrow Q 4–10 peaks:
   - Chunk 1: `800–4500 Hz` (~21 s; covers `1–4 kHz`: upper mids / ear gain — ignore normal 3 kHz pinna rise; only mark obvious harshness).
   - Chunk 2: `3200–11500 Hz` (~15 s; covers `4–10 kHz`: presence / sibilance — where most distracting headphone peaks live).
   - Chunk 3: `8500–16000 Hz` (~8 s; covers `10–16 kHz`: air / brilliance, capped below Nyquist; only mark piercing zing).
   - While a chunk plays, the user presses **⌘'** (or menubar **Stop**) when something sticks out. `earqd` records the stop point against the rendered sweep clock (`{ run_id, kind: stop, raw_hz, adjusted_hz, timestamp_ms }`, returned as `stopped_at` and listed under `stops`), then the user tells the agent "peak" or "dip". (Dogfooding showed separate peak/dip chords were too awkward; one key plus conversation works better.)
   - **Measurement hints first:** `earq profile hints` ranks the narrow (Q >= 2) peaking filters that `--up-to` dropped (stored as `hints` on the profile), merges neighbours within 1/3 octave, and proposes up to 4 scan windows (half-width max(0.35 oct, filter bandwidth)) with a milder `audition_band`. The default chunks are the fallback. `--loops N` (1–8, 1 s silence, 300 s total) repeats a window.
   - At `to_hz`, the sweep fades out (50 ms) and **stops automatically to silence**.
2. **Triage in silence.** The agent reads `earq tone status` (JSON list of labeled marks with run IDs) and, if needed, replays any ambiguous mark with a 2.5 s locate burst (`--at <hz>`) so the user never has to recall unlabeled frequencies from memory. Target only the top 2–4 biggest anomalies.
3. **Audition bursts (OFF vs ON, or A vs B bracket).** For each mark, the agent runs `earq tone audition`, which temporarily overlays a candidate band on the active profile (pinned to a profile revision and output route, without mutating disk) and plays a **single ~5.5-second comparison burst**, then fades out and **stops to silence**:
   - **OFF vs ON (or `--order ba` / `abab`):** `2.5 s` narrow sweep (`±1/3 oct`) *without* the candidate -> `0.4 s` silence -> `2.5 s` *with* the candidate -> **silence**. Both halves replay the **exact same PRNG noise realization, envelopes, and fixed baseline gain** (never shifting auto-preamp between halves) so comparison is unbiased.
   - **Bracket A vs B (`--vs`):** compare two candidate settings back-to-back (e.g. `-2 dB` vs `-4 dB`, or `Q 4` vs `Q 7`) -> **silence**.
   - **Locate (`--at <hz>` with no `--band`):** single `2.5 s` narrow sweep (sine or pink-1/3) around `<hz>` -> **silence**.
4. **Per-ear check (alternating L/R bursts).** `earq tone audition --at <hz> --channel alt-lr` plays `1.5 s` Left -> `0.3 s` silence -> `1.5 s` Right -> **silence**. Repeat after reseating the headphones to verify a dip or L/R difference isn't just fit/seal.
5. **Commit and reset ears with music.** Once a band sounds right, the agent writes it via `earq profile apply` (single clickless crossfade). Between chunks, the user plays 15–30 s of familiar music to reset auditory adaptation and sanity-check the result.

### Instant controls

- **One global stop hotkey (registered only while a sweep is active):** `sweep.stop_hotkey`, default `cmd+'`. Chosen because it is not a macOS system shortcut, has no common terminal or agent binding, and, needing ⌘, cannot type into the agent prompt or interrupt the agent if registration fails (Esc would interrupt Claude Code; Space would type into the prompt). While registered, a Carbon global hotkey takes precedence over the front app's own shortcuts. Uses Carbon `RegisterEventHotKey`; `earq tone status` reports `hotkey: registered | idle | failed: ...` so the agent can fall back to the menubar **Stop**. Secure Keyboard Entry in a terminal can block it.
- **Switch hotkeys (opt-in, always registered while set):** `switch.toggle_hotkey` and `switch.cycle_hotkey`, both default `null` (clear with `null`). Unlike the stop key they are registered the whole time, so they can take a chord from other apps; use at least one modifier. A switch chord must differ from the stop chord and from the other switch chord (aliases included), and `cmd+;` (spelling check in many apps) is refused. They dispatch through the same path as `earq use`; `earq status` reports `switch.toggle_hotkey_state` / `switch.cycle_hotkey_state` as `registered`, `failed: …` or `unavailable: …`. The menubar shows the chords, and each preset's estimated loudness and trim.
- **Menubar:** while a sweep or audition runs, shows the current frequency/signal and **Stop**. The menubar also shows the earq version above Quit; `earq version` reports CLI and daemon versions.

### Safety and anti-fatigue guardrails

- **Non-agent-overridable post-DSP peak ceiling:** Music's volume slider does **not** attenuate `earqd`'s tone generator, and `-20 dBFS` into a max-volume DAC/amp can exceed 100–110 dB SPL on sensitive headphones/IEMs. `earqd` enforces a **post-DSP peak ceiling** (default `-20 dBFS`, compiled/local-only—**not** writable via `earq config` or `--level`) and treats dBFS as a digital bound, not an SPL guarantee.
- **Route-bound local arming:** The first tone on a newly connected or changed output route requires explicit local arming (menubar confirmation) so a stale/repeated agent command can never fire a tone into an unexpected device. Any route loss, sleep, or restart aborts active tones and never auto-resumes.
- **Conservative start & envelopes:** Every burst starts with a 50 ms fade-in and ends with a 50 ms fade-out at `sweep.level_dbfs` (default **-45 dBFS** RMS-normalized for both sine and band-limited noise).
- **Hard sample-counted auto-stop:** Enforced inside `earq_dsp` by sample count (immune to AppKit menu tracking). Sweeps stop at `to_hz`; auditions stop after one cycle; fixed tones (`--width 0`) auto-stop after 2.5 s; a second tone call while one is active replaces/aborts cleanly. All `earq tone sweep|audition` commands return immediately with `{ run_id, status: "running" }` and the planned `duration_s`. With `--wait` they block until the run ends and return the same payload with the final `status` and `stops`. Only one `--wait` runs at a time (another gets `ipc_busy`, after its parameters are validated); a waiting client that disconnects frees the slot without stopping the run.

### Defaults

| Setting | Default |
| --- | --- |
| `sweep.signal` | `pink-third` (2–3 stage TPT-SVF 1/3-oct pink noise). Also `pink-sixth` (1/6 oct), `pink-oct`, `sine`, `warble` (sine, ±5 % FM at 8 Hz) and broadband `pink` (no stop point). `--pulse` gates any signal at 2 Hz (25 ms ramps). All RMS-matched; the agent switches signal when the user hears nothing. |
| `sweep.octaves_per_second` | 0.12 (~8–21 s per overlapping chunk) |
| `sweep.reaction_ms` | 1500 |
| `sweep.audition_width_octaves` | 0.67 (±1/3 octave around candidate) |
| `sweep.level_dbfs` | -45 (RMS-normalized; post-DSP peak ceiling -20 dBFS is local-only, not agent-writable) |
| `sweep.stop_hotkey` | `cmd+'` (registered only while sweeping; letters, digits, punctuation, Space, Esc, F13-F19 with any modifiers) |
| `switch.level_match` | `false` |
| `switch.toggle_hotkey`, `switch.cycle_hotkey` | `null` (opt-in; same key syntax as the stop key) |
| New peak candidate | -3 dB, Q 4 |
| New dip candidate | +3 dB, Q 4 |

## Listener profile and EQ school

Dogfooding showed novices did not know what a peak sounds like and heard nothing on blind scans. earq therefore learns about the **listener**, separately from the headphone.

- **Listener profile:** `<support>/listener.json`, one per user, shared across headphones. It stores every training trial raw (stimulus, injected fault, stop position, reaction time, the user's peak/dip answer). Statistics are derived on read (`earq listener`): median reaction time (3+ hits), per-kind threshold (smallest |gain| heard at least 2 of 3 times, 2+ trials at that level), false-alarm rate from catch trials, identification accuracy, and per-stimulus hit rate and localization error (after the listener's own reaction correction). The best stimulus (3+ trials) and reaction time feed `earq listener apply` (`sweep.reaction_ms`, `sweep.signal`, `sweep.pulse`, `sweep.octaves_per_second`).
- **Training sweeps (hunt):** `tone.sweep` accepts a hidden `inject` band (applied to the sweep only, never to music, still under the -20 dBFS ceiling) and `trial` metadata. The daemon grades the run when it stops or completes and appends it to the listener profile. A fault counts from its **audible onset**: `spread = min(0.5, (signal half-width + fault -3 dB half-bandwidth) / 2)` octaves before `fc` (so a wide Q 2 fault in octave-wide pink is found earlier than a narrow fault in a sine). Outcomes: `hit` (0.15 s or more after the onset, up to 3 s after the fault's audible end), `too_early` (before the onset, or in the first 1.5 s of the sweep), `too_late`, `miss`, and for catch trials `false_alarm` / `correct_rejection`. Faults never land in the first 4 s (people react to the sweep starting) and leave 3 s to react. The whole played signal envelope (not just the fault) must clear known corrections. Reaction time and localization are learned only from precise trials (spread <= 0.2 octave). `earq train trial` returns `window` (the fault window), `sweep` (actual `from_hz` and `to_hz`, including padding) and `duration_s`. The sweep does not depend on the fault position or whether the trial is a catch. The position stays hidden until grading.
- **Quiz (forced choice):** `earq train quiz` plays a normal burst, a pause, then the same sound with a hidden peak or dip (steady, `pink-oct`, Q 2 by default); the user names it, and `earq train answer` grades it. Like a hunt, the daemon records the round only when it completes or is stopped; an aborted or replaced round is never recorded, so it can't be answered or counted. Dogfooding with a total novice showed this works far better as a first step than blind sweeps, and that obvious faults (±12 dB, Q 2, steady, long bursts) are needed before anything subtle.
- **Training windows:** `earq train windows` ranks 1.2-octave windows by the worse ear's deviation from a smooth contour (at most 1.5 dB). It considers enabled local peaks (Q >= 1) in retained bands and dropped hints. The played sweep, including padding, must stay clear of known local features and the 2.5–3.5 kHz exclusion, and stay below 10 kHz. If it does not fit, earq also searches windows down to 300 Hz; otherwise try a narrower `--signal` or a slower speed (the error says which).
- **Curriculum:** `earq train next` returns a `mode`, the resolved `profile` name (`null` when using slot A) and a `command` with `--wait`. **Quiz** first: peak/dip chosen pseudo-randomly and measured independently on a ladder of 12, 8, 5, 3, 2, 1 dB. A level is passed with at least 2 correct and two thirds of its rounds correct, and failed with at least 2 wrong (and not passed); a kind's threshold (`quiz_threshold_db` in `train next`, `quiz.threshold_db` in `earq listener`) is the last level passed before a failed one, or 1 dB. The quiz ends when both kinds have a threshold or 24 answered rounds ran. Then **hunt**: the same ladder per fault kind, wide faults (Q 2) until a peak threshold exists and Q 4 after, dips interleaved once peaks are learned, every 5th hunt trial a catch trial, and stimuli rotating (`pink-oct`, `pink-third`, `warble`, `pink-third --pulse`) until each has 3 trials.
- **Tournament (signal comparison):** `earq train tournament start --signals <csv>` plans a blind, shuffled set of hunt rounds (`--trials` fault presentations per signal, default 4, plus about one no-fault catch per four faults; default 9 dB, Q 4, configured speed), saved as `tournament.json`. `next` returns the command for the next round (`earq train trial --tournament-round <token> --wait`; the token only works for the current round, and the trial output omits `kind`, `gain_db` and `q`). An uninterrupted sweep scores at once; a stopped one counts only after `earq train answer`, so pending answers can't leak through the totals. `status` shows per-signal `hit_rate`, `false_alarm_rate`, `named_correct_rate` and `median_reaction_ms`; `result` adds `recommended_signal` (hit rate, then correct naming, then lower reaction time), and `result --apply` writes `sweep.signal` once every round is scored. `abort` clears the plan without touching listener history. The profile must not change during a plan (`rev_mismatch`).
- **Use in real scans:** the skill applies the listener's reaction time and easiest stimulus, skips hunting for faults far below their threshold (auditioning those instead), and confirms every stop with an OFF-vs-ON audition when the false-alarm rate is high.

## Guided setup (agent skill)

earq ships with an agent skill, `skills/earq-setup/SKILL.md`, that walks a user through a four-step headphone setup. The user only talks to the agent. The agent runs the CLI.

### Why a skill

The method matters as much as the tool. The key idea is that the measurement is trusted for the bass but not for the treble, because the headphone behaves differently on the user's head. The skill encodes that order of work so the agent does not simply apply a full AutoEq profile and stop.

### Steps

**Step 0: preparation.**
- Run `earq doctor` and `earq status` to check the install, system-audio permission, output device, input source, IO sample rate, and profiles git repo.
- Ask which headphones the user has, then `earq autoeq search` and `earq autoeq import --up-to 1000` so only the bass-region filters are kept.
- Assign the profile to slot A (`earq slots --a <name>`), switch to A (`earq use a`), and verify the tone level starts at `-45 dBFS` before any tone plays (reminding the user that Music's volume does not control tone level—adjust hardware amp or `sweep.level_dbfs`).

**Step 1: correct the low frequencies from the measurement.**
- Low frequencies are consistent from head to head as long as the seal is good, so this part follows the measurement.
- Check the result with music. If the headphone has a big tuning problem elsewhere (a large mid-range or treble hump), fix that first via `earq profile apply`, because it makes the next step harder to judge.
- Commit in the profiles git repo: `"step 1: bass from measurement"`.

**Step 2: personalise the treble by ear (low-fatigue).**
- Explain what to listen for before starting: normal human hearing has a broad ear-canal / pinna loudness rise around 2.5–3.5 kHz and natural roll-off above 12–15 kHz. **Do not EQ out broad loudness contours**—listen only for **sharp, narrow local spikes or sudden holes** (typically Q 4–10) that jump out against neighboring frequencies.
- Scan in three short overlapping chunks (`800–4500 Hz`, `3200–11500 Hz`, `8500–16000 Hz`) with `earq tone sweep --signal pink-third`; user presses ⌘' when something jumps out and tells the agent peak or dip; each chunk stops to silence. Measurement hints (`earq profile hints`) come first when available.
- Triage the top 2–4 biggest marks in silence (replaying ambiguous marks with `--at <hz>`), then refine each with auto-stopping OFF-vs-ON (and `--vs` bracket, using `--order ab|ba|abab`) bursts via `earq tone audition` (using `sine` for pinpointing Q 4–10 peaks). Commit accepted bands with `earq profile apply`.
- Play 15–30 s of familiar music between chunks to reset auditory adaptation and sanity-check the result.
- After applying a band, re-scan its window on a Slot B copy without the edit (an edit's own skirt can look like a new peak). If stops keep landing in the same top-octave region, suggest tilt before more cuts, and offer `earq profile simplify` to merge adjacent same-type bands.
- Offer a quick per-ear check on any suspect frequency using `earq tone audition --at <hz> --channel alt-lr` (1.5 s L / 1.5 s R), repeating after a headphone reseat before adding single-channel cuts/boosts.
- Commit in git: `"step 2: treble personalised"`.

**Step 3: adjust tilt.**
- Play music the user knows. Apply small tilt steps (`±1–2 dB` total swing) via `earq profile apply`, trying with and without `exclude_mid`.
- Materialize the previous version as a second file for slot B (`earq slots`) to compare A vs B, with `switch.level_match` on. Offer the opt-in switch hotkeys so the user can compare without typing.
- Commit in git: `"step 3: tilt"`.

**Step 4: preference tuning.**
- Offer the common adjustments as a short menu, applied at small starting amounts via `earq profile apply`. Compare with the previous step using slots A and B.
- Commit in git: `"step 4: preference"`.

**Wrap-up.**
- Offer to compare the finished profile with Off (level-matched), and optionally import a separate full-range AutoEq profile (without `--up-to 1000`, e.g. `<name>-autoeq`) into slot B to compare against plain AutoEq.
- Offer to set `locked: true` on the profile.
- Offer to set up the second pair of headphones, which repeats the steps.

### Preference menu for step 4

These are starting points, to be tuned by ear. The skill proposes them. It does not apply them silently.

| Wish | Starting filter |
| --- | --- |
| More sub-bass | Low shelf near 60 Hz, +1 to +2 dB |
| Tighter kick drums (less mid-bass) | Peak near 150 to 250 Hz, -1 to -2 dB |
| More sound stage | Wide scoop between 1 and 2 kHz, -1 to -2 dB |
| More voice presence (ear gain region) | Peak near 2.5 to 3 kHz, +1 dB |
| More detail and incisiveness | Peak near 8 kHz, +1 dB |
| Smoother or brighter top end | Shelf or peak above 12 kHz, ±1 to 2 dB |

### What the script needs from the tool

| Walkthrough step | earq feature |
| --- | --- |
| Download and apply a measurement-based correction | `earq autoeq search`, `earq autoeq import --up-to` |
| Correct only low frequencies from the measurement | `--up-to` cutoff on import |
| Fix large problems first | `earq profile apply` |
| Personalise treble with low fatigue | `earq profile hints` + `earq tone sweep` (pink-1/3, ⌘' stop, `--loops`), `earq tone audition` (OFF-vs-ON bursts) |
| Per-ear correction | `earq tone audition --channel alt-lr` + band `channel` |
| Adjust tilt with music | `tilt` in `earq profile apply` + A/B slots, `switch.level_match`, switch hotkeys |
| Merge adjacent cuts | `earq profile simplify` |
| Pick the listener's test signal | `earq train tournament` |
| Preference tuning | `earq profile apply` + A/B slots |
| Compare to before | `git` history + A/B menubar switch (`earq slots`, `earq use`) |
| Save at each stage | `git commit` in profiles repo |
| Lock in the finished result | `locked: true` via `earq profile apply` |

### Skill requirements

- The skill is written for an agent that can run shell commands. It starts by running `earq doctor` and `earq status`, never assuming the state.
- After each step it commits the profiles repo with a clear message, so the user can revert to any earlier stage.
- It never raises the tone level without being asked, verifies the sweep starts at `-45 dBFS`, and reminds the user that Music's volume slider does not attenuate the tone generator.
- It enforces fatigue hygiene: short chunks, silence between bursts, music resets between chunks, and stopping once the top 2–4 anomalies are fixed.
- It keeps its messages short and asks one question at a time, because the user is listening to music or a tone while talking.
- It tells the user that the aim is a result that sounds right to them on their own head, not a match to a target line. The walkthrough calls strict single-line targets outdated, and earq has no target curves.
- It reminds the user that the measurement is trusted for the bass only, and that the headphone's fit and seal affect the bass result.

## Configuration

Location: `~/Library/Application Support/earq/config.json`. The config file is the source of truth on disk; `earqd` is the single writer for runtime changes (both the menubar and `earq config <key> <value>` go through `earqd` over the Unix socket and write atomically), and `earqd` also picks up hand edits live.

| Key | Default | Menubar | Notes |
| --- | --- | --- | --- |
| `state` | `detached` | live (Preset A, Preset B, Off, Detach) | `a \| b \| off \| detached`. Persisted across restarts (desired vs effective state reported in `earq status`). |
| `slots.a`, `slots.b` | none | live (submenu of profiles) | Profile name for each slot. |
| `output.device` | none (explicit UID required) | live (submenu of output devices) | Device UID. Must be selected explicitly so headphone EQ never silently follows `system-default` onto speakers or AirPods. If missing, earq releases the tap and says so in the status line. |
| `input.source` | `com.apple.Music` | ghosted | Bundle ID of the app to tap, or `system` for all apps (excluding `earqd`). |
| `switch.crossfade_ms` | `10` | ghosted | Linear crossfade time when changing state. |
| `switch.level_match` | `false` | ghosted | Trim louder presets and Off to the quietest estimated loudness. See Loudness-matched A/B/Off. |
| `switch.toggle_hotkey`, `switch.cycle_hotkey` | `null` | chord shown as a label on the Preset items | Opt-in global hotkeys for A ↔ B and A → B → Off. See Instant controls. |
| `headroom.mode` | `profile` | ghosted | `profile` uses each profile's `preamp_db`. `auto` computes steady-state attenuation `-max(max_f \|H_L\|, max_f \|H_R\|) - 1.0 dB` across bands + tilt. |
| `profiles.dir` | `~/Library/Application Support/earq/profiles` | ghosted | Where profiles live. |
| `autoeq.*` | see AutoEq import | ghosted (in an AutoEq submenu) | Source, preferred measurers, form factor and cache. |
| `sweep.*` | see Sweep UX | ghosted (in a Sweep submenu) | Signal, speed, reaction delay, audition width, level, and the stop hotkey (post-DSP peak ceiling is local-only). |
| `log.level` | `info` | ghosted | |
| `launch_at_login` | `true` | ghosted | An always-on EQ should come back after a restart. |

Rules:

- Anything that shows in the menu comes from the config. Nothing is hard-coded in the UI.
- Ghosted items are disabled menu items that still show the current value. Their tooltips name the CLI command that changes them, such as `earq config input.source com.spotify.client`. (Submenu parents like `AutoEq >` and `Sweep >` stay enabled so they can be opened to inspect the ghosted items inside.)
- Read-only live information is also ghosted: input source, sample rate of the mixer, and a status line (running, needs permission, config error).
- An invalid config does not stop the app. It keeps the last good config and shows the error on the status line.
- Every setting can be read and changed with `earq config [<key> [<value>]]`, and changes appear in the menu without restarting.

Menu layout:

```text
earq
------------------------------
 (x) Preset A: main — -5.8 dB est., 0 dB trim
     Preset B: warm — -5.9 dB est., 0 dB trim
     Off (bypass) — -5.3 dB est., 0 dB trim
------------------------------
Headphone: arya           >
Slot A profile            >
Slot B profile            >
Output: XMOS usb audio    >
Allow Test Tones on ...
------------------------------
Sweep: 5.6 kHz (pink-1/3) (only while a sweep or audition runs)
  Stop (⌘')
------------------------------
Input: Music              (ghosted)
Sample rate: 96 kHz       (ghosted)
Headroom: profile preamp  (ghosted)
Crossfade: 10 ms          (ghosted)
Preset level match: off   (ghosted)
Profiles: ~/Library/...   (ghosted)
AutoEq                    > (ghosted items inside)
Sweep                     > (ghosted items inside)
Launch at login: on       (ghosted)
Log level: info           (ghosted)
Status: running           (ghosted)
------------------------------
Detach audio tap (global off)
Open Config Folder
earq 0.3.2
Quit
```

## CLI surface (agent-only, JSON-first, self-describing)

All commands return structured JSON on stdout (and non-zero exit + JSON error on failure: 1, or 2 for usage errors). Exceptions: `earq skill` prints the skill text, and `earq profile export --raw` prints ParametricEQ.txt. When `earqd` is not running, daemon-bound commands fail fast with `{ error: "daemon_not_running" }`, while offline profile/AutoEq/training-history commands still work. Profile history, copy, rename, and delete use `git` in `profiles.dir`.

The command list is deliberately **not** duplicated here. `Sources/EarqCore/Commands.swift` holds one table of commands (path, summary, positional args, typed options with choices and defaults, whether `earqd` is needed). The parser accepts only what the table declares, and `earq help` / `earq help <group>` / `earq <command> --help` render it as JSON, so the documentation cannot drift from the behaviour. Command groups: `version`, `help`, `skill`, `status`, `doctor`, `devices`, `headphone`, `use`, `slots`, `config`, `profile`, `autoeq`, `tone`, `train`, `listener`.

The agent skill is compiled into the CLI (`earq skill`, generated from `skills/earq-setup/SKILL.md` by `scripts/embed-skill.sh`). `earq skill install` writes a stable stub into agent skill folders that defers to `earq skill`, so updating the app updates the instructions without reinstalling the skill.

## Test fixtures

No profiles ship with the app. For development and tests we keep two AutoEq files (kr0mka measurements) as fixtures, in the tests folder only:

- HIFIMAN Arya Organic: preamp -4.9 dB, 10 filters.
- AUNE AR5000: preamp -3.9 dB, 10 filters.

They exercise the importer (peak, low shelf and high shelf types, and a preamp line). They are never loaded at runtime.

## Open questions

1. Tilt shape: exact shelf corners and Q for mid-included (starting guess: 1 kHz, Q ~0.5–0.7) vs mid-excluded (starting guess: 200 Hz and 5 kHz), to be tuned by ear.
2. Latency: what is the added delay of the tap + aggregate device, and does it matter for Music playback? Should not matter for audio-only playback, but worth measuring.
3. Hotkey: confirm Carbon `RegisterEventHotKey` for `cmd+'` works without Accessibility/Input Monitoring permission on macOS 14.4+ with a terminal in front, and how Secure Keyboard Entry affects it.
6. Signal variants: verify by listening whether `pink-oct`, `warble` or `--pulse` actually make peaks easier for novices to hear (EQ school now measures this per listener).
7. EQ school calibration: are +9 dB / Q 4 starting faults and the 4 s hit window right for novices? Does training transfer to finding real faults?
6. AutoEq search: use the repository's index file (`results/INDEX.md`, to be verified), the GitHub API, or a local clone? The index is the simplest and works with `autoeq.source` pointing at a clone.
7. Skill format: the skill is a `SKILL.md` that any agent can follow. Decide whether it also needs agent-specific packaging, and how it gets installed alongside the CLI.
