# Pulse: menu bar system monitor

macOS menu bar app showing CPU, memory, network, disk, battery, temperature and top apps,
with alerts. Built 2026-11-21 (Vanta Omega LLC). Code map and implementation notes: README.md.
Original HTML mockup: docs/mockup.html.

## Product rules
- **Not on the Mac App Store for now** (Jerry, 2026-11-21). The app is deliberately unsandboxed so it can
  read chip temperature (private IOHID API) and IOKit disk stats. Going to the App Store means sandboxing,
  which loses temperature and the system-process list. Re-check with Jerry before changing this.
- It's a monitor, so it must stay cheap: ~0.7% of one core idle, ~1.7% with the panel open (measured 2026-11-21, `scripts/measure.sh`). Don't add SwiftUI animations to the panel or SwiftUI rendering to the menu bar item; see README "Performance". Expensive work (process scan, the `/bin/ps`
  call) runs only while the panel is open, or while a CPU alert is building. Don't add always-on polling.
- Three menu bar styles (Mini graphs default, Numbers, Single icon), all selectable in Settings.
- Alerts never repeat more than once per 15 minutes per kind.
- Opens at login by default (first run registers `SMAppService.mainApp`); the Settings toggle is the source of truth after that.
- The "system" tag in Top apps marks processes owned by root or system accounts (macOS daemons *and*
  third-party background services like Backblaze), so don't call it "macOS".

## Build and run
- Swift Package, no Xcode project. `scripts/build-app.sh` builds `build/Pulse.app`;
  `scripts/build-app.sh --install` copies it to /Applications and relaunches. `build/` is git-ignored.
- Bundle id `com.cernvo.pulse`. `build-app.sh` ad-hoc signs (local use only); `scripts/release.sh` builds universal,
  signs with Developer ID, notarizes and publishes the GitHub release download.
- Test hooks: `open build/Pulse.app --args --open-panel` (panel stays open for screenshots) or `--open-settings`.
- Jerry's Mac has 3 displays. The menu bar panel opens on the built-in display (`screencapture -D 2`), and
  Settings centers on the main monitor (`-D 1`). Capture a single window with `screencapture -l <windowID>`.
- Prefs live in `defaults read com.cernvo.pulse`.

## Git
- Branch `main`, private remote `Jreevo/pulse`. Local builds are the source of truth;
  `.github/workflows/ci.yml` is manual-dispatch only until Jerry asks for GitHub integration.
