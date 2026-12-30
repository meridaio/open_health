# Shipping OuraApp to TestFlight

The simulator dev harness (`OuraApp/build_run.sh`) is for quick local runs. TestFlight
needs a **signed device archive**. Everything below the signing step is scaffolded;
signing requires *your* Apple Developer account.

To have Apple build it for you instead, see `XCODE_CLOUD.md`.

## One-time
- **Apple Developer Program** membership ($99/yr).
- Register the App ID **`md.thomas.openoura`** and create the app in App Store Connect.
- Install xcodegen: `brew install xcodegen`.

## Build & upload (with a Mac)
Current upload version is configured as **0.1.3 (43)** in
`OuraApp/project.yml`.

```bash
# 1. shared Rust core → both device + simulator slices
./apps/ios/build-xcframework.sh

# 2. generate the Xcode project from project.yml
cd apps/ios/OuraApp && xcodegen generate

# 3. open it, set your Team under Signing & Capabilities (or DEVELOPMENT_TEAM in project.yml)
open OuraApp.xcodeproj
#    then: Product → Archive → Distribute App → TestFlight & App Store
```
Or headless once a Team is set:
```bash
xcodebuild -project OuraApp.xcodeproj -scheme OuraApp -sdk iphoneos \
  -configuration Release archive -archivePath build/OuraApp.xcarchive
xcodebuild -exportArchive -archivePath build/OuraApp.xcarchive \
  -exportOptionsPlist ExportOptions.plist -exportPath build/export   # then upload with `xcrun altool`/Transporter
```

## Reproducing a phone's analysis on a computer

In the app: Sync → Help & diagnostics → **Export raw ring data**, then AirDrop/save the
`oura-ring-<date>.db` file. It is a self-contained SQLite copy of the phone's store (no auth
key). On the desktop it is a normal `--db` input:

```bash
./target/debug/oura --db ~/Downloads/oura-ring-20260911-0930.db dashboard --port 8099 --tz-offset 2
curl -s localhost:8099/api/summary | python3 -c 'import json,sys; s=json.load(sys.stdin); print(json.dumps(s["clock"], indent=1)); [print(n["ymd"], n["wake_ymd"], n["start"], n["end"], n["clock_source"]) for n in s["nights"][:5]]'
```

The `clock` block (per-boot ds range, sync window, anchors) and each night's `clock_source`
say whether a misdated night is a clock-anchoring problem or an analysis problem.

## Already handled
- App icon (`Assets.xcassets/AppIcon.appiconset`, 1024²).
- `Info.plist`: Bluetooth usage strings; `ITSAppUsesNonExemptEncryption=false` (AES ring
  auth is exempt); simulator platform pin removed so a device archive is valid.
- Device (`ios-arm64`) **and** simulator slices in `OuraCore.xcframework`.
- Both sim and device Release builds verified to compile + link.

## Still on you
- **Signing**: Team ID + a distribution provisioning profile (only you can do this).
- **Version bumps**: `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `project.yml`
  before each upload.
- **Data**: the archived app never contains `oura.db`; it syncs from your ring. Only the
  simulator script `build_run.sh` copies a local `oura.db` into the app.
