#!/bin/bash
# Generate OuraApp.xcodeproj from project-personal.yml with safe defaults for
# PERSONAL_BUNDLE_ID and PERSONAL_TEAM_ID (XcodeGen supports `${VAR}` but not
# bash `${VAR:-default}` syntax).
set -euo pipefail
cd "$(dirname "$0")"

export PERSONAL_BUNDLE_ID="${PERSONAL_BUNDLE_ID:-dev.meridaio.openoura}"
export PERSONAL_TEAM_ID="${PERSONAL_TEAM_ID:-}"

echo "==> Generating OuraApp.xcodeproj"
echo "    Bundle ID : $PERSONAL_BUNDLE_ID"
echo "    Team ID   : ${PERSONAL_TEAM_ID:-(empty — set in Xcode Signing & Capabilities for device builds)}"

xcodegen generate --spec project-personal.yml
