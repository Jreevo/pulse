import AppKit

/// Switches monitors and moves their windows, waiting for macOS to settle in between.
final class MonitorSwitcher {
    let displays: DisplayController
    let windows = WindowMover()
    static let settle = 1.5

    init(displays: DisplayController = DisplayController()) { self.displays = displays }

    func turnOff(_ ids: [UInt32], done: @escaping () -> Void = {}) throws {
        windows.remember(windowsOn: ids)
        var failed = false
        defer {
            afterSettling {
                let online = $0.displays.onlineIDs()
                $0.windows.fitOntoRemainingScreens(online: online)
                // Windows on a monitor that stayed on never moved; don't "restore" them later.
                if failed { $0.windows.forget(on: online) }
                done()
            }
        }
        do { try displays.turnOff(ids) } catch { failed = true; throw error }
    }

    func turnOn(_ keys: [String], done: @escaping () -> Void = {}) throws {
        defer { afterSettling { $0.windows.restore(online: $0.displays.onlineIDs()); done() } }
        try displays.turnOn(keys)
    }

    private func afterSettling(_ work: @escaping (MonitorSwitcher) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { work(self) }
    }
}
