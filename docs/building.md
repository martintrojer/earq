# Installing, building, and signing earq

## Option A: Install a prebuilt DMG (recommended)

Download `earq-<version>-macos-arm64.dmg` from [GitHub Releases](../../releases). Each DMG contains:
- `earqd.app` (menubar daemon)
- `earq` (JSON CLI binary)
- `skill/SKILL.md` (the `earq-setup` guided setup skill)

Install:

```bash
# 1. Mount the DMG (double-click it) and copy the app + CLI
cp -R /Volumes/earq*/earqd.app /Applications/
cp /Volumes/earq*/earq /usr/local/bin/earq

# 2. Clear macOS Gatekeeper quarantine (release builds are ad-hoc signed, not notarized)
xattr -dr com.apple.quarantine /Applications/earqd.app /usr/local/bin/earq

# 3. Install the agent skill and initialize the profiles git repo
mkdir -p ~/.agents/skills/earq-setup ~/Library/Application\ Support/earq/profiles
cp /Volumes/earq*/skill/SKILL.md ~/.agents/skills/earq-setup/SKILL.md
git -C ~/Library/Application\ Support/earq/profiles init

# 4. Launch earqd
open /Applications/earqd.app
```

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

- **CI (`.github/workflows/ci.yml`):** Runs `swift build`, `swift test`, `./scripts/bundle-earqd.sh release`, and `codesign --verify` on every push to `main` and pull request (`macos-15`).
- **Release (`.github/workflows/release.yml`):** Tagging `v*` (e.g. `git tag v0.1.0 && git push --tags`) or triggering `workflow_dispatch` runs tests, builds the release DMG + SHA-256 checksum, and publishes them to a GitHub Release.
