# open_health — repo guide for agents

Local-first health apps (native iOS app + web dashboard) for the Oura ring, built on
[open_oura](https://github.com/Th0rgal/open_oura), which owns the BLE protocol, sync,
decoders and ported algorithms (pulled in as git dependencies). This repo holds the
shared summary brain, the two clients, blood/DNA analysis, and the web dashboard's
optional Python ML model runners (sleep / CVA / activity / illness). For reverse-engineering
details, see open_oura's `docs/`.

## ⚠️ Two clients render the same data — keep them in sync

There are **two user-facing apps** and a change usually belongs in **both**:

- **Web dashboard** — `dashboard/web/` (vanilla JS) served by `crates/oura-cli/src/dashboard.rs`.
- **Native iOS app** — `apps/ios/OuraApp/` (SwiftUI) on `crates/oura-core` (UniFFI).

Both render the JSON from the **single shared brain `crates/oura-summary`
(`build_summary`)**. There is no Android app — don't add one or mirror changes for it.

Before you finish a feature, check it against **`docs/clients.md`** (the
feature ↔ feature map) and apply it where it belongs:

- **New computed metric/field** → add once in `oura-summary`; render in **`app.js` and
  `OuraApp.swift`**.
- **New visualization/UI** → do it in **both**.
- **New model** → web only: wire a `tools/run_*_model.py` into `PythonRunner`. The iOS app
  has no model runtime by design; don't add one. (Our own sleep stager, `crates/oura-sleep`, is
  plain Rust inside `oura-summary`, so both clients get it without one.)

Some logic is deliberately duplicated (sleep metrics, autonomic-by-stage, day pairing,
the ring-clock epoch mapping). `docs/clients.md` lists every such pair.

If you intentionally do only one client, say so and note it in the "Known gaps" section of
`docs/clients.md`.

## Building / running

- Task runner: run `just` to list recipes (common ones: `just ios-personal`, `just ios-test`,
  `just dashboard`, `just test`).
- Web dashboard: `oura dashboard` (see `dashboard/README.md`).
- iOS (simulator): `apps/ios/OuraApp/build_run.sh`. Your own iPhone:
  `apps/ios/PERSONAL_BUILD.md`. TestFlight: `apps/ios/TESTFLIGHT.md`.
- `apps/ios/OuraApp/project.yml` is the only list of what goes into the app, and it picks
  Swift files up by pattern. Rerun `xcodegen generate` after adding one.
- Models, `oura.db`, and auth keys are gitignored — never commit them.
