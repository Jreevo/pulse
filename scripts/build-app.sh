#!/bin/bash
# Builds Pulse.app into ./build. Usage: scripts/build-app.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."

# UNIVERSAL=1 builds for Apple silicon and Intel (release downloads do this).
ARCH_FLAGS=()
if [ "${UNIVERSAL:-0}" = 1 ]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
APP=build/Pulse.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"
cp "$BIN/Pulse" "$APP/Contents/MacOS/Pulse"
# Root helper for fan control; Pulse copies it into /Library when fan control is first used.
mkdir -p "$APP/Contents/Helpers"
cp "$BIN/PulseFanHelper" "$APP/Contents/Helpers/PulseFanHelper"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature by default: fine for running on this Mac. SIGN_IDENTITY="Developer ID Application"
# signs for distribution (scripts/release.sh sets it and then notarizes). SIGN_KEYCHAIN limits the
# identity lookup to one keychain.
IDENTITY="${SIGN_IDENTITY:--}"
sign() {
  if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - "$@"
  else
    codesign --force --options runtime --timestamp ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} \
      --sign "$IDENTITY" "$@"
  fi
}
sign --identifier com.cernvo.pulse.fanhelper "$APP/Contents/Helpers/PulseFanHelper"
# Pulse only installs a helper that matches this.
/usr/libexec/PlistBuddy -c "Add :PulseFanHelperSHA256 string $(shasum -a 256 "$APP/Contents/Helpers/PulseFanHelper" | cut -d ' ' -f 1)" \
  "$APP/Contents/Info.plist"
sign "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  # Only this account's installed copy, not another user's or a test build.
  running() { pgrep -U "$(id -u)" -f '^/Applications/Pulse.app/Contents/MacOS/Pulse'; }
  pkill -U "$(id -u)" -f '^/Applications/Pulse.app/Contents/MacOS/Pulse' || true
  # Quitting takes a few seconds if Pulse has to turn monitors back on first.
  for _ in $(seq 60); do running >/dev/null || break; sleep 0.5; done
  if running >/dev/null; then echo "Pulse is still quitting; not replacing it. Try again." >&2; exit 1; fi
  rm -rf /Applications/Pulse.app
  cp -R "$APP" /Applications/Pulse.app
  open /Applications/Pulse.app
  echo "Installed to /Applications/Pulse.app"
fi
