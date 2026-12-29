#!/bin/bash
# Builds the Mac app in Release, signs it, packs it into build/package/SealedSeal-<version>-<build>.dmg
# and checks the result. Never starts the app. Uploads nothing unless NOTARY_PROFILE is set.
#
# Usage: scripts/package-macos.sh [--ad-hoc] [--label <text>]
#   --ad-hoc        sign without an identity; such a build is only for this Mac
#   --label <text>  pre-release label added to the file name
#
# Environment (the first two can also be set in the ignored Config/Local.xcconfig):
#   DEVELOPER_ID_IDENTITY  name (or its beginning) or SHA-1 hash of a Developer ID Application identity
#   NOTARY_PROFILE         keychain profile of notarytool; without it the app is not notarized
#
# The output never contains the name, the hash or the team of the identity.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

NAME=SealedSeal
MINIMUM_SYSTEM=26.0
OUT=build/package
DERIVED="$OUT/DerivedData"
STAGE="$OUT/stage"
APP="$STAGE/$NAME.app"
ENTITLEMENTS=Apps/SealedSeal-macOS/SealedSeal.entitlements
# Everything the signed app may have; a new entitlement must be added here on purpose.
EXPECTED_ENTITLEMENTS='{"com.apple.security.app-sandbox":true,"com.apple.security.files.user-selected.read-write":true}'

fail() { echo "error: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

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
  IDENTITY=$(find_identity "$WANTED")
  TIMESTAMP=--timestamp
fi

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

[ "$(git rev-parse --is-shallow-repository)" = false ] || fail "the build number needs the full git history"
BUILD=$(git rev-list --count HEAD)
[ -z "$(git status --porcelain)" ] || echo "warning: the working tree has changes that are not committed" >&2

make generate
rm -rf "$DERIVED/Build/Products" "$STAGE"
mkdir -p "$STAGE"
# Built unsigned and signed below, so that Xcode adds neither a debugging entitlement nor a profile.
scripts/safetest.sh xcodebuild build -quiet -project "$NAME.xcodeproj" -scheme SealedSeal-macOS \
  -configuration Release -destination "generic/platform=macOS" -derivedDataPath "$DERIVED" \
  -onlyUsePackageVersionsFromResolvedFile -jobs 3 CODE_SIGNING_ALLOWED=NO CURRENT_PROJECT_VERSION="$BUILD"
ditto --norsrc --noextattr "$DERIVED/Build/Products/Release/$NAME.app" "$APP"

# --- Sign ---

# The debug map contains absolute paths of the machine that built the app.
strip -S "$APP/Contents/MacOS/$NAME"

# The app is one executable with resources. Nested code would have to be signed first, from the inside out.
NESTED=$(find "$APP/Contents" -type f ! -path "$APP/Contents/MacOS/$NAME" -exec file {} + | grep Mach-O || true)
[ -z "$NESTED" ] || fail "the app contains nested code, which this script does not sign yet: $NESTED"

sign --options runtime --entitlements "$ENTITLEMENTS" "$APP"

# --- Disk image ---

VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
DMG="$OUT/$NAME-$VERSION-$BUILD${LABEL:+-$LABEL}.dmg"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -ov -volname "$NAME" -srcfolder "$STAGE" -format UDZO "$DMG"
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
  hdiutil detach -quiet "$MOUNT" 2>/dev/null || hdiutil detach -quiet -force "$MOUNT" 2>/dev/null || true
  rmdir "$MOUNT" 2>/dev/null || true
}
trap cleanup EXIT

hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" "$DMG"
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
[ "$ACTUAL" = "$EXPECTED_ENTITLEMENTS" ] || fail "unexpected entitlements: $ACTUAL"
ok "entitlements are only the sandbox and user-selected files, none for debugging"

[ "$(plutil -extract CFBundleVersion raw "$PLIST")" = "$BUILD" ] || fail "wrong build number"
ok "version $VERSION, build $BUILD"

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
