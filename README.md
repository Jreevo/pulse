# Pulse

A macOS menu bar system monitor: CPU, memory, network, disk, battery, temperature and top apps.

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
- `Sources/Pulse/PanelView.swift`, `SettingsView.swift`, `App.swift` — UI and NSStatusItem/NSPopover shell

## Notes

- Not sandboxed: the temperature sensor and IOKit disk stats need it. Distribution outside the Mac App Store needs a Developer ID signature + notarization; the build script ad-hoc signs for local use.
- Top apps: the user's processes come from `proc_pid_rusage` (physical footprint). Root/system-account processes (WindowServer, Backblaze, etc.) are denied to unprivileged apps, so they're filled in from Apple's setuid `/bin/ps` (RSS memory) and tagged "system". `kernel_task` isn't listed by ps (only `top` shows it, at ~0.7 s CPU per call); its time shows as System CPU.
- Opens at login by default (registered via `SMAppService.mainApp` on first run; toggle in Settings).
- Process scanning (including the ps call, on a background queue) only runs while the panel is open (or while a CPU alert is building) to keep idle cost ~1% of one core.
- Performance (M5 Max, 3 displays, 2 s refresh): ~0.7% of one core idle, ~1.7% with the panel open, ~17 MB.
  Most remaining idle cost is AppKit snapshotting the status item for each display's menu bar.
  Measure with `scripts/measure.sh [seconds]`; per-sensor timing with `PULSE_PROFILE=1 build/Pulse.app/Contents/MacOS/Pulse`.
  Known-expensive calls, kept off the hot path: Finder-style free space (8–26 ms, refreshed every 5 min),
  die temperature (~0.7 ms per sensor; 6 of 42 sampled, only while the panel is open or the temp alert is on),
  `/bin/ps` (asked only about system pids), SwiftUI animations in the panel (redraw at display refresh rate).
- Test hooks: `open build/Pulse.app --args --open-panel` / `--open-settings`.

## License

MIT. See [LICENSE](LICENSE). Made by [Vanta Omega](https://vantaomega.com).
