# earq: spec

Status: draft. Last updated 2026-11-29.

## Summary

earq is a macOS menubar app that applies a parametric EQ to the Music app's audio and sends the result to a USB DAC. There is no editor UI. The user sets everything up by talking to an agent, which edits profile files through a CLI. The menubar is a three-way switch: **Preset A**, **Preset B**, or **Off**. A and B are slots assigned to profiles, so the same switch compares two versions of one headphone's profile, or two different profiles. The dropdown also shows every setting. The few that make sense to change from the menu (slot profiles, output device) are live items, and the rest are ghosted (greyed out) and can only be changed with the CLI or by editing the config file.

The workflow starts from a measurement-based correction, then personalises treble on the listener's own head with sweeps and A/B auditions, then adjusts tilt and taste. It uses macOS Core Audio process taps rather than a custom driver, and an agent + CLI rather than a graph UI.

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

Status is **v1** (build first), **later** (wanted, not first), or **skip**.

### Audio path and output

| Feature | Status | Notes |
| --- | --- | --- |
| Virtual audio device as input, enabling bit-perfect input | skip | Needs a driver. earq uses a Core Audio process tap instead. |
| Exclusive-mode output to the DAC | skip | Not possible with a tap. The mixer is upstream. |
| Automatic sample-rate switching to match the source | skip | The user sets the DAC rate in Audio MIDI Setup. earq follows the mixer's rate. |
| Option to use the OS mixer instead | skip | earq always uses the mixer. |
| Ask to switch output when a DAC is connected | v1 (changed) | No prompt. earq reattaches to the configured output when the device appears, and releases it when it disappears. See Robustness. |
| App keeps running with the window closed | v1 | The menubar app is the only UI. Launch at login moves from later to v1. |
| 64-bit floating-point DSP | v1 | Use double-precision biquads (`vDSP_biquadD`). |
| Output device selection | v1 | Configurable (`output.device`), selectable from the menubar. Default is the system default output. |
| Capture a single app only | v1 | Configurable (`input.source`). Default is the Music app. Other apps are untouched. |
| System volume keys control the app's volume | skip | Volume stays in Music. The DAC stays at maximum. |
| On-screen volume overlay and step size | skip | See above. |
| Software volume control | skip | Not needed. |

### Editing

| Feature | Status | Notes |
| --- | --- | --- |
| Peaking filters | v1 | Frequency, gain, Q. |
| Low and high shelf filters | v1 | Also the basis for tilt. |
| Unlimited number of filters | v1 | No cap beyond CPU. |
| Add band by button or double-click | skip | The agent adds bands from conversation. |
| Drag bands on a graph | skip | No graph UI. |
| Scroll to change Q, dials, sliders, shift for precision | skip | Replaced by exact numbers in a command or profile file. |
| Type exact values | v1 | This is the main way to edit. |
| Real-time changes with no apply step | v1 | The running app reloads a profile as soon as it changes. |
| Floating panel with filter type, delete, band select | skip | No UI. |
| Delete a band | v1 | CLI command. |
| Reset everything | v1 | CLI command, restores the last saved version. |
| Sort bands by frequency | skip | Not needed. Bands are stored sorted. |
| Lock controls | v1 | A profile flag the CLI refuses to edit while set. Called "lock in" in conversation. |
| Per-ear (left or right only) filters | v1 | Each band has an optional channel. |
| Link a band back to both channels | v1 | Clear the channel on the band. |
| Undo and redo with full edit history | later | Replaced in v1 by profile versions (see below). A real undo stack is optional. |

### Tilt

| Feature | Status | Notes |
| --- | --- | --- |
| Tilt control across 20 Hz to 20 kHz | v1 | Implemented as a low shelf and high shelf pair moved in opposite directions. |
| Option to exclude the mid-range | v1 | A mid-range-excluded tilt is two plateaus, which is what shelves give. A mid-included tilt is a gentler slope with wider shelf spacing. |

### Measurements, targets and personalisation

| Feature | Status | Notes |
| --- | --- | --- |


| Show or hide headphone response, overlay original vs EQ'd | skip | No graph. In its place, `earq curve` prints the combined response of a profile as numbers (gain at chosen frequencies, largest boost and cut), so the agent can check what a profile does without a picture. |
| Import your own measurements with smoothing and rig compensation | skip | Out of scope for v1. Raw measurements are not needed because AutoEq files exist. |
| Built-in target curves, custom targets | skip | The user's target is their ear. AutoEq profiles already include a target. |
| Auto EQ (precise convolution mode, traditional band mode) | skip | Replaced by AutoEq import. |
| Import an AutoEq `ParametricEQ.txt` | v1 | Starting point for each headphone. Configurable: search AutoEq by name, choose the measurer, or import a local file or URL. Nothing is hard-coded. See AutoEq import. |
| Tone generator: sweep a sine through the chain | v1, top priority | An interactive sweep session that plays through the same filters as music, so you hear the EQ. See Sweep UX. |
| "I hear a peak" and "I hear a dip" buttons | v1, top priority | Becomes `earq sweep peak` and `earq sweep dip`, which stop the sweep and add a candidate filter at the frequency you reacted to, then start a refine loop. See Sweep UX. |
| The four-step workflow (low frequencies, treble personalisation, tilt, taste) | v1, top priority | Shipped as an agent skill that walks the user through it. See Guided setup. |
| Fix big tuning problems first (a large mid-range or treble hump) | v1 | A skill step before personalisation, using ordinary filter commands. |
| Auto EQ limited to low frequencies (up to 1 kHz by default) | v1 | Replaced by `earq autoeq import --up-to <hz>`, which keeps only the filters at or below the cutoff. |

### Chain features

| Feature | Status | Notes |
| --- | --- | --- |
| Convolution (mono or stereo impulse responses) | skip | Large feature. Revisit only if needed. |
| Upsampling to 768 kHz, up to 7.3 million taps | skip | Large DSP project. Not needed for EQ. |
| A/B compare against another preset or no EQ | v1 | Menubar switch with three states: Preset A, Preset B, Off. "Off" is the no-EQ reference. Switching mid-playback must not click or restart audio. |
| Hold-to-compare while playing | skip | The menubar switch replaces it. |
| Loudness-matched A/B with manual offset | later | Compute a level offset analytically from the filter curves, and allow a manual offset per slot. Until then, level differences between A and B can bias the comparison, so keep the preamp set from each profile's headroom. |
| Trim (manual gain) | v1 | The preamp value in the profile. |
| Automatic headroom | v1 | Compute the preamp from the largest boost in the filter chain, so peaks never clip. Not dynamic. |
| Clipping indicator | later | Log a warning if output peaks exceed full scale. |
| Mute | skip | Music has its own pause. |
| Bypass | v1 | The "Off" state in the menubar switch. |

### Presets and sync

| Feature | Status | Notes |
| --- | --- | --- |
| Save, load and update presets | v1 | Profiles on disk. |
| Import and export presets | v1 | Copy the file. |
| Cloud sync across devices | skip | Use git. |
| Subscription, lifetime licence, three-computer limit | skip | Not applicable. |
| Menubar presence | v1 | A switch with Preset A, Preset B and Off, plus the settings display described under Configuration. |
| Configurable settings | v1 | Added for earq: a config file, a `config` CLI, and a menubar display that ghosts out CLI-only settings. |

## Architecture

Single Swift package, built with `swiftc` or `swift build`, no third-party dependencies.

- **earqd (menubar app):** an `NSStatusItem` whose menu has three mutually exclusive items, Preset A, Preset B and Off, followed by the settings display (see Configuration). The app owns the audio engine and keeps the chosen state across restarts.
- **Audio engine:** a Core Audio process tap on the configured input source, an aggregate device, an IO callback, and biquad processing with `vDSP_biquadD`. Output goes to the configured output device.
- **earq (CLI):** edits profiles and config, imports AutoEq files, generates sweeps and marks, and tells the app to reload.
- **IPC:** the app watches the profile directory and the config file for changes. The CLI sends state-change requests over a Unix socket or a distributed notification. Pick one in the first build.

## Robustness

Gaps found in a review of the walkthrough and the audio path. None of these are visible in the UI, but all of them decide whether the tool is trustworthy day to day.

- **Off is a true bypass.** In the Off state earq releases the tap and stops muting Music, so macOS plays Music directly to its normal output. Nothing of earq is in the signal path.
- **Sample-rate changes.** Filter coefficients depend on the sample rate. If the mixer's rate changes (for example, the DAC rate is changed in Audio MIDI Setup), earq recomputes every coefficient and rebuilds its filters before processing more audio.
- **Output hot-plug.** When the configured output device disappears (DAC unplugged or asleep), earq stops processing and releases the tap, so Music is not silenced. When the device returns, earq reattaches. The status line says which.
- **Music launches and quits.** The tap is tied to a running process. earq waits for the input app to start, attaches when it appears, and detaches when it quits.
- **Crash safety.** If earqd quits or crashes, the tap and aggregate device go away with it and Music returns to normal output. This needs a test.
- **Other audio is untouched.** Only the configured input source is captured. System sounds and other apps play normally.
- **Clipping.** The profile preamp (or auto headroom) keeps peaks below full scale. earq logs a warning if output ever exceeds it.

## Profiles

Location: `~/Library/Application Support/earq/profiles/<name>/`.

- `profile.json`: the current profile.
- `versions/`: every saved version. The agent saves a new version after each change.

Profile contents:

- `name`, `preamp_db`, `locked`
- `tilt`: amount in dB, and whether the mid-range is included
- `bands`: a list of `{ type: peak | lowshelf | highshelf, fc_hz, gain_db, q, channel: both | left | right, enabled }`
- `source`: where the base came from, such as the AutoEq measurer

Import and export use AutoEq's `ParametricEQ.txt` so profiles stay interchangeable with other tools.

Undo in v1 means restoring a previous version from `versions/`. A true undo or redo stack can come later.

## AutoEq import

AutoEq is the source of starting profiles, but earq contains no headphone data. The user says which headphones they have, and the agent imports the right correction.

### Sources

Import accepts any of:

- **A headphone name:** earq searches the AutoEq results and lists matches, with the measurer and form factor of each (for example over-ear or in-ear). If there is one clear match it can be imported directly.
- **A specific entry:** a measurer plus a headphone name, for when several measurers have measured the same model.
- **A local file:** any AutoEq-style `ParametricEQ.txt`, or any Equalizer APO filter text file.
- **A URL:** a direct link to such a file.

### Behaviour

- The imported file becomes a new profile, named by the user, with the `source` field recording the measurer, the headphone name and where it came from.
- If the name is ambiguous, import lists the choices and stops. It never picks silently.
- The importer maps AutoEq filter types onto earq's: `PK` to peak, `LSC` and `LS` to low shelf, `HSC` and `HS` to high shelf. Other filter types (low pass, high pass, notch, and so on) are not supported in v1, and the importer refuses the file and names the line it could not read.
- The AutoEq preamp line is kept as the profile's `preamp_db`.
- Importing the same headphone again creates a new version of the same profile, or a new profile if the user asks for one. Existing profiles are never overwritten silently.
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

## Sweep UX

The sweep is the most important interaction. The loop is: sweep, hit **stop** the moment you hear something, then tell the agent whether it is a peak or a dip, hear the area around it, fix it, check it, and carry on. Stop is the only control that has to be instant, so it is a hotkey and a menubar item. Everything after that is a conversation with the agent. The sweep runs inside the app and never waits for the agent.

### Flow

1. **Start.** `earq sweep start` plays a slow logarithmic sine sweep through the active profile (slot A or B, or whichever the sweep is started on), so cuts you have already made are audible. It replaces the music while it runs.
2. **Stop.** You press the stop hotkey or choose **Stop here** in the menubar. The sweep freezes at once and holds a steady tone. The app records two positions: where it stopped, and where the sweep was `sweep.reaction_ms` earlier (default 1500 ms), since you reacted late. You can also just say "stop" and the agent runs `earq sweep stop`, which does the same thing more slowly.
3. **Mark.** You tell the agent "peak" or "dip". The agent runs `earq sweep status` to read the stop position, then `earq sweep peak` or `earq sweep dip`. With no frequency given, this uses the recorded stop position, so the agent's delay does not matter. It adds a **candidate filter** at the reaction-adjusted frequency. A peak gets a cut and a dip gets a boost, by default 3 dB and Q 4, and it switches to refine mode. If the sweep is still running when the command arrives, it stops first.
4. **Refine loop.** The sweep now loops back and forth across a narrow band, by default a third of an octave either side of the candidate, passing through its filter. You listen and say what is wrong:
   - "higher" or "lower": `earq sweep nudge up|down` moves the candidate by a small step (default 1/12 octave).
   - "deeper" or "shallower": changes the gain by 1 dB.
   - "wider" or "narrower": changes Q.
   - "wider sweep" or "narrower sweep": changes the loop width.
   Each change takes effect while the loop keeps playing, with no restart.
5. **Check.** `earq sweep toggle` switches the candidate on and off while the loop plays, so you can hear what it does. This is the "see if it's fixed" step.
6. **Accept or drop.** "Fixed" runs `earq sweep accept`, which keeps the filter and resumes the main sweep from where it stopped. "Nope, drop it" runs `earq sweep drop`, which removes the candidate and also resumes the main sweep.
7. **Finish.** `earq sweep done` saves a new profile version with all accepted filters. `earq sweep cancel` restores the profile as it was before the session.

Other controls:

- `earq sweep back [seconds]` steps back along the sweep, for when the stop was too late. It repeats the section and holds a tone at the new position.
- `earq sweep at <hz>` jumps to a specific frequency and loops around it, for revisiting a spot.
- `earq sweep pause` and `earq sweep resume` pause the sweep without marking anything.
- `earq sweep tone <hz>` holds a fixed tone.

### Instant controls

The agent has a delay, so only one control acts immediately: stop.

- **Global hotkey:** one key, configured with `sweep.stop_hotkey`. While the sweep runs it stops. While it is stopped it resumes the main sweep from where it stopped, so the same key does "stop, talk, carry on". It works while another app has focus.
- **Menubar:** while a sweep runs, the menu shows the current frequency and **Stop here**. While stopped, it shows the stopped frequency and **Resume**.
- Marking a peak or dip, and every refinement, stays with the agent. These need a conversation anyway, and the stop position is already recorded.
- The hotkey should use an API that does not need the Accessibility or Input Monitoring permission (the Carbon `RegisterEventHotKey` call is believed not to, to be verified). If it does need one, the menubar item is still enough and the hotkey becomes optional.

### Safety and sound

- The tone starts with a fade in. Level is `sweep.level_dbfs` (default -30 dBFS) and is capped by `sweep.max_dbfs`. The agent must not raise the level without being asked.
- Changing a filter while the loop plays must not click. Coefficient changes are smoothed and the sweep keeps continuous phase.
- A sweep through the unfiltered response is available too, by starting it on Off. This is useful for hearing the raw headphone.

### Session state

- The session works on a working copy of the profile. Nothing is saved until `done`.
- The menubar status line shows the session (sweeping at 5.6 kHz, refining 2.9 kHz, three filters pending) so you can see where you are.
- `earq sweep status` returns the same information as JSON for the agent, including the current frequency, the mode, and the candidate list.

### Defaults

| Setting | Default |
| --- | --- |
| `sweep.from_hz`, `sweep.to_hz` | 1000, 20000 |
| `sweep.octaves_per_second` | 0.07 (about 60 seconds for the full range) |
| `sweep.reaction_ms` | 1500 |
| `sweep.loop_width_octaves` | 0.66 (a third of an octave either side) |
| `sweep.level_dbfs`, `sweep.max_dbfs` | -30, -20 |
| `sweep.stop_hotkey` | `ctrl+opt+space` (stop while sweeping, resume while stopped) |
| New peak candidate | -3 dB, Q 4 |
| New dip candidate | +3 dB, Q 4 |

## Guided setup (agent skill)

earq ships with an agent skill, `skills/earq-setup/SKILL.md`, that walks a user through setting up a pair of headphones. The skill walks through a four-step setup process. The user only talks to the agent. The agent runs the CLI.

### Why a skill

The method matters as much as the tool. The key idea is that the measurement is trusted for the bass but not for the treble, because the headphone behaves differently on the user's head. The skill encodes that order of work so the agent does not simply apply a full AutoEq profile and stop.

### Steps

**Step 0: preparation.**
- Run `earq doctor` to check the install, the system-audio permission, the output device, the input source, the mixer sample rate, and that Music is running.
- Ask which headphones the user has, then `earq autoeq search` and `earq autoeq import`, importing with `--up-to 1000` so only the bass-region filters are kept.
- Create the profile, assign it to slot A, set the state to A, and ask the user to lower the volume before any tone plays.

**Step 1: correct the low frequencies from the measurement.**
- Low frequencies are consistent from head to head as long as the seal is good, so this part follows the measurement.
- Check the result with music. If the headphone has a big tuning problem elsewhere (a large mid-range or treble hump), fix that first with ordinary filter commands, because it makes the next step harder to judge.
- Save a version: "step 1: bass from measurement".

**Step 2: personalise the treble by ear.**
- Run the sweep loop (see Sweep UX) over the treble, by default 1 kHz to 20 kHz.
- For each peak or dip the user reports: mark it, refine it, check it, accept or drop it.
- The goal is not equal loudness across the whole sweep. Only the big peaks and dips matter, and the skill tells the user to stop once those are sorted. The skill says that about 90% of the benefit comes from the big ones, as the walkthrough does.
- Then offer a per-ear pass: if the user hears a peak in one ear only, move that filter to one channel.
- Save a version: "step 2: treble personalised".

**Step 3: adjust tilt.**
- Play music the user knows. Apply small tilt steps (default 0.5 dB) and ask for a verdict after each.
- Try with and without the mid-range excluded.
- Use slots to compare: B is the new tilt, A is the previous version.
- Save a version: "step 3: tilt".

**Step 4: preference tuning.**
- Offer the common adjustments as a short menu, applied with ordinary filters at small starting amounts (see the table below). The user picks and the agent applies and asks for a verdict.
- Compare with the previous step using A and B.
- Save a version: "step 4: preference".

**Wrap-up.**
- Offer to compare the finished profile with Off and with the plain AutoEq import (both are just profiles in the slots).
- Offer to lock the profile (`earq lock`).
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
| Correct only low frequencies from the measurement | The `--up-to` cutoff on import |
| Fix large problems first | `earq add`, `earq set` |
| Personalise treble with a tone | Sweep UX |
| Per-ear correction | Band `channel` |
| Adjust tilt with music | `earq tilt` with small steps, plus A/B slots |
| Preference tuning | `earq add`, `earq set` and A/B slots |
| Compare to before | Profile versions and the A/B menubar switch |
| Save at each stage | `earq save` and `earq versions` |
| Lock in the finished result | `earq lock` |

### Skill requirements

- The skill is written for an agent that can run shell commands. It starts by running `earq doctor` and `earq status`, never assuming the state.
- After each step it saves a version with a note, so the user can go back to any earlier step.
- It never raises the tone level without being asked, and always asks the user to reduce the volume before the first sweep.
- It keeps its messages short and asks one question at a time, because the user is listening to music or a tone while talking.
- It tells the user that the aim is a result that sounds right to them on their own head, not a match to a target line. The walkthrough calls strict single-line targets outdated, and earq has no target curves.
- It reminds the user that the measurement is trusted for the bass only, and that the headphone's fit and seal affect the bass result.

## Configuration

Location: `~/Library/Application Support/earq/config.json`. The config file is the source of truth. The CLI and the menubar both write to it, and the app picks up hand edits live.

| Key | Default | Menubar | Notes |
| --- | --- | --- | --- |
| `state` | `off` | live (Preset A, Preset B, Off) | Persisted across restarts. |
| `slots.a`, `slots.b` | none | live (submenu of profiles) | Profile name for each slot. |
| `output.device` | `system-default` | live (submenu of output devices) | Device name or UID. If the device is missing, earq releases the tap and says so in the status line (see Robustness). It does not fall back to another device. |
| `input.source` | `com.apple.Music` | ghosted | Bundle ID of the app to tap, or `system` for all apps. |
| `switch.crossfade_ms` | `10` | ghosted | Crossfade time when changing state. |
| `headroom.mode` | `profile` | ghosted | `profile` uses each profile's `preamp_db`. `auto` computes the preamp from the largest boost in the chain. |
| `profiles.dir` | `~/Library/Application Support/earq/profiles` | ghosted | Where profiles live. |
| `autoeq.*` | see AutoEq import | ghosted (in an AutoEq submenu) | Source, preferred measurers, form factor and cache. |
| `sweep.*` | see Sweep UX | ghosted (in a Sweep submenu) | Range, speed, reaction delay, loop width and level. |
| `log.level` | `info` | ghosted | |
| `launch_at_login` | `true` | ghosted | An always-on EQ should come back after a restart. |

Rules:

- Anything that shows in the menu comes from the config. Nothing is hard-coded in the UI.
- Ghosted items are disabled menu items that still show the current value. Their tooltips name the CLI command that changes them, such as `earq config set input.source com.spotify.client`.
- Read-only live information is also ghosted: input source, sample rate of the mixer, and a status line (running, needs permission, config error).
- An invalid config does not stop the app. It keeps the last good config and shows the error on the status line.
- Every setting can be read and changed with `earq config get|set`, and changes appear in the menu without restarting.

Menu layout:

```text
earq
------------------------------
 (x) Preset A: Arya Organic
     Preset B: Arya Organic v2
     Off
------------------------------
Slot A profile            >
Slot B profile            >
Output                    >
------------------------------
Sweep: 5.6 kHz            (only while a sweep runs)
  Stop here                (while sweeping; becomes Resume when stopped)
------------------------------
Input: Music              (ghosted)
Sample rate: 44.1 kHz     (ghosted)
Headroom: profile preamp  (ghosted)
Crossfade: 10 ms          (ghosted)
Profiles: ~/Library/...   (ghosted)
Status: running           (ghosted)
------------------------------
Open Config Folder
Quit
```

## CLI sketch

```text
earq autoeq search <query>
earq autoeq import <headphone> [--measurer <m>] [--name <profile>] [--up-to <hz>]
earq doctor                         # check install, permission, devices, rate
earq save <name> --note "step 2: treble personalised"
earq versions <name>                # list saved versions with notes
earq import <name> <file-or-url>    # any AutoEq-style filter file
earq show <name>
earq set <name> <band> --fc 3000 --gain -2 --q 3
earq add <name> peak --fc 3000 --gain -2 --q 3 [--channel left]
earq remove <name> <band>
earq tilt <name> <db> [--exclude-mid]
earq mark <name> peak|dip <hz>      # add a filter directly, outside a sweep
earq sweep start [--on a|b|off] [--from 1000 --to 20000]
earq sweep stop | pause | resume
earq sweep peak | dip               # stop and add a candidate, then refine
earq sweep nudge up|down [--steps n]
earq sweep deeper | shallower | wider | narrower
earq sweep toggle                   # candidate on/off, to hear if it works
earq sweep accept | drop            # keep or remove the candidate, resume
earq sweep back [seconds]
earq sweep at <hz> | tone <hz>
earq sweep status                   # JSON: frequency, mode, candidates
earq sweep done | cancel            # save a version, or restore the original
earq lock <name> / unlock <name>
earq revert <name> [<version>]
earq list                           # profiles
earq copy <name> <new-name>
earq rename <name> <new-name>
earq delete <name>
earq export <name> [<file>]         # AutoEq-style text, to share or reuse
earq curve <name> [--at 100,1k,5k]  # combined response as numbers
earq ab <profile-a> <profile-b>     # assign the two slots
earq use a | b | off                # same as the menubar switch
earq status                         # current state, slot assignments and config
earq config get [<key>]
earq config set <key> <value>       # e.g. output.device "My USB DAC"
earq config path
earq devices                        # list output devices and tappable apps
```

## Test fixtures

No profiles ship with the app. For development and tests we keep two AutoEq files (kr0mka measurements) as fixtures, in the tests folder only:

- HIFIMAN Arya Organic: preamp -4.9 dB, 10 filters.
- AUNE AR5000: preamp -3.9 dB, 10 filters.

They exercise the importer (peak, low shelf and high shelf types, and a preamp line). They are never loaded at runtime.

## Open questions

1. IPC: Unix socket or distributed notifications?
2. Does the system-audio permission prompt work for a plain binary, or does earqd need an app bundle with `NSAudioCaptureUsageDescription`?
3. Tilt shape: the default shelf corners and Q. Starting guess is a low shelf at 200 Hz and a high shelf at 5 kHz, to be tuned by ear.
4. Latency: what is the added delay, and does it matter for Music playback? It should not matter for audio-only playback, but it is worth measuring.
5. Output default: follow the system default, or require an explicit device so a switch to speakers or AirPods never plays through the EQ chain?
6. How to verify without listening: tone and loopback tests to check filter gain at known frequencies.
7. A/B switching: crossfade filter coefficients over a few milliseconds to avoid clicks, or switch instantly? Starting guess is a short crossfade.
8. Original audio: when tapping Music, the original path should be muted so the music is not heard twice. Check that the tap API supports this and that it does not affect other apps.
9. Sweep reaction delay: is 1500 ms a good default, and should "peak" use the delayed frequency while "stop" holds the current one? To be tuned by ear.
10. Sweep command latency: the CLI to app path must be fast enough that a stop lands within a fraction of a second. Measure it.
11. Hotkey: confirm that a global stop hotkey works without the Accessibility or Input Monitoring permission. If it needs one, decide whether it is worth asking for. Also pick a good default key combination.
12. Which other settings should be live in the menu? Starting guess is only slots and output, with everything else ghosted.
13. AutoEq search: use the repository's index file (believed to be `results/INDEX.md`, to be verified), the GitHub API, or a local clone? The index is the simplest and works with `autoeq.source` pointing at a clone.
14. AutoEq filter types: AutoEq files can contain `LSC` and `HSC` (shelves with Q). Confirm these map cleanly onto earq's shelf type, and decide how to treat the other types in a future version.
15. Import cutoff: is 1000 Hz the right default for `--up-to`, and what should happen to a filter whose centre is below the cutoff but whose reach extends above it? The walkthrough only says it corrects up to 1 kHz by default.
16. Skill format: the skill is a `SKILL.md` that any agent can follow. Decide whether it also needs agent-specific packaging, and how it gets installed alongside the CLI.
