# Installing, building, and signing earq

## Option A: Install a prebuilt DMG (recommended)

Download `earq-<version>-macos-<arch>.dmg` from [GitHub Releases](../../releases). Each DMG contains:
- `earqd.app` (menubar daemon + bundled `earq` CLI)
- `install.sh` (one-line setup helper)
- the `earq-setup` agent skill, built into the CLI (`earq skill`; `earq skill install` writes the stub)

Install:

1. Double-click the `.dmg` and drag **`earqd.app`** to **Applications**.
2. Open the macOS **Terminal** app (`⌘ Space` → type `Terminal` → press Return) and run:

```bash
bash /Volumes/earq*/install.sh
```

*(This runs `xattr -dr com.apple.quarantine /Applications/earqd.app`, symlinks `/usr/local/bin/earq`, runs `earq skill install` (a stub in `~/.agents/skills/earq-setup/` and `~/.claude/skills/earq-setup/` that defers to `earq skill`), initializes `~/Library/Application Support/earq/profiles` as a git repo, and opens `earqd.app`.)*

> **Note on ad-hoc signed releases:** Because prebuilt DMGs are ad-hoc signed, upgrading to a new release changes the binary's hash and may require re-toggling `earqd` in *System Settings → Privacy & Security → Screen & System Audio Recording*. If you rebuild or upgrade frequently, see the optional self-signed certificate section below.

---

## Option B: Build from source

### Requirements
- macOS 14.4 or later (Apple silicon or Intel)
- Xcode Command Line Tools (`swift` 5.9+ / 6.x)
- No third-party packages or paid Apple Developer account

### Build, test, and bundle

```bash
swift build --disable-sandbox
swift test --disable-sandbox        # uses swift-testing (no full Xcode / XCTest needed)
./scripts/bundle-earqd.sh release   # builds build/earqd.app + build/earq
./scripts/package-dmg.sh 0.1.0      # optional: packages build/earq-0.1.0-macos-<arch>.dmg + .sha256
```

---

## Optional extra: local self-signed certificate (keeps TCC across rebuilds)

macOS tracks **System Audio Recording** permissions (TCC) by code-signing identity. Ad-hoc signing (`-`) ties the grant to the exact binary hash, so every rebuild resets it. Creating a free local self-signed certificate in Keychain Access ties the grant to your certificate + bundle ID (`com.earq.earqd`), so TCC survives rebuilds:

1. Open **Keychain Access** → menu bar **Keychain Access → Certificate Assistant → Create a Certificate…**
2. Set **Name:** `earq-dev`, **Identity Type:** `Self Signed Root`, **Certificate Type:** `Code Signing`, then click **Create**.
3. Verify and build:
   ```bash
   security find-identity -v -p codesigning
   SIGN_IDENTITY="earq-dev" ./scripts/bundle-earqd.sh release
   codesign --verify --verbose build/earqd.app
   ```

---

## CI & Releases

- **CI (`.github/workflows/ci.yml`):** On every push to `main` and pull request (`macos-15`): a `lint` job (`./scripts/lint.sh`: format, warnings-as-errors, clang analyzer) and a test job (`swift build --disable-sandbox`, `swift test --disable-sandbox`, `./scripts/bundle-earqd.sh release`, `codesign --verify`).
- **Release (`.github/workflows/release.yml`):** Tagging `v*` (e.g. `git tag v0.1.0 && git push --tags`) builds the release DMG + SHA-256 checksum and publishes them to a GitHub Release. `workflow_dispatch` builds and uploads the artifact only; publishing is tag-only.
