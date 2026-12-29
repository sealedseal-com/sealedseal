#!/bin/bash
# Generates the Xcode project and builds both targets unsigned. It never starts the app or a simulator.
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$(dirname "$0")"

xcodegen generate --quiet

build() {
  echo "== $1"
  ../../scripts/safetest.sh xcodebuild build -quiet -jobs 3 \
    -project SharingDetection.xcodeproj -scheme "$1" -destination "$2" \
    -derivedDataPath build CODE_SIGNING_ALLOWED=NO
  echo "== $1: built"
}

build SharingDetection-macOS "generic/platform=macOS"
build SharingDetection-iOS "generic/platform=iOS"
