#!/bin/bash
# Generates the Xcode project and builds the app. It never starts or installs the app and starts no simulator.
#   build.sh                   unsigned, changes nothing outside this folder
#   build.sh signed <iphone>   signed with the account in Xcode; CHANGES THE DEVELOPER ACCOUNT, see
#                              docs/spikes/share-extension.md; <iphone> is the name or the UDID of the iPhone.
#                              The team is TEAM from the environment or that of the "Apple Development" certificate.
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$(dirname "$0")"

if [ $# -eq 0 ]; then
  derived=.build
  destination="generic/platform=iOS"
  options=(CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM=)
elif [ $# -eq 2 ] && [ "$1" = signed ] && [ -n "$2" ]; then
  derived=.build/signed
  if [[ "$2" =~ ^[0-9A-Fa-f-]{24,}$ ]]; then destination="platform=iOS,id=$2"; else destination="platform=iOS,name=$2"; fi
  team=${TEAM:-$(security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject -nameopt multiline |
    awk '/organizationalUnitName/ {print $3}')}
  [ -n "$team" ] || { echo "No team: set TEAM or create an Apple Development certificate in Xcode" >&2; exit 1; }
  options=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team")
else
  echo "usage: build.sh [signed <iphone>]" >&2
  exit 2
fi

xcodegen generate --quiet
../../scripts/safetest.sh xcodebuild build -quiet -jobs 3 \
  -project ShareSpike.xcodeproj -scheme ShareSpike -configuration Release -destination "$destination" \
  -derivedDataPath "$derived" "${options[@]}"
echo "App: $PWD/$derived/Build/Products/Release-iphoneos/ShareSpike.app"
