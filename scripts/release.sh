#!/bin/bash
# Builds a universal Pulse.app, signs it with Developer ID, notarizes and staples it, and zips it
# for a GitHub release. Usage: scripts/release.sh [--publish]
#   --publish  also creates the GitHub release v<version> (from CFBundleShortVersionString) with the zip.
# Needs a "Developer ID Application" identity in the keychain (override with SIGN_IDENTITY) and notary
# credentials: NOTARY_PROFILE (a `xcrun notarytool store-credentials` profile), or an App Store
# Connect API key in NOTARY_KEY (path to the .p8), NOTARY_KEY_ID and NOTARY_ISSUER.
set -euo pipefail
cd "$(dirname "$0")/.."

export SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
UNIVERSAL=1 scripts/build-app.sh
APP=build/Pulse.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP=build/Pulse.zip   # one stable name, so releases/latest/download/Pulse.zip always works

if [ -n "${NOTARY_PROFILE:-}" ]; then
  AUTH=(--keychain-profile "$NOTARY_PROFILE")
else
  AUTH=(--key "${NOTARY_KEY:?set NOTARY_PROFILE or NOTARY_KEY}" --key-id "${NOTARY_KEY_ID:?}" --issuer "${NOTARY_ISSUER:?}")
fi

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "Notarizing $ZIP (usually a few minutes)..."
xcrun notarytool submit "$ZIP" "${AUTH[@]}" --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"   # re-zip so the download carries the stapled ticket
spctl --assess --type execute --verbose=2 "$APP"
echo "Ready: $ZIP"

if [ "${1:-}" = "--publish" ]; then
  gh release create "v$VERSION" "$ZIP" --title "Pulse $VERSION" \
    --notes "Signed and notarized universal build (Apple silicon and Intel). Requires macOS 14 or later. Unzip, move Pulse.app to Applications, and open it."
fi
