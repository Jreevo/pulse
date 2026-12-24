# Pulse: menu bar system monitor

macOS menu bar app showing CPU, memory, network, disk, battery, temperature and top apps,
with alerts, plus external monitor on/off switches, fan control and usage of other computers over SSH (added 2026-12-23). Built 2026-11-21 (Vanta Omega LLC). Code map and implementation notes: README.md.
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
- **Never leave hardware stuck.** Quitting or crashing must bring monitors back and return the fans to macOS. The fan safety
  rules live in the root helper (`PulseFanCore/FanEngine.swift`), not the app; keep them there and keep the helper's API tiny.
- Fan mode resets to Automatic when Pulse quits. Fan and monitor reads happen only while the panel is open or on screen-change events.
- Other computers (Jerry, 2026-12-23: "my mac mini and any other computer on my tailscale/local network's usage"): read over SSH
  only while the panel is open, nothing installed on them. Tailscale ones show automatically, local-network ones are opt-in.
- Boat card (Jerry, 2026-12-23): boat.dev plan limits as bars, like Boat's own usage page. No list of machines or their names (Jerry
  didn't want it). Read through the `boat` command line tool only while the panel is open, and read-only. Hidden on Macs without Boat.
- The "system" tag in Top apps marks processes owned by root or system accounts (macOS daemons *and*
  third-party background services like Backblaze), so don't call it "macOS".

## Build and run
- Swift Package, no Xcode project. `scripts/build-app.sh` builds `build/Pulse.app`;
  `scripts/build-app.sh --install` copies it to /Applications and relaunches. `build/` is git-ignored.
- Bundle id `com.cernvo.pulse`. `build-app.sh` ad-hoc signs (local use only); `scripts/release.sh` builds universal,
  signs with Developer ID, notarizes and publishes the GitHub release download.
- `swift test --parallel` runs the unit tests (fan safety rules, monitor and installer logic; no hardware touched).
- Fan speeds and monitor switching need checking on real hardware; warn Jerry first, since screens go dark and fans get loud.
- Test hooks: `open build/Pulse.app --args --open-panel` (panel stays open for screenshots) or `--open-settings`.
- Jerry's Mac has 3 displays. The menu bar panel opens on the built-in display (`screencapture -D 2`), and
  Settings centers on the main monitor (`-D 1`). Capture a single window with `screencapture -l <windowID>`.
- Prefs live in `defaults read com.cernvo.pulse`.

## Git
- Branch `main`, private remote `Jreevo/pulse`. Local builds are the source of truth;
  `.github/workflows/ci.yml` is manual-dispatch only until Jerry asks for GitHub integration.
