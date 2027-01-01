# Open Health — Tracen iOS app, local web dashboard, CLI, and backup server.
# Run `just` to list available recipes.
#
# Local overrides (PERSONAL_TEAM_ID, PERSONAL_BUNDLE_ID, IOS_SIMULATOR,
# OURA_DB_FILE, OURA_KEY_FILE, OURA_PYTHON) can be exported in your shell,
# passed via `just VAR=value <recipe>`, or placed in a gitignored `.env` file.

set dotenv-load
set positional-arguments
set shell := ["bash", "-eo", "pipefail", "-c"]

export PERSONAL_BUNDLE_ID := env("PERSONAL_BUNDLE_ID", "io.merida.openoura")
export PERSONAL_TEAM_ID := env("PERSONAL_TEAM_ID", "")
export IOS_SIMULATOR := env("IOS_SIMULATOR", "")

# List available recipes
default:
    @just --list --unsorted

# ── iOS (Tracen) ──────────────────────────────────────────────────────────

# Build OuraCore.xcframework (device + sim) and regenerate UniFFI Swift bindings
[macos]
ios-xcframework:
    bash apps/ios/build-xcframework.sh

# Generate personal OuraApp.xcodeproj (uses PERSONAL_TEAM_ID / PERSONAL_BUNDLE_ID)
[macos]
ios-gen-personal:
    bash apps/ios/OuraApp/generate-personal.sh

# Generate standard OuraApp.xcodeproj from project.yml
[macos]
ios-gen:
    cd apps/ios/OuraApp && xcodegen generate

# Build OuraCore.xcframework + generate personal OuraApp.xcodeproj
[macos]
ios-personal: ios-xcframework ios-gen-personal

# Build OuraCore.xcframework + generate standard OuraApp.xcodeproj (CI / TestFlight)
[macos]
ios-setup: ios-xcframework ios-gen

# Open the generated OuraApp.xcodeproj in Xcode
[macos]
ios-open:
    @test -d apps/ios/OuraApp/OuraApp.xcodeproj || { echo "OuraApp.xcodeproj not found — run 'just ios-personal' or 'just ios-gen' first." >&2; exit 1; }
    open apps/ios/OuraApp/OuraApp.xcodeproj

# Build and launch OuraApp on an iOS Simulator with local oura.db (optional device name)
[macos]
ios-sim *args:
    bash apps/ios/OuraApp/build_run.sh "$@"

# Run OuraApp unit tests on an iOS Simulator (extra args forwarded to xcodebuild)
[macos]
ios-test *args:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -d apps/ios/OuraCore.xcframework ]; then
        echo "OuraCore.xcframework not found — run 'just ios-xcframework' first." >&2
        exit 1
    fi
    if [ ! -d apps/ios/OuraApp/OuraApp.xcodeproj ]; then
        echo "==> OuraApp.xcodeproj missing; generating from project.yml"
        (cd apps/ios/OuraApp && xcodegen generate)
    fi
    if [ -n "${IOS_SIMULATOR:-}" ]; then
        if [[ "$IOS_SIMULATOR" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
            DEST="platform=iOS Simulator,id=$IOS_SIMULATOR"
        else
            DEST="platform=iOS Simulator,name=$IOS_SIMULATOR"
        fi
    else
        SIM_UDID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; devs=[v for k,vs in json.load(sys.stdin)["devices"].items() if "iOS" in k for v in vs if "iPhone" in v["name"]]; booted=[v for v in devs if v.get("state")=="Booted"]; pick=booted or devs; sys.exit("No available iPhone Simulator found") if not pick else print(pick[0]["udid"])')"
        DEST="platform=iOS Simulator,id=$SIM_UDID"
    fi
    echo "==> xcodebuild test ($DEST)"
    cd apps/ios/OuraApp
    xcodebuild test \
        -project OuraApp.xcodeproj \
        -scheme OuraApp \
        -destination "$DEST" \
        CODE_SIGNING_ALLOWED=NO \
        ${1+"$@"}

# ── Web dashboard, CLI & server ───────────────────────────────────────────

# Run the local web dashboard (release build; extra args forwarded to `oura dashboard`)
dashboard *args:
    cargo run --release -p oura-cli -- dashboard "$@"

# Run the local web dashboard in debug mode (faster Rust rebuilds while iterating)
dashboard-dev *args:
    cargo run -p oura-cli -- dashboard "$@"

# Sync ring events into oura.db (extra args forwarded to `oura sync`)
sync *args:
    cargo run --release -p oura-cli -- sync "$@"

# Run any `oura` CLI subcommand (release build)
oura *args:
    cargo run --release -p oura-cli -- "$@"

# Build release `oura` CLI binary
build:
    cargo build --release -p oura-cli

# Build release `oura-backup-server` binary
build-backup-server:
    cargo build --release -p oura-backup-server

# Build portable Linux AppImage
[linux]
appimage:
    bash packaging/appimage/build_appimage.sh

# ── Tests & checks ────────────────────────────────────────────────────────

# Run all cross-platform regression tests (Rust + CLI + Python + Web)
test: test-rust test-cli test-py test-web

# Run Rust workspace tests (extra args forwarded to cargo test)
test-rust *args:
    cargo test --workspace "$@"

# Run CLI configuration smoke tests (builds debug oura-cli first)
test-cli:
    cargo build -p oura-cli
    python3 tools/test_cli_config.py

# Run Python tests in tools/ (runs numpy/torch suites when available)
test-py:
    #!/usr/bin/env bash
    set -euo pipefail
    PY="${OURA_PYTHON:-}"
    if [ -z "$PY" ]; then
        if [ -x .venv/bin/python ]; then
            PY=".venv/bin/python"
        elif [ -x ../open_oura/.venv/bin/python ]; then
            PY="../open_oura/.venv/bin/python"
        else
            PY="python3"
        fi
    fi
    echo "==> Python tests ($PY)"
    "$PY" -m unittest discover -s tools -p 'test_epoch_time.py'
    "$PY" -m unittest discover -s tools -p 'test_token_sniff.py'
    "$PY" -m unittest discover -s tools -p 'test_activity_features.py'
    if "$PY" -c "import numpy" 2>/dev/null; then
        "$PY" -m unittest discover -s tools -p 'test_nssa_inputs.py'
        "$PY" -m unittest discover -s tools -p 'test_run_spo2.py'
        "$PY" -m unittest discover -s tools -p 'test_score_tools.py'
    else
        echo "note: skipping numpy tests (test_nssa_inputs, test_run_spo2, test_score_tools) — numpy not installed in $PY"
    fi
    if "$PY" -c "import numpy, torch" 2>/dev/null; then
        "$PY" -m unittest discover -s tools -p 'test_nssa_ops.py'
    else
        echo "note: skipping torch tests (test_nssa_ops) — torch not installed in $PY"
    fi

# Run web dashboard JS regression tests (caches jsdom@26 in $TMPDIR/oura-dom-check)
test-web:
    #!/usr/bin/env bash
    set -euo pipefail
    node tools/test_sleep_charts.cjs
    node tools/test_extract_key_file.cjs
    JSDOM_DIR="${TMPDIR:-/tmp}"
    JSDOM_DIR="${JSDOM_DIR%/}/oura-dom-check"
    if NODE_PATH="${NODE_PATH:+$NODE_PATH:}$JSDOM_DIR/node_modules" node -e "require('jsdom')" 2>/dev/null; then
        NODE_PATH="${NODE_PATH:+$NODE_PATH:}$JSDOM_DIR/node_modules" node tools/test_day_view.cjs
    elif command -v npm >/dev/null 2>&1; then
        echo "==> installing jsdom@26 into $JSDOM_DIR"
        npm install --prefix "$JSDOM_DIR" jsdom@26 --no-audit --no-fund
        NODE_PATH="$JSDOM_DIR/node_modules" node tools/test_day_view.cjs
    else
        echo "jsdom not found and npm is unavailable; cannot run tools/test_day_view.cjs" >&2
        exit 1
    fi

# Fast compile check across all Rust crates and targets
check:
    cargo check --workspace --all-targets

# Run clippy across all Rust crates and targets
clippy:
    cargo clippy --workspace --all-targets

# Format all Rust crates
fmt:
    cargo fmt --all

# ── Cleanup ───────────────────────────────────────────────────────────────

# Remove gitignored iOS build artifacts (keeps committed generated bindings and oura.db)
clean-ios:
    rm -rf \
        apps/ios/OuraApp/OuraApp.xcodeproj \
        apps/ios/OuraCore.xcframework \
        apps/ios/OuraApp/build \
        apps/ios/build \
        apps/ios/DerivedData

# Remove Rust target/ and gitignored iOS build artifacts
clean: clean-ios
    cargo clean
