# open_health — iOS app · Goal

A native iOS client to the same local Rust core as the web dashboard. Same data,
same numbers — a **calm, instrument-grade** reading of your ring, with a quiet
data-science aesthetic. Everything runs locally; the only thing that
leaves the phone is the optional encrypted backup to your own server.

## Design language: Tracen

Plain Liquid Glass, with letter grades as the one signature. The app is named after a
training academy, and the grades are the only nod to it: no game art, no mascots.

- **Sky** a soft gradient behind every screen, light from sunrise to sunset and dark
  after (`Sky.swift`). It carries no drawings.
- **Glass is for controls**: the tab bar, buttons and toolbars use the native iOS 26
  styles. Content sits on translucent panels (`obsCard`), not glass.
- **Grades** S, A, B and C in gold, green, blue and gray. The letter is large, the number
  is always beside it.
- **Color is semantic.** Grades, sleep stages, the four vitals, and orange or red for a
  real problem. Everything else is ink.
- **Type** the system face throughout, with lined-up digits for readings.
- Respects Reduce Motion and VoiceOver.

## Feature parity with the web dashboard

Renders the **same `build_summary()` JSON** — the shared contract. Screens map to
the existing panels:

1. **Today** — Readiness, the one-line digest, the five stats, last night, vitals
   (HRV, resting HR, skin temperature, SpO₂) and the day's movement.
2. **Sleep** — hypnogram, TST, efficiency,
   timing/regularity, stage breakdown, sleep debt.
3. **Cardiovascular** — resting HR & HRV trends with baseline bands; VO₂max estimate.
4. **Blood Oxygen** — nightly SpO₂ % (Oura R→% calibration) + distribution.
5. **Activity** — movement across the day, recorded workouts, steps / calories, daily.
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
Feature-parity with the web dashboard (minus its model features), the Tracen look applied throughout,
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
