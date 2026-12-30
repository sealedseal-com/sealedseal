#!/bin/bash
# Builds the Mac app in Release, signs it, packs it into build/package/SealedSeal-<version>.dmg
# and checks the result. Never starts the app. Uploads nothing unless NOTARY_PROFILE is set.
#
# Usage: scripts/package-macos.sh [--ad-hoc] [--label <text>]
#   --ad-hoc        sign without an identity; such a build is only for this Mac
#   --label <text>  pre-release label added to the file name
#
# Environment (all of them can also be set in the ignored Config/Local.xcconfig):
#   DEVELOPER_ID_IDENTITY  name (or its beginning) or SHA-1 hash of a Developer ID Application identity
#   PROVISIONING_PROFILE   file with a Developer ID profile of the app; without it Touch ID is not offered in the app
#   SYNC_ENABLED           YES for a build with sync through iCloud; the profile must allow it. Never in an ad hoc build
#   NOTARY_PROFILE         keychain profile of notarytool; without it the app is not notarized
#
# The output never contains the name, the hash or the team of the identity, nor the profile or its path.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

NAME=SealedSeal
BUNDLE_ID=com.sealedseal.app
# As in Config/App.xcconfig.
CONTAINER=iCloud.com.sealedseal.app
MINIMUM_SYSTEM=26.0
OUT=build/package
DERIVED="$OUT/DerivedData"
STAGE="$OUT/stage"
APP="$STAGE/$NAME.app"
ENTITLEMENTS=Apps/SealedSeal-macOS/SealedSeal.entitlements
# Everything the signed app may have; a new entitlement must be added here on purpose.
# With a provisioning profile also the two that are added below, and with sync those in SYNC_ENTITLEMENTS.
EXPECTED_ENTITLEMENTS='{"com.apple.security.app-sandbox":true,"com.apple.security.files.user-selected.read-write":true}'
SYNC_ENTITLEMENTS=$(jq -nc --arg container "$CONTAINER" '{"com.apple.security.network.client": true,
  "com.apple.developer.icloud-container-identifiers": [$container], "com.apple.developer.icloud-services": ["CloudKit"],
  "com.apple.developer.icloud-container-environment": "Production", "com.apple.developer.aps-environment": "production"}')

fail() { echo "error: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
# Anything that fails without its own message. BASH_COMMAND is not expanded, so it does not show the identity.
# A failure in a subshell is reported by the main shell, unless it is handled there.
unexpected() { [ "$BASH_SUBSHELL" -gt 0 ] || echo "error: line $2 failed with exit code $1: $3" >&2; }
trap 'unexpected "$?" "$LINENO" "$BASH_COMMAND"' ERR

AD_HOC=no
LABEL=
while [ $# -gt 0 ]; do
  case "$1" in
    --ad-hoc) AD_HOC=yes ;;
    --label) [ $# -ge 2 ] || fail "--label needs a text"; LABEL="$2"; shift ;;
    *) fail "unknown option $1" ;;
  esac
  shift
done
[[ "$LABEL" =~ ^[A-Za-z0-9.]*$ ]] || fail "the label may contain only letters, digits and dots"

# Value of a setting: the environment first, then Config/Local.xcconfig.
setting() {
  if [ -n "${!1:-}" ]; then
    echo "${!1}"
  elif [ -f Config/Local.xcconfig ]; then
    sed -nE "s|^[[:space:]]*$1[[:space:]]*=[[:space:]]*||p" Config/Local.xcconfig |
      sed -E 's|[[:space:]]*(//.*)?$||' | tail -1
  fi
}

# Prints the hash of the chosen Developer ID identity; codesign gets the hash, because a name can be ambiguous.
find_identity() {
  local wanted="$1" matches names
  # Lines "<hash> <name>"; the same certificate in two keychains is listed twice.
  matches=$(security find-identity -v -p codesigning |
    sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) "(Developer ID Application: .*)"$/\1 \2/p' | sort -u |
    WANTED="$wanted" awk '{ name = substr($0, 42) }
      toupper(ENVIRON["WANTED"]) == $1 || index(name, ENVIRON["WANTED"]) == 1')
  [ -n "$matches" ] || fail "no valid Developer ID Application identity in the keychain matches DEVELOPER_ID_IDENTITY"
  names=$(cut -c42- <(echo "$matches") | sort -u | wc -l)
  [ "$names" -eq 1 ] || fail "DEVELOPER_ID_IDENTITY matches identities with different names; set the full name or the hash"
  [ "$(echo "$matches" | wc -l)" -eq 1 ] ||
    echo "note: several identities have this name, using the first one; set the hash to choose another" >&2
  echo "${matches:0:40}"
}

NOTARY=$(setting NOTARY_PROFILE)
if [ "$AD_HOC" = yes ]; then
  [ -z "$NOTARY" ] || fail "an ad hoc build cannot be notarized"
  IDENTITY=-
  TIMESTAMP=--timestamp=none
else
  WANTED=$(setting DEVELOPER_ID_IDENTITY)
  [ -n "$WANTED" ] || fail "no signing identity. Set DEVELOPER_ID_IDENTITY in the environment or in \
Config/Local.xcconfig, for example to \"Developer ID Application\". For a build only for this Mac use --ad-hoc."
  IDENTITY=$(find_identity "$WANTED") || exit 1
  TIMESTAMP=--timestamp
fi

# --- Provisioning profile ---

# Holds the readable profile and the entitlements with the team, both outside the repository.
PRIVATE=$(mktemp -d)
trap 'rm -rf "$PRIVATE"' EXIT
TEAM=

# Reads the entitlements of a profile. Each value may be a single one or a list, and * allows all.
profile_allows_sync() {
  jq -e --arg container "$CONTAINER" 'def allows($key; $value): [.[$key]] | flatten | any(. == $value or . == "*");
    allows("com.apple.developer.icloud-container-identifiers"; $container) and
    allows("com.apple.developer.icloud-services"; "CloudKit") and
    allows("com.apple.developer.icloud-container-environment"; "Production") and
    allows("com.apple.developer.aps-environment"; "production")' >/dev/null
}

# The Keychain accepts only an app whose identifier is confirmed by an embedded profile. A mistake here would show only
# as an app that macOS refuses to start, so everything is checked before the build.
read_profile() {
  local plist="$PRIVATE/profile.plist" index hash found=no
  [ -f "$PROFILE" ] || fail "PROVISIONING_PROFILE is not a file"
  security cms -D -i "$PROFILE" -o "$plist" 2>/dev/null || fail "the provisioning profile cannot be read"
  TEAM=$(plutil -extract TeamIdentifier.0 raw "$plist" 2>/dev/null) || fail "the provisioning profile has no team"
  [[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || fail "the provisioning profile has an unexpected team"
  [ "$(plutil -extract ProvisionsAllDevices raw "$plist" 2>/dev/null)" = true ] ||
    fail "the provisioning profile is not for distribution with a Developer ID"
  [[ "$(date -u +%Y-%m-%dT%H:%M:%SZ)" < "$(plutil -extract ExpirationDate raw "$plist")" ]] ||
    fail "the provisioning profile has expired"
  plutil -extract Entitlements json -o - "$plist" | jq -e --arg team "$TEAM" --arg app "$TEAM.$BUNDLE_ID" \
    '."com.apple.application-identifier" == $app and
      (."keychain-access-groups" // [] | any(. == $app or . == $team + ".*"))' >/dev/null ||
    fail "the provisioning profile does not allow the identifier or the Keychain group of $BUNDLE_ID"
  if [ "$SYNC" = YES ]; then
    plutil -extract Entitlements json -o - "$plist" | profile_allows_sync ||
      fail "the provisioning profile does not allow iCloud with the container of the app and push notifications; \
use a new profile or set SYNC_ENABLED=NO"
  fi
  for ((index = 0; index < $(plutil -extract DeveloperCertificates raw "$plist"); index++)); do
    hash=$(plutil -extract "DeveloperCertificates.$index" raw "$plist" | base64 -d | shasum -a 1)
    [ "$(echo "${hash:0:40}" | tr a-f A-F)" != "$IDENTITY" ] || found=yes
  done
  [ "$found" = yes ] || fail "the provisioning profile does not contain the certificate of the signing identity"
}

PROFILE=$(setting PROVISIONING_PROFILE)
SYNC=$(setting SYNC_ENABLED)
SYNC=${SYNC:-NO}
[[ "$SYNC" =~ ^(YES|NO)$ ]] || fail "SYNC_ENABLED must be YES or NO"
if [ "$AD_HOC" = yes ]; then
  PROFILE=
  SYNC=NO
elif [ -n "$PROFILE" ]; then
  read_profile
fi
[ "$SYNC" = NO ] || [ -n "$PROFILE" ] || fail "a build with sync needs PROVISIONING_PROFILE"
if [ "$SYNC" = NO ]; then
  CONTAINER=
  echo "note: without sync through iCloud"
fi
[ -n "$PROFILE" ] || echo "note: without a provisioning profile; the app will not offer Touch ID"

# codesign hangs while macOS asks for permission to use the key, hence the limit of 2 minutes, never repeated.
# Other failures are tried 3 times, because the timestamp service of Apple is sometimes unavailable.
sign() {
  local attempt status
  for attempt in 1 2 3; do
    status=0
    LIMIT_MIN=2 scripts/safetest.sh codesign --force --sign "$IDENTITY" "$TIMESTAMP" "$@" || status=$?
    [ "$status" -ne 0 ] || return 0
    [ "$status" -ne 137 ] || fail "signing was stopped; macOS is probably asking for permission to use the key"
    [ "$attempt" -eq 3 ] || sleep 5
  done
  fail "signing failed"
}

# --- Build ---

[ -z "$(git status --porcelain)" ] || echo "warning: the working tree has changes that are not committed" >&2

make generate
rm -rf "$DERIVED/Build/Products" "$STAGE"
mkdir -p "$STAGE"
# Built unsigned and signed below, so that Xcode adds neither a debugging entitlement nor a profile.
scripts/safetest.sh xcodebuild build -quiet -project "$NAME.xcodeproj" -scheme SealedSeal-macOS \
  -configuration Release -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" \
  -onlyUsePackageVersionsFromResolvedFile -jobs 3 CODE_SIGNING_ALLOWED=NO \
  CLOUD_CONTAINER="$CONTAINER"
ditto --norsrc --noextattr "$DERIVED/Build/Products/Release/$NAME.app" "$APP"

# --- Sign ---

# The debug map contains absolute paths of the machine that built the app.
strip -S "$APP/Contents/MacOS/$NAME"

# The app is one executable with resources. Nested code would have to be signed first, from the inside out.
NESTED=$(find "$APP/Contents" -type f ! -path "$APP/Contents/MacOS/$NAME" -exec file {} + | grep Mach-O || true)
[ -z "$NESTED" ] || fail "the app contains nested code, which this script does not sign yet: $NESTED"

if [ -n "$PROFILE" ]; then
  [ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" = "$BUNDLE_ID" ] || fail "wrong bundle identifier"
  cp -X "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  chmod 644 "$APP/Contents/embedded.provisionprofile"
  [ "$SYNC" = NO ] || ENTITLEMENTS=Apps/SealedSeal-macOS/SealedSealSync.entitlements
  cp "$ENTITLEMENTS" "$PRIVATE/app.entitlements"
  ENTITLEMENTS="$PRIVATE/app.entitlements"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM.$BUNDLE_ID" \
    -c "Add :keychain-access-groups array" -c "Add :keychain-access-groups:0 string $TEAM.$BUNDLE_ID" "$ENTITLEMENTS"
  EXPECTED_ENTITLEMENTS=$(jq -cS --arg app "$TEAM.$BUNDLE_ID" \
    '. + {"com.apple.application-identifier": $app, "keychain-access-groups": [$app]}' <(echo "$EXPECTED_ENTITLEMENTS"))
  if [ "$SYNC" = YES ]; then
    EXPECTED_ENTITLEMENTS=$(jq -cS --argjson sync "$SYNC_ENTITLEMENTS" '. + $sync' <(echo "$EXPECTED_ENTITLEMENTS"))
    # The container is a build setting in the file, and Xcode is not here to fill it in.
    /usr/libexec/PlistBuddy -c "Set :com.apple.developer.icloud-container-identifiers:0 $CONTAINER" \
      -c "Set :com.apple.developer.aps-environment production" \
      -c "Add :com.apple.developer.icloud-container-environment string Production" "$ENTITLEMENTS"
  fi
fi

sign --options runtime --entitlements "$ENTITLEMENTS" "$APP"

# --- Disk image ---

VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
[[ "$VERSION" =~ ^[1-9][0-9]*$ ]] || fail "the version is not a whole number: $VERSION"
DMG="$OUT/$NAME-$VERSION${LABEL:+-$LABEL}.dmg"
IMAGE="$(pwd -P)/$DMG"

# Detaches our image wherever it is attached, also when it has no mounted volume. Other images are not touched.
detach_image() {
  local devices device
  devices=$(hdiutil info -plist | plutil -convert json -o - - | jq -r --arg image "$IMAGE" \
    '.images[] | select(."image-path" == $image) | ."system-entities"[0]."dev-entry"') || return 1
  for device in $devices; do
    hdiutil detach -quiet "$device" 2>/dev/null || hdiutil detach -quiet "$@" "$device" || return 1
  done
}

# An earlier run may have left the image attached; it must not be overwritten in that state.
detach_image || fail "$DMG is attached and cannot be detached; eject it and try again"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -ov -volname "$NAME" -srcfolder "$STAGE" -format UDZO "$DMG" ||
  fail "the disk image could not be created"
[ "$AD_HOC" = yes ] || sign "$DMG"

if [ -n "$NOTARY" ]; then
  echo "Uploading to Apple for notarization"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY" --wait --timeout 30m >/dev/null ||
    fail "notarization failed; see xcrun notarytool history"
  xcrun stapler staple -q "$DMG" || fail "Apple did not notarize the app; see xcrun notarytool history"
fi

# --- Checks, on the app inside the disk image ---

MOUNT=$(mktemp -d)
cleanup() {
  detach_image -force || echo "warning: $DMG is still attached" >&2
  rmdir "$MOUNT" 2>/dev/null || true
  rm -rf "$PRIVATE"
}
trap cleanup EXIT

# Mounting right after signing sometimes fails and leaves the image attached without a volume.
mount_image() {
  local attempt message
  for attempt in 1 2 3; do
    if message=$(hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" "$DMG" 2>&1) &&
      mount | grep -F " on $(cd "$MOUNT" && pwd -P) (" >/dev/null; then
      return 0
    fi
    echo "note: mounting the disk image failed, attempt $attempt of 3: $message" >&2
    detach_image -force || fail "the disk image could not be detached after a failed mount"
    [ "$attempt" -eq 3 ] || sleep 5
  done
  fail "the disk image could not be mounted"
}

mount_image
PACKED="$MOUNT/$NAME.app"
PLIST="$PACKED/Contents/Info.plist"
[ -d "$PACKED" ] || fail "the disk image does not contain the app"
[ "$(readlink "$MOUNT/Applications")" = /Applications ] || fail "the disk image has no link to Applications"
ok "the disk image can be mounted and contains the app and a link to Applications"

codesign --verify --deep --strict "$PACKED" || fail "the signature is not valid"
ok "codesign --verify --deep --strict"

SIGNATURE=$(codesign -d --verbose=2 "$PACKED" 2>&1)
if [ "$AD_HOC" = yes ]; then
  echo "note: signed ad hoc, only for this Mac"
else
  # Requirement of Apple for Developer ID: its intermediate and leaf certificates.
  DEVELOPER_ID='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  codesign --verify -R="$DEVELOPER_ID" "$PACKED" 2>/dev/null || fail "not signed with a Developer ID"
  codesign --verify --strict -R="$DEVELOPER_ID" "$DMG" 2>/dev/null || fail "the disk image is not signed with a Developer ID"
  [[ "$SIGNATURE" == *$'\n'Timestamp=* ]] || fail "the signature has no secure timestamp"
  ok "the app and the disk image are signed with a Developer ID, with a secure timestamp"
fi

[[ "$SIGNATURE" =~ flags=0x[0-9a-f]+\([a-z,]*runtime ]] || fail "hardened runtime is not set"
ok "hardened runtime"

ACTUAL=$(codesign -d --entitlements - --xml "$PACKED" 2>/dev/null | plutil -convert json -o - - | jq -cS .)
[ "$ACTUAL" = "$EXPECTED_ENTITLEMENTS" ] || fail "unexpected entitlements: ${ACTUAL//${TEAM:-no team}/TEAM}"
ok "entitlements are only the sandbox and user-selected files${PROFILE:+, the identifier and the Keychain group}\
${CONTAINER:+, the network, iCloud and push notifications}, none for debugging"

# CloudKit ends an app that has the container without the entitlement.
[ "$(plutil -extract CloudContainer raw "$PLIST")" = "$CONTAINER" ] || fail "wrong iCloud container in Info.plist"
ok "the iCloud container in Info.plist agrees with the entitlements"

EMBEDDED="$PACKED/Contents/embedded.provisionprofile"
if [ -n "$PROFILE" ]; then
  cmp -s "$PROFILE" "$EMBEDDED" || fail "the provisioning profile is not embedded"
  [ "$(codesign -d --verbose=2 "$PACKED" 2>&1 | sed -n 's/^TeamIdentifier=//p')" = "$TEAM" ] ||
    fail "the signature and the provisioning profile have different teams"
  ok "the provisioning profile is embedded and allows the entitlements"
else
  [ ! -e "$EMBEDDED" ] || fail "unexpected provisioning profile"
fi

[ "$(plutil -extract CFBundleVersion raw "$PLIST")" = "$VERSION" ] || fail "the build number differs from the version"
ok "version $VERSION"

[ "$(plutil -extract LSMinimumSystemVersion raw "$PLIST")" = "$MINIMUM_SYSTEM" ] || fail "wrong minimum system in Info.plist"
for ARCH in $(lipo -archs "$PACKED/Contents/MacOS/$NAME"); do
  MINOS=$(vtool -arch "$ARCH" -show-build "$PACKED/Contents/MacOS/$NAME" | awk '$1 == "minos" { print $2 }')
  [ "$MINOS" = "$MINIMUM_SYSTEM" ] || fail "wrong minimum system of the $ARCH code: $MINOS"
  ok "minimum system $MINIMUM_SYSTEM, $ARCH"
done

# English is the source language: its texts are the keys, so only Czech has files.
LANGUAGES=$(plutil -extract CFBundleLocalizations json -o - "$PLIST" | jq -r 'sort | join(" ")')
[ "$LANGUAGES" = "cs en" ] || fail "wrong languages in Info.plist: $LANGUAGES"
[ "$(plutil -extract CFBundleDevelopmentRegion raw "$PLIST")" = en ] || fail "the source language is not English"
CZECH=$(find "$PACKED/Contents/Resources" -path '*/cs.lproj/*.strings' -size +0 | wc -l | tr -d ' ')
[ "$CZECH" -gt 0 ] || fail "the Czech texts are missing"
ok "languages en (source) and cs ($CZECH tables)"

if [ -n "$NOTARY" ]; then
  xcrun stapler validate -q "$DMG" || fail "the notarization ticket is missing"
  ok "notarized"
else
  echo "note: NOT notarized (NOTARY_PROFILE is not set); on another Mac Gatekeeper will refuse the first start"
fi

echo "Done: $DMG"
