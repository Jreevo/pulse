import AppKit

/// External monitors for the panel: lists them, switches them, and makes sure none is left dark.
/// Works from events (panel opened, screens changed), never from the sampling timer.
final class MonitorController: NSObject, ObservableObject {
    @Published private(set) var monitors: [ExternalMonitor] = []
    @Published private(set) var message: String?
    /// True while macOS is still rearranging screens; a second change then would be ignored.
    @Published private(set) var busy = false
    /// Apps with windows on external monitors that Pulse isn't allowed to move.
    @Published private(set) var appsToAllow: [String] = []
    /// Monitors that didn't come back when asked, e.g. unplugged ones. macOS can't tell which, so the user decides.
    @Published private(set) var missing = Set<String>()

    /// Called with the displays about to go off, so a panel showing on one can close first.
    var willTurnOff: ([UInt32]) -> Void = { _ in }

    private let switcher: MonitorSwitcher
    private var displays: DisplayController { switcher.displays }
    private var panelOpen = false
    private var messageUnseen = false
    var controlsVisible = false {
        didSet { if controlsVisible { messageUnseen = false } }
    }
    private var returnCheck: DispatchWorkItem?
    private var screenCheck: DispatchWorkItem?

    init(switcher: MonitorSwitcher = MonitorSwitcher()) {
        self.switcher = switcher
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensChanged),
            name: NSWorkspace.didWakeNotification, object: nil)
        refresh()
        // Quitting turns monitors back on, so any still on record may have been left off by a crash.
        // Looks twice, because one that was just going off can still report itself as on.
        leftOff = Set(displays.offRecords.map(\.key))
        if !leftOff.isEmpty { recover(after: 2, again: true) }
    }

    /// Monitors a crash may have left off, until the user switches them.
    private var leftOff = Set<String>()

    private func recover(after delay: TimeInterval, again: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard !busy else { return recover(after: 1, again: again) }
            refresh()
            let wanted = leftOff.subtracting(missing)
            turnOn(monitors.filter { !$0.isOn && wanted.contains($0.id) })
            if again { recover(after: 8, again: false) }
        }
    }

    func refresh() {
        let now = displays.monitors()
        if now != monitors { monitors = now }
        let stillMissing = missing.filter { id in now.contains { $0.id == id && !$0.isOn } }
        if stillMissing != missing { missing = stillMissing }
        if panelOpen { checkPermission() }
    }

    private func checkPermission() {
        let names = needingPermission().compactMap(\.localizedName).sorted()
        if names != appsToAllow { appsToAllow = names }
    }

    private func needingPermission() -> [NSRunningApplication] {
        WindowMover.appsNeedingPermission(on: monitors.filter(\.isOn).map(\.display))
    }

    func panelOpened() {
        panelOpen = true
        if !messageUnseen, !busy { message = nil }
        refresh()
    }

    func panelClosed() { panelOpen = false; controlsVisible = false }

    private func show(_ text: String?) {
        message = text
        messageUnseen = text != nil && !controlsVisible
    }

    // MARK: Switching

    func set(_ monitor: ExternalMonitor, on: Bool) { on ? turnOn([monitor]) : turnOff([monitor]) }
    func turnAllOn() { turnOn(monitors.filter { !$0.isOn }) }
    func turnAllOff() { turnOff(monitors.filter(\.isOn)) }
    func allowMovingWindows() {
        let apps = needingPermission()
        // After the click is handled: the instructions block until they're answered.
        DispatchQueue.main.async { WindowMover.requestPermission(for: apps) }
    }

    /// For a monitor that was unplugged while off.
    func forget(_ monitor: ExternalMonitor) {
        displays.forget(monitor.id)
        leftOff.remove(monitor.id)
        switcher.windows.forget(on: [monitor.display])
        show(nil)
        refresh()
    }

    private func turnOff(_ targets: [ExternalMonitor]) {
        guard !busy, !targets.isEmpty else { return }
        let ids = targets.map(\.display)
        // Checked before anything moves or closes.
        guard displays.canTurnOff(ids) else { return show(DisplayError.lastScreen.localizedDescription) }
        returnCheck?.cancel()
        leftOff.subtract(targets.map(\.id))
        willTurnOff(ids)
        change { try switcher.turnOff(ids) { self.finished() } }
    }

    private func turnOn(_ targets: [ExternalMonitor]) {
        guard !busy, !targets.isEmpty else { return }
        change { try switcher.turnOn(targets.map(\.id)) { self.finished() } }
        // Monitors can take a few seconds to wake; only then say one didn't return.
        returnCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            refresh()
            let absent = monitors.filter { m in !m.isOn && targets.contains { $0.id == m.id } }
            guard !absent.isEmpty else { return }
            missing.formUnion(absent.map(\.id))
            show("\(absent.map(\.name).joined(separator: " and ")) didn't come back. Unplug the cable from your Mac and plug it back in.")
        }
        returnCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: check)
    }

    private func change(_ work: () throws -> Void) {
        busy = true
        show(nil)
        do { try work() } catch { show(error.localizedDescription) }
        refresh()
    }

    private func finished() {
        busy = false
        refresh()
    }

    // MARK: Never leaving a monitor dark

    /// Turns every monitor back on before Pulse quits. Returns false if there was nothing to do.
    /// One that won't come back stays on record, so Pulse still offers it after the next launch.
    func restoreBeforeQuitting(done: @escaping () -> Void) -> Bool {
        returnCheck?.cancel()
        screenCheck?.cancel()
        // Skips ones already known not to answer (probably unplugged), which would only slow quitting down.
        let off = displays.offRecords.map(\.key).filter { !missing.contains($0) }
        guard !off.isEmpty else { return false }
        busy = true
        try? switcher.turnOn(off, done: done)
        return true
    }

    @objc private func screensChanged() {
        refresh()
        scheduleScreenCheck()
    }

    /// Screens change in bursts, so this waits for a quiet moment.
    private func scheduleScreenCheck() {
        screenCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in self?.checkScreens() }
        screenCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: check)
    }

    private func checkScreens() {
        guard !busy else { return scheduleScreenCheck() }
        refresh()
        switcher.windows.keep(onlyFor: displays.offRecords.map(\.id))
        // The last working screen really went away: bring all back.
        guard displays.hasNoScreen, !displays.offRecords.isEmpty else { return }
        busy = true
        try? switcher.turnOn(displays.offRecords.map(\.key)) { self.finished() }
    }
}
