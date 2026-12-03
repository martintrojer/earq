# Architecture

`earq` is a single SwiftPM package with four modules and zero third-party dependencies.

```text
  Agent ──(JSON CLI)──▶ earq ──(Unix socket)──▶ earqd.app (Swift)
                                                   │
                                                   ├── MenubarApp (NSStatusItem, Carbon hotkeys, SMAppService)
                                                   ├── IPCServer + DirectoryWatcher (background queues)
                                                   ├── AudioEngine (private aggregate + dynamic private tap)
                                                   └── earq_dsp (C11 real-time IOProc + TPT-SVF + tone engine)
```

## Modules

| Module | Language | Responsibility |
| --- | --- | --- |
| `Sources/earq_dsp/` | C11 | Hard real-time IOProc (`earq_io_render`), 64-bit Cytomic TPT-SVF filter chains, complementary linear crossfade, epoch/ack chain reclamation, sample-rate-invariant pink noise + cascaded fractional-octave bandpass, sample-counted sweep/audition engine, `-20 dBFS` post-DSP tone ceiling, peak metering. |
| `Sources/EarqCore/` | Swift | Shared `Codable` models (`Profile`, `Config`, IPC payloads), `ProfileStore` (atomic writes, `--if-rev`, advisory `locked`, RBJ curve/headroom math), `AutoEq` (index search, strict `ParametricEQ.txt` parser/exporter, `LS`/`HS` `S=0.9` conversion, `--up-to` report), `IPCClient`. |
| `Sources/earq/` | Swift | Agent-only JSON-first CLI (see `earq help`). Offline profile/AutoEq commands work without `earqd`; daemon commands fail fast with `daemon_not_running`. |
| `Sources/earqd/` | Swift | Menubar daemon (`earqd.app`). Single writer for `config.json` (exclusive `earqd.lock`), Core Audio private aggregate + dynamic tap lifecycle, idle-sleep gating, format quiesce, stall watchdog, sleep/wake & hot-plug recovery, route-bound local tone arming. |

## Key invariants

1. **Real-time audio boundary:** `AudioEngine` registers the C function `earq_io_render` directly as the Core Audio IOProc. Zero Swift runtime calls, zero ARC, zero heap allocations, and zero locks occur on the audio thread. Filter chains are built off-thread, published via C11 atomics, and reclaimed only after the IOProc advances past their epoch.
2. **Private Core Audio objects:** Both the aggregate device (`kAudioAggregateDeviceIsPrivateKey = 1`) and process tap (`CATapDescription.privateTap = true`) are private, so a crash tears them down automatically with zero stale system devices.
3. **Idle-sleep gating:** IOProc runs only while the tapped process reports `kAudioProcessPropertyIsRunningOutput == 1` or a tone/sweep is active, allowing the Mac to idle-sleep normally. Because Core Audio can accept process property listeners without delivering callbacks, `earqd` backs them up with a 100 ms `IsRunningOutput` poll and a 1 s topology fallback.
4. **Hearing safety:** Tone playback requires explicit local arming bound to the current output route generation (reset on route change, sleep, or restart), starts at `-45 dBFS`, auto-stops by sample count inside `earq_dsp`, and passes through a compiled `-20 dBFS` post-DSP peak ceiling that neither the CLI nor `config.json` can raise.
5. **Listener profile:** `listener.json` (per user, shared across headphones) holds raw training trials; `earqd` appends graded trials, the CLI records answers. Both write under an flock with atomic rename. All statistics are derived on read (`Sources/EarqCore/Listener.swift`).
6. **Off vs Detach:** `Off` keeps the configured output route and applies the previously active slot's effective preamp for clickless linear-crossfade A/B/Off comparison. `Detach` releases the tap completely.
7. **Loudness matching:** with `switch.level_match`, each preset gets an estimated loudness (stereo pink-noise power weighted to roughly 150 Hz–6 kHz, including preamp, bands and tilt). Louder presets and Off are attenuated to the quietest, never boosted. The gains are published with the chains in one real-time-safe snapshot and ride the existing crossfade.
8. **Switch hotkeys:** `switch.toggle_hotkey` / `switch.cycle_hotkey` are Carbon hotkeys that stay registered while set (the stop key only exists during a sweep). They dispatch through the same path as `earq use`; registration state is reported in `earq status`.

See [DSP design & tradeoffs](dsp.md) for filter topology, precision, Nyquist cramping, and headroom tradeoffs.
