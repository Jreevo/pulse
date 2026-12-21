#!/bin/bash
# Builds a universal Pulse.app, signs it with Developer ID, notarizes and staples it, and zips it
# for a GitHub release. Usage: scripts/release.sh [--publish]
#   --publish  also creates the GitHub release v<version> (from CFBundleShortVersionString) with the zip.
# Signs with SIGN_KEY (PEM private key) and SIGN_CERT (the .cer from Apple) through a throwaway keychain,
# so no keychain password is ever needed. Without them, uses a "Developer ID Application" identity from
# your keychains (override with SIGN_IDENTITY).
# Also needs notary credentials: NOTARY_PROFILE (a `xcrun notarytool store-credentials` profile), or an
# App Store Connect API key in NOTARY_KEY (path to the .p8), NOTARY_KEY_ID and NOTARY_ISSUER.
set -euo pipefail
cd "$(dirname "$0")/.."

export SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"

if [ -n "${SIGN_KEY:-}" ]; then
  : "${SIGN_CERT:?set SIGN_CERT along with SIGN_KEY}"
  SIGN_TMP=$(mktemp -d)   # mode 700
  export SIGN_KEYCHAIN="$SIGN_TMP/sign.keychain-db"
  trap 'security delete-keychain "$SIGN_KEYCHAIN" 2>/dev/null || true; rm -rf "$SIGN_TMP"' EXIT
  PASS=$(openssl rand -hex 24)
  /usr/bin/openssl x509 -inform DER -in "$SIGN_CERT" -out "$SIGN_TMP/cert.pem"
  /usr/bin/openssl pkcs12 -export -inkey "$SIGN_KEY" -in "$SIGN_TMP/cert.pem" -out "$SIGN_TMP/id.p12" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -passout "pass:$PASS"
  security create-keychain -p "$PASS" "$SIGN_KEYCHAIN"
  security set-keychain-settings "$SIGN_KEYCHAIN"   # no auto-lock during the build
  security unlock-keychain -p "$PASS" "$SIGN_KEYCHAIN"
  security import "$SIGN_TMP/id.p12" -k "$SIGN_KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASS" "$SIGN_KEYCHAIN" >/dev/null 2>&1
fi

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
