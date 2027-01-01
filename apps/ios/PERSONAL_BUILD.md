# Personal iOS Build (Paid Apple Developer Account)

This guide builds the **zero-cloud** iOS app from this fork onto your iPhone using Xcode and your paid Apple Developer account (1-year signing profile, nothing uploaded to App Store or TestFlight).

## Prerequisites (macOS)

- Xcode 26+ (iOS 26 SDK, for the Liquid Glass buttons; the app still runs on iOS 17+) signed into your Apple Developer account
- Rust (`rustup`) with iOS targets (`aarch64-apple-ios`, `aarch64-apple-ios-sim`)
- `xcodegen` (`brew install xcodegen`)

## Quick start with `just`

Optionally set `PERSONAL_TEAM_ID` and `PERSONAL_BUNDLE_ID` in a gitignored `.env` at the repo root (or pass them inline as `PERSONAL_TEAM_ID=YOUR_10_CHAR_TEAM_ID just ios-personal`):

```bash
just ios-personal ios-open   # build OuraCore.xcframework, generate OuraApp.xcodeproj, open in Xcode
just ios-test                # run unit tests on an iOS Simulator
```

## 1. Build the Rust `OuraCore.xcframework`

From the repository root on your Mac:

```bash
cd apps/ios
./build-xcframework.sh
```

This regenerates UniFFI bindings and produces `apps/ios/OuraCore.xcframework` for both physical iPhone (`arm64`) and Simulator (`arm64-sim`).

## 2. Generate the Personal Xcode Project

```bash
cd apps/ios/OuraApp
PERSONAL_TEAM_ID=YOUR_10_CHAR_TEAM_ID \
PERSONAL_BUNDLE_ID=dev.yourname.openoura \
  ./generate-personal.sh
```

*(Find your Team ID in Xcode → Settings → Accounts → Manage Certificates, or developer.apple.com → Membership. `generate-personal.sh` supplies safe defaults because XcodeGen supports `${VAR}` but not bash `${VAR:-default}` syntax.)*

`project-personal.yml` includes the main `project.yml` and only changes the bundle ID, team and version.

## 3. Run Unit Tests (Simulator)

```bash
xcodebuild test \
  -project OuraApp.xcodeproj \
  -scheme OuraApp \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

## 4. Install onto Your iPhone

1. `open OuraApp.xcodeproj`
2. Connect your iPhone (USB or Wi-Fi pairing in Xcode Devices) and select it as the run destination.
3. Press **Run (`⌘R`)**.

## 5. One-Time Gen 4 Ring Cutover

1. **Before resetting:** export any historical data you want from the official Oura app, and turn Bluetooth off on any other device still running the official Oura app.
2. **Factory-reset your Gen 4 ring** via the charger dock flip ritual (or via Oura app → Settings → Factory reset, then **close** the official Oura app without re-pairing).
3. Open **Tracen** on your iPhone → tap the **Ring** tab → **Pair a factory-reset ring**.
   - Gen 4 accepts `SetAuthKey` on the **very first connection** after a factory reset; `RingSync` mints a 16-byte key, installs it, and saves it in your iOS Keychain.
   - Immediately back up your ring key under **Ring → Home server backup → Back up key** (passphrase-encrypted on-device).

## 6. Connect Your FreeBSD Home Backup Server

See [`deploy/freebsd/README.md`](../../deploy/freebsd/README.md) to set up `oura-backup-server` on your FreeBSD box, then paste the `ourabackup://v1?...` pairing URI into **Ring → Home server backup**.
