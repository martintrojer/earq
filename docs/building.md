# Building, signing, and installing earq

## Requirements

- macOS 14.4 or later (Apple silicon or Intel)
- Xcode Command Line Tools (`swift` 5.9+ / 6.x)
- No third-party packages or paid Apple Developer account required

## Build & test

```bash
swift build --disable-sandbox
swift test --disable-sandbox
```

> **Note:** Tests use `swift-testing` (`import Testing`), which works with Command Line Tools alone (full Xcode / `XCTest` is not required).

## Code signing & TCC permissions

macOS tracks **System Audio Recording** permissions (TCC) by an app's **code-signing identity** (its Designated Requirement):

- **Ad-hoc signing (`codesign --sign -`, the default):** binds the grant to the exact binary hash. Every rebuild invalidates the permission, causing macOS to re-prompt or silently feed zeros to the tap.
- **Local self-signed certificate (recommended, free):** binds the grant to your certificate + bundle ID (`com.earq.earqd`), so TCC permissions **survive rebuilds**.

### Create a local self-signed certificate (one-time, ~30 seconds)

1. Open **Keychain Access** (Spotlight → `Keychain Access`).
2. Menu bar: **Keychain Access → Certificate Assistant → Create a Certificate…**
3. Enter:
   - **Name:** `earq-dev` (or any name you prefer)
   - **Identity Type:** `Self Signed Root`
   - **Certificate Type:** `Code Signing`
4. Click **Create** (accept defaults).
5. Confirm it is visible to `codesign`:
   ```bash
   security find-identity -v -p codesigning
   ```

## Bundle `earqd.app` and `earq`

```bash
SIGN_IDENTITY="earq-dev" ./scripts/bundle-earqd.sh
```

This produces:
- `build/earqd.app` — signed menubar app bundle with `LSUIElement = true` and `NSAudioCaptureUsageDescription`
- `build/earq` — release CLI binary

Verify the bundle signature:
```bash
codesign --verify --verbose build/earqd.app
```

## Install

```bash
# Copy app to /Applications and CLI to PATH
cp -R build/earqd.app /Applications/
cp build/earq /usr/local/bin/earq

# Initialize the profiles git repository
mkdir -p ~/Library/Application\ Support/earq/profiles
git -C ~/Library/Application\ Support/earq/profiles init

# Launch earqd
open /Applications/earqd.app
```

Install the guided setup skill (`skills/earq-setup/SKILL.md`) into your agent's skills directory (for example `~/.agents/skills/earq-setup/SKILL.md`).

## First-run hardware checklist

1. Run `earq doctor` and `earq devices`.
2. Select your USB DAC explicitly (`earq config output.device <uid>` or from the menubar **Output** menu).
3. Play a track in Music and switch to **Preset A** or **Off**; approve the macOS System Audio Recording prompt when it appears.
4. Confirm `earq status` reports `effective_state` matching `desired_state`, `tcc: "ok"`, and your DAC's sample rate.
5. Before running your first sweep or audition, click **Arm tones for current output** in the menubar.
