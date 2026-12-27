# Pulse

A macOS menu bar system monitor: CPU, memory, network, disk, battery, temperature and top apps. It can also switch external monitors off and on, control the fans, and show the usage of your other computers and your boat.dev account.

The panel opens on **This Mac** with the full graphs and Top Apps. **Remote** shows other computers, InstaBox and Boat when available. **Controls** groups fans and external monitors. Pulse remembers your last tab. A dot flags a tab that needs attention. Long lists scroll between the tab selector and the fixed footer.

## Download

**[Download Pulse for Mac](https://github.com/Jreevo/pulse/releases/latest/download/Pulse.zip)** (signed and notarized, Apple silicon and Intel, macOS 14 or later). Unzip it, move Pulse.app to Applications, and open it.

## Build & install

```sh
scripts/build-app.sh            # builds build/Pulse.app
scripts/build-app.sh --install  # also copies to /Applications and launches it
```

Requires macOS 14+ and Xcode (Swift 5.10+). Swift Package, no Xcode project.

## Release (signed + notarized download)

```sh
NOTARY_PROFILE=<profile> scripts/release.sh --publish
```

Builds a universal app (Apple silicon + Intel), signs it with a Developer ID, notarizes and staples it, and attaches the zip to a GitHub release. See the header of `scripts/release.sh` for the credentials it needs.

## Layout

- `Sources/Pulse/Sensors.swift` — CPU (host_processor_info), memory (host_statistics64), network (NET_RT_IFLIST2 64-bit counters), disk (IOBlockStorageDriver stats), battery (IOPowerSources + AppleSmartBattery), processes (proc_pid_rusage, grouped by .app bundle)
- `Sources/PulseSensorsC/` — die temperature via private IOHID event system (`PMU tdie*` sensors, Apple Silicon)
- `Sources/Pulse/Monitor.swift` — sampling loop, history, prefs, formatting
- `Sources/Pulse/Alerts.swift` — sustained CPU / memory pressure / low disk / temperature notifications, 15 min cooldown
- `Sources/Pulse/MenuBarRenderer.swift` — the three menu bar styles, drawn directly with AppKit into a drawing-handler NSImage (no SwiftUI/ImageRenderer: that path cost most of the idle CPU)
- `Sources/Pulse/MonitorController.swift`, `MonitorSwitcher.swift`, `DisplayController.swift`, `WindowMover.swift` — external monitor switches (see "External monitors")
- `Sources/Pulse/FanController.swift`, `FanHelperInstaller.swift` — fan modes, and installing/removing the root helper (see "Fans")
- `Sources/PulseFanCore/` — fan engine with the safety rules (unit tested against fake hardware), SMC access, app/helper protocol
- `Sources/PulseFanHelper/` — the root helper; `Sources/PulseSensorsC/smc.c` — SMC reads and writes
- `Sources/Pulse/RemoteComputers.swift`, `RemoteUsage.swift` — other computers' usage (see "Other computers")
- `Sources/Pulse/InstaBoxUsage.swift` — InstaBox usage and polling
- `Sources/Pulse/BoatUsage.swift` — boat.dev plan use (see "Boat")
- `Sources/Pulse/ControlCards.swift` — the Fans, Monitors, Other computers, InstaBox and Boat cards
- `Sources/Pulse/PanelView.swift`, `SettingsView.swift`, `App.swift` — UI and NSStatusItem/NSPopover shell

## External monitors

- Uses SkyLight's private `SLSConfigureDisplayEnabled`; macOS has no public API. A macOS update could break it.
- One display at a time, each confirmed against the online list: given several at once, macOS reports success but only applies the first.
- A monitor that's off is recorded in `offMonitors` (UserDefaults) before switching, so a crash can't lose it. Records are only dropped after 10 quiet seconds, because a display briefly reports itself online while going off. Quitting (including SIGTERM and logout) turns monitors back on, and launching after a crash does too.
- macOS moves windows off a disconnected display but keeps their size, so `WindowMover` fits them to a remaining screen and puts them back later. Needs permission to control the apps whose windows it moves. Since macOS 27.3 that's System & App Protection Override > + > Pulse > Choose Apps; macOS shows no prompt for it (Pulse lacks Apple's assistive-technology entitlement), so Pulse explains the steps. Never ask for Bypass System Protections. Local builds are ad-hoc signed, so each rebuild can invalidate the permission: remove Pulse from the list and add it again.

## Fans

- Reading speeds works for anyone; changing them needs root. The first change installs `/Library/PrivilegedHelperTools/com.cernvo.pulse.fanhelper` and its LaunchDaemon after a password prompt. Settings has a Remove button. Raise `FanHelper.version` whenever the helper changes.
- Control is limited to Macs with `F0md` and no `Ftst` key (M5 generation; tested on an M5 Max). Others need an unlock that fights macOS's thermal manager, so they show speeds only.
- The helper lets go of the fans when Pulse quits or crashes, another user takes the screen, a sensor or fan stops responding, or another app keeps changing them. At 95°C, or when macOS reports serious thermal pressure, it runs them at full speed until the chip is below 85°C. If the helper itself crashes, launchd restarts it and it releases the fans listed in `/var/run/com.cernvo.pulse.fanhelper.holding`.
- The helper accepts only the user at the screen. Developer-signed builds also check each other's signature; ad-hoc builds have no identity to check, so any program that user runs could set a fan speed (never below the fan's own minimum).

## Other computers

- Shows CPU, memory and free disk for other Macs and Linux computers. Nothing is installed on them: while the panel is open, one `ssh` process per computer runs a small shell script that prints a line every 3 seconds. Closing the panel ends it on both sides within seconds.
- This account's Tailscale computers appear by themselves (`tailscale status --json`); if `~/.ssh/config` has an entry of the same name, only its user name, key and port are used; the address always comes from Tailscale. Computers found on the local network (Bonjour, only while Settings is open) or typed in are opt-in, so Pulse never tries to sign in to strangers' computers.
- Each computer needs Remote Login and this Mac's SSH key. Pulse never asks for a password. New host keys are remembered, changed ones refused.
- Memory is counted like this Mac's (app + wired + compressed, without cached files), so it reads lower than `top`.

## InstaBox

- The card above Boat reads account usage from the standalone CLI at `~/.local/bin/instabox`. It stays hidden without that executable. It runs `usage --json` on open and every 30 seconds until close. It never opens a machine or asks for a key.
- Usage is the provider’s monthly estimate, which can lag active jobs. Machines include paused machines. Running is separate. Disk is allocated capacity in GiB. Zero or missing snapshot limits show the count alone.

## Boat

- Shows how much of the boat.dev plan is used: machine time, starts, machines on and saved snapshots. Hidden unless Boat's command line tool is at `~/.ascii/bin/boat`.
- Runs `boat limits` and `boat snapshots` when the panel opens and every 30 seconds while it stays open. The tool holds the sign-in; Pulse never sees a credential and runs only commands that read.
- The renewal forecast assumes every day is like the last 24 hours. Boat's website has its own, which the tool doesn't report, so they can differ.

## Notes

- Not sandboxed: the temperature sensor and IOKit disk stats need it. Distribution outside the Mac App Store needs a Developer ID signature + notarization; the build script ad-hoc signs for local use.
- Top apps: the user's processes come from `proc_pid_rusage` (physical footprint). Root/system-account processes (WindowServer, Backblaze, etc.) are denied to unprivileged apps, so they're filled in from Apple's setuid `/bin/ps` (RSS memory) and tagged "system". `kernel_task` isn't listed by ps (only `top` shows it, at ~0.7 s CPU per call); its time shows as System CPU.
- Opens at login by default (registered via `SMAppService.mainApp` on first run; toggle in Settings).
- Process scanning (including the ps call, on a background queue) only runs while This Mac is visible (or while a CPU alert is building) to keep idle cost ~1% of one core.
- Performance (M5 Max, 3 displays, 2 s refresh): ~0.7% of one core idle, ~1.7% with the panel open, ~17 MB.
  Most remaining idle cost is AppKit snapshotting the status item for each display's menu bar.
  Measure with `scripts/measure.sh [seconds]`; per-sensor timing with `PULSE_PROFILE=1 build/Pulse.app/Contents/MacOS/Pulse`.
  Known-expensive calls, kept off the hot path: Finder-style free space (8–26 ms, refreshed every 5 min),
  die temperature (~0.7 ms per sensor; 6 of 42 sampled, only while the panel is open or the temp alert is on),
  `/bin/ps` (asked only about system pids), SwiftUI animations in the panel (redraw at display refresh rate).
- Test hooks: `open build/Pulse.app --args --open-panel` / `--open-settings`.

## License

MIT. See [LICENSE](LICENSE). Made by [Vanta Omega](https://vantaomega.com).
