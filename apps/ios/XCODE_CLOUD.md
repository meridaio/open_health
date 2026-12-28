# Xcode Cloud → auto TestFlight on merge

> Alternative to the Mac-free GitHub Actions pipeline in `.github/workflows/testflight.yml`
> (see `TESTFLIGHT.md`). Both archive the same `project.yml` target; use
> GitHub Actions if you would rather manage one App Store Connect API key than an Xcode
> Cloud workflow.

A clean Xcode Cloud checkout has **none** of the gitignored build inputs
(`OuraCore.xcframework`, `OuraApp.xcodeproj`), so `ci_scripts/ci_post_clone.sh` rebuilds the
Rust xcframework and generates the project from `project.yml`. The app **syncs from a real
ring over BLE**.

## One-time setup (your Apple account)

1. In **App Store Connect → your app → Xcode Cloud** (or Xcode → Product → Xcode Cloud),
   create a workflow.
2. Source: this repo, **start condition = push to `main`** (or the PR branch).
3. Environment: latest Xcode. Xcode Cloud auto-runs `ci_scripts/ci_post_clone.sh`.
4. Action: **Archive** the `OuraApp` scheme → **Post-action: TestFlight (Internal)**.
5. Signing is automatic (Xcode Cloud manages it); the bundle id is `md.thomas.openoura`.

That's it — each merge to `main` produces a TestFlight build.
