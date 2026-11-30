# AGENTS.md

`earq` is a macOS 14.4+ parametric EQ menubar daemon (`earqd.app`), C11 DSP engine (`earq_dsp`), and agent-only JSON CLI (`earq`). Zero third-party dependencies.

## Layout

- `Sources/earq_dsp/` — C11 real-time DSP + direct Core Audio IOProc (`earq_io_render`). No `_Atomic` in public headers (`include/`).
- `Sources/EarqCore/` — shared models, `ProfileStore` (+ `ProfileSimplify`), `AutoEq`, `Listener` (training trials, stats, staircases), `Tournament` (blind signal comparison), `IPCClient`, CLI dispatch, `Version.swift` (single version source).
- `Sources/earq/` — CLI entrypoint (JSON-only stdout; non-zero exit + JSON error on failure).
- `Sources/earqd/` — Core Audio private aggregate/tap engine, Unix socket `IPCServer`, `MenubarApp`.
- `Tests/` — `EarqDSPTests`, `EarqCoreTests`, `EarqdTests`, upstream `Fixtures/`.
- `skills/earq-setup/SKILL.md` — guided EQ workflow (source). `scripts/embed-skill.sh` generates `Sources/EarqCore/SkillText.swift`, which `earq skill` serves; never edit the generated file.
- `Sources/EarqCore/Commands.swift` — the CLI command table: parsing and `earq help` both come from it.
- `docs/specs/earq.md` — source-of-truth specification.
- `docs/usage.md`, `docs/dsp.md`, `docs/architecture.md`, `docs/building.md` — usage guide, DSP tradeoffs, architecture invariants, and build/signing guide.
- `docs/roadmap.md` — deferred ideas, not commitments.

## Commands

```bash
swift build --disable-sandbox
swift test --disable-sandbox
swift test --disable-sandbox --filter EarqDSPTests   # or EarqCoreTests / EarqdTests
./scripts/lint.sh                                    # format + warnings-as-errors + clang analyzer; --fix formats; --format is quick
./scripts/bundle-earqd.sh                            # builds build/earqd.app + build/earq
codesign --verify --verbose build/earqd.app
```

## Rules & gotchas

- **Lint before committing:** run `./scripts/lint.sh --fix`, then `./scripts/lint.sh`. It checks formatting (`.swift-format`: 4-space indent, 120 columns, semicolons allowed; `.clang-format`), builds with Swift `-warnings-as-errors` and C `-Wall -Wextra -Wpedantic -Wshadow -Wconversion -Werror`, and runs the clang static analyzer on `earq_dsp`. CI fails on any finding.
- **Use `swift-testing` (`import Testing`, `@Test`, `#expect`).** `XCTest` is unavailable on Command Line Tools.
- **Pass `--disable-sandbox`** to `swift build` / `swift test` when running inside sandboxed agent harnesses.
- **Hard real-time boundary:** Never call Swift, allocate, or take locks inside `earq_io_render` or `Sources/earq_dsp/` render paths. Publish chains via C11 atomics + epoch reclamation.
- **Safety invariant:** Never make the `-20 dBFS` post-DSP tone ceiling writable via `config.json` or CLI flags, and never bypass route-bound local tone arming.
- **Test isolation:** Set `EARQ_SUPPORT_DIR` to a temp directory and launch `earqd --headless --simulate` for daemon/IPC tests so user config and live audio devices are untouched.
- **Docs claim only what code or data backs.** Keep them terse and point to `earq help` instead of listing options. Dogfood findings go in the skill or `docs/roadmap.md`, not as unverified claims.
- **Keep CLI 100% JSON:** Every `earq` command prints valid JSON on stdout (except `earq skill` and `earq profile export --raw`).
- **CLI changes go through `Commands.swift`:** add or change commands and options in the table (the parser rejects anything else); `earq help` documents them. Don't list commands in docs; point to `earq help`.
- **Skill changes:** edit `skills/earq-setup/SKILL.md`, then `./scripts/embed-skill.sh` (`lint.sh --fix` does it; lint and tests fail if stale).
