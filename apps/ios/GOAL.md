# open_health — iOS app · Goal

A native iOS client to the same local Rust core as the web dashboard. Same data,
same numbers — a **calm, instrument-grade** reading of your ring, with a quiet
data-science aesthetic. Everything runs locally; the only thing that
leaves the phone is the optional encrypted backup to your own server.

## Design language — thomas.md Quiet Ink

Same paper and ink as [thomas.md](https://thomas.md). A personal health readout
on warm paper, not a teal glass dashboard.

- **Paper** `#fbfaf6` light · `#131110` dark. Hierarchy from hairlines and weight,
  not glass or aurora.
- **Ink** headings `#26231e` / `#efebe2` · body `#57534b` / `#cfc9bf` · muted
  `#6e695f` / `#a8a195` · links `#2e2b26` / `#e3ddd2` · rules `#e7e3da` / `#2c2925`.
- **Color is semantic.** Charts and numbers sit in warm ink/gray. Green only
  when something is genuinely good, orange/red only when there is a problem.
  Sleep stages are the exception: deep / light / REM / wake keep distinct hues.
- **Type** New York (system serif) for titles, SF Pro for UI, **SF Mono** for
  every number, axis and tag.
- **Surfaces** paper + 1px rules, 10pt radius. No ultraThinMaterial, no teal.
- Auto light/dark from the system. Respects Reduce Motion / Dynamic Type.

### Signature element — "Night Orbit"
One reusable radial view: concentric **dashed baseline rings**, a **growing trace**
for the selected signal across the night, ringed **event nodes**, a faint sweep
hand. Powers the hero on Today, the hypnogram on Sleep, and the actogram on
Activity — one visual idea, three uses.

## Feature parity with the web dashboard

Renders the **same `build_summary()` JSON** — the shared contract. Screens map to
the existing panels:

1. **Today / Digest** — the one-line digest; Night Orbit hero; vitals as orbiting
   nodes (HRV, resting HR, skin-temp Δ, SpO₂) each against its baseline ring.
2. **Sleep** — hypnogram (Night Orbit or refined stage band), TST, efficiency,
   timing/regularity, stage breakdown, sleep debt.
3. **Cardiovascular** — resting HR & HRV trends with baseline bands; VO₂max estimate.
4. **Blood Oxygen** — nightly SpO₂ % (Oura R→% calibration) + distribution.
5. **Activity** — actogram (polar), recorded workouts, steps / calories, daily.
6. **Device & Data Health** — battery, sync freshness, streams, event counts.

**Actions:** Sync over BLE (pull-to-refresh + header control) · Profile editor
(age/sex/height/weight/ring size) · feature toggles · ring-key entry.

## Architecture

- **SwiftUI** app under `apps/ios/`. Charts hand-drawn in Canvas/Swift Charts —
  no third-party UI deps (keeps the look bespoke and offline).
- **Shared Rust core** via `oura-core` (UniFFI `.xcframework`):
  `oura-protocol` · `oura-analysis` · `oura-store` · `oura-link` reused as-is;
  `build_summary()` is the single source of truth shared with the web client.
- **BLE**: CoreBluetooth implements the `oura-link::Transport` trait (native
  permissions/background); auth + sync logic stays in Rust.
- **No ML models**: the app shows what the shared core computes from the ring's data.
  Features that need Oura's models are web-only; see `docs/clients.md`.

## Done = 
Feature-parity with the web dashboard (minus its model features), the Quiet Ink look applied throughout,
running fully on the phone on a real ring's data, sharing the Rust core so a web
change in `build_summary()` flows to iOS with no re-implementation.

## Non-goals (v1)
Cloud sync · accounts · live realtime (`viz`/`game`) — all later. v1 is the offline
dashboard, done beautifully. Android is a non-goal.

## Status

Built: the shared summary through `oura-core`, native BLE pairing and sync, the overview,
sleep, activity and heart-rate reports, workout recording, Apple Health import/export, and
home-server backup. Remaining differences from the web are listed under "Known gaps" in
`docs/clients.md`.

Build: `OuraApp/build_run.sh` (simulator) · [PERSONAL_BUILD.md](PERSONAL_BUILD.md) (your own
iPhone) · [TESTFLIGHT.md](TESTFLIGHT.md).
