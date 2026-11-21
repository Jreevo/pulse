# Pulse

A macOS menu bar system monitor: CPU, memory, network, disk, battery, temperature and top apps.

## Build & install

```sh
scripts/build-app.sh            # builds build/Pulse.app
scripts/build-app.sh --install  # also copies to /Applications and launches it
```

Requires macOS 14+ and Xcode (Swift 5.10+). Swift Package, no Xcode project.

## Layout

- `Sources/Pulse/Sensors.swift` — CPU (host_processor_info), memory (host_statistics64), network (NET_RT_IFLIST2 64-bit counters), disk (IOBlockStorageDriver stats), battery (IOPowerSources + AppleSmartBattery), processes (proc_pid_rusage, grouped by .app bundle)
- `Sources/PulseSensorsC/` — die temperature via private IOHID event system (`PMU tdie*` sensors, Apple Silicon)
- `Sources/Pulse/Monitor.swift` — sampling loop, history, prefs, formatting
- `Sources/Pulse/Alerts.swift` — sustained CPU / memory pressure / low disk / temperature notifications, 15 min cooldown
- `Sources/Pulse/MenuBarLabel.swift` — the three menu bar styles, rendered to an image each tick
- `Sources/Pulse/PanelView.swift`, `SettingsView.swift`, `App.swift` — UI and NSStatusItem/NSPopover shell

## Notes

- Not sandboxed: the temperature sensor and IOKit disk stats need it. Distribution outside the Mac App Store needs a Developer ID signature + notarization; the build script ad-hoc signs for local use.
- Top apps: the user's processes come from `proc_pid_rusage` (physical footprint). Root/system-account processes (WindowServer, Backblaze, etc.) are denied to unprivileged apps, so they're filled in from Apple's setuid `/bin/ps` (RSS memory) and tagged "system". `kernel_task` isn't listed by ps (only `top` shows it, at ~0.7 s CPU per call); its time shows as System CPU.
- Opens at login by default (registered via `SMAppService.mainApp` on first run; toggle in Settings).
- Process scanning (including the ps call, on a background queue) only runs while the panel is open (or while a CPU alert is building) to keep idle cost ~1% of one core.
- Test hooks: `open build/Pulse.app --args --open-panel` / `--open-settings`.
