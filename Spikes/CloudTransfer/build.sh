#!/bin/bash
# Generates the Xcode project and builds both targets. It never starts or installs the app and starts no simulator.
#   build.sh                          unsigned, changes nothing outside this folder
#   build.sh signed <team> <iphone>   signed with the account in Xcode; CHANGES THE DEVELOPER ACCOUNT, see
#                                     docs/spikes/cloud-transfer.md; <iphone> is the name or the UDID of the iPhone
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$(dirname "$0")"

if [ $# -eq 0 ]; then
  derived=.build
  mac="generic/platform=macOS"
  iphone="generic/platform=iOS"
  # Without a team the app knows that it must not touch CloudKit.
  options=(CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM=)
elif [ $# -eq 3 ] && [ "$1" = signed ] && [ -n "$2" ] && [ -n "$3" ]; then
  derived=.build/signed
  mac="platform=macOS"
  if [[ "$3" =~ ^[0-9A-Fa-f-]{24,}$ ]]; then iphone="platform=iOS,id=$3"; else iphone="platform=iOS,name=$3"; fi
  options=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$2")
else
  echo "usage: build.sh [signed <team> <iphone>]" >&2
  exit 2
fi

xcodegen generate --quiet

build() {
  echo "== $1"
  ../../scripts/safetest.sh xcodebuild build -quiet -jobs 3 \
    -project CloudTransfer.xcodeproj -scheme "$1" -destination "$2" \
    -derivedDataPath "$derived" "${options[@]}"
  echo "== $1: built"
}

build CloudTransfer-macOS "$mac"
build CloudTransfer-iOS "$iphone"
echo "Mac:    $PWD/$derived/Build/Products/Release/CloudTransfer.app"
echo "iPhone: $PWD/$derived/Build/Products/Release-iphoneos/CloudTransfer.app"
