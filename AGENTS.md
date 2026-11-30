# AGENTS.md

`earq` is a macOS 14.4+ parametric EQ menubar daemon (`earqd.app`), C11 DSP engine (`earq_dsp`), and agent-only JSON CLI (`earq`). Zero third-party dependencies.

## Layout

- `Sources/earq_dsp/` — C11 real-time DSP + direct Core Audio IOProc (`earq_io_render`). No `_Atomic` in public headers (`include/`).
- `Sources/EarqCore/` — shared models, `ProfileStore`, `AutoEq`, `Listener` (training trials, stats, staircase), `IPCClient`, CLI dispatch, `Version.swift` (single version source).
- `Sources/earq/` — CLI entrypoint (JSON-only stdout; non-zero exit + JSON error on failure).
- `Sources/earqd/` — Core Audio private aggregate/tap engine, Unix socket `IPCServer`, `MenubarApp`.
- `Tests/` — `EarqDSPTests`, `EarqCoreTests`, `EarqdTests`, upstream `Fixtures/`.
- `skills/earq-setup/SKILL.md` — guided 4-step user EQ workflow.
- `docs/specs/earq.md` — source-of-truth specification.
- `docs/usage.md`, `docs/dsp.md`, `docs/architecture.md`, `docs/building.md` — usage guide, DSP tradeoffs, architecture invariants, and build/signing guide.

## Commands

```bash
swift build --disable-sandbox
swift test --disable-sandbox
swift test --disable-sandbox --filter EarqDSPTests   # or EarqCoreTests / EarqdTests
./scripts/lint.sh                                    # format check (swift format + clang-format); --fix rewrites
./scripts/bundle-earqd.sh                            # builds build/earqd.app + build/earq
codesign --verify --verbose build/earqd.app
```

## Rules & gotchas

- **Format before committing:** run `./scripts/lint.sh --fix`, then `./scripts/lint.sh`. Style lives in `.swift-format` (4-space indent, 120 columns, semicolons allowed) and `.clang-format`. CI fails on any difference.
- **Use `swift-testing` (`import Testing`, `@Test`, `#expect`).** `XCTest` is unavailable on Command Line Tools.
- **Pass `--disable-sandbox`** to `swift build` / `swift test` when running inside sandboxed agent harnesses.
- **Hard real-time boundary:** Never call Swift, allocate, or take locks inside `earq_io_render` or `Sources/earq_dsp/` render paths. Publish chains via C11 atomics + epoch reclamation.
- **Safety invariant:** Never make the `-20 dBFS` post-DSP tone ceiling writable via `config.json` or CLI flags, and never bypass route-bound local tone arming.
- **Test isolation:** Set `EARQ_SUPPORT_DIR` to a temp directory and launch `earqd --headless --simulate` for daemon/IPC tests so user config and live audio devices are untouched.
- **Keep CLI 100% JSON:** Every `earq` command prints valid JSON on stdout (except `earq profile export --raw`). Keep `skills/earq-setup/SKILL.md` in sync with any CLI changes.
