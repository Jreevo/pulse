import AppKit

/// Fits windows from a disconnected monitor onto a remaining screen, and puts them back
/// later. macOS reassigns such windows itself but keeps their size, so large ones end up
/// mostly off-screen. Needs the Accessibility permission; does nothing without it.
final class WindowMover {
    struct Saved {
        let window: AXUIElement
        let pid: pid_t
        let owner: String
        let display: UInt32
        let frame: CGRect
    }

    private(set) var saved: [Saved] = []

    /// Whether Pulse may move this app's windows. Never prompts.
    private static func isAllowed(_ app: NSRunningApplication) -> Bool {
        guard #available(macOS 27.3, *) else { return AXIsProcessTrusted() }
        guard let id = app.bundleIdentifier else { return false }
        return AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier as String: id] as CFDictionary)
    }

    /// Apps with windows on these displays that Pulse may not move yet.
    static func appsNeedingPermission(on displays: [UInt32]) -> [NSRunningApplication] {
        apps(on: displays).filter { !isAllowed($0) }
    }

    /// Opens the right page in System Settings. Since macOS 27.3 most apps get no prompt there and aren't listed until
    /// the user adds them, and the choice is between single apps and a "bypass" that also opens up messages, photos
    /// and typing. So this explains the way to the single apps first. (support.apple.com/149699)
    static func requestPermission(for apps: [NSRunningApplication]) {
        if #available(macOS 27.3, *) {
            let names = Set(apps.compactMap(\.localizedName)).sorted()
            let alert = NSAlert()
            alert.messageText = "Let Pulse move your windows"
            alert.informativeText = """
            On the page that opens:

            1. Click + and choose Pulse.
            2. Click Choose Apps.
            3. Select \(names.formatted(.list(type: .and))).
            4. Set each one to At Any Time.

            Don't pick Bypass System Protections. It would let Pulse see your messages, photos and typing, which it doesn't need.
            """
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        } else {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(page)
        }
    }

    private static func apps(on displays: [UInt32]) -> [NSRunningApplication] {
        guard !displays.isEmpty else { return [] }
        let owners = appsWithWindows(on: displays)
        return NSWorkspace.shared.runningApplications.filter {
            owners.contains($0.processIdentifier) && $0.activationPolicy == .regular
        }
    }

    /// Call before the displays go off. A window already saved keeps its first position.
    /// Only asks apps that have a window there, all at once: every busy app can take half a second
    /// to answer, and asking each running app in turn froze Pulse for several seconds.
    func remember(windowsOn displays: [UInt32]) {
        let apps = Self.apps(on: displays).filter(Self.isAllowed)
            .map { (pid: $0.processIdentifier, name: $0.localizedName ?? "?") }
        let found = Found(), group = DispatchGroup()
        for app in apps {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                found.add(Self.windows(of: app.pid, name: app.name, on: displays))
            }
        }
        // Windows of an app that's too slow stay wherever macOS puts them.
        _ = group.wait(timeout: .now() + 1.5)
        for item in found.all where !saved.contains(where: { CFEqual($0.window, item.window) }) { saved.append(item) }
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var windows: [Saved] = []
        func add(_ more: [Saved]) { lock.withLock { windows += more } }
        var all: [Saved] { lock.withLock { windows } }
    }

    private static func appsWithWindows(on displays: [UInt32]) -> Set<pid_t> {
        let areas = displays.map { CGDisplayBounds($0) }
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = ProcessInfo.processInfo.processIdentifier
        return Set(list.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == 0, let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  areas.contains(where: { $0.intersects(frame) }) else { return nil }
            return pid
        })
    }

    private static func windows(of pid: pid_t, name: String, on displays: [UInt32]) -> [Saved] {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)  // Don't hang on a frozen app.
        guard let windows = value(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return windows.compactMap { window in
            AXUIElementSetMessagingTimeout(window, 0.5)
            // Real windows only: skips the Finder desktop and menu bar strips.
            guard [kAXStandardWindowSubrole, kAXDialogSubrole].contains(value(window, kAXSubroleAttribute) as? String ?? ""),
                  let frame = frame(of: window),
                  value(window, kAXMinimizedAttribute) as? Bool != true,
                  value(window, "AXFullScreen") as? Bool != true,
                  let display = displays.first(where: { CGDisplayBounds($0).contains(CGPoint(x: frame.midX, y: frame.midY)) })
            else { return nil }
            return Saved(window: window, pid: pid, owner: name, display: display, frame: frame)
        }
    }

    private final class Move: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }
    private var currentMove = Move()

    /// Apps work at the same time and slow ones finish on their own, so a frozen app can't freeze Pulse.
    /// A newer move cancels what's left of the previous one, so late leftovers can't undo it.
    private func perApp(_ items: [Saved], _ work: @escaping (Saved) -> Void) {
        currentMove.cancel()
        let move = Move(), group = DispatchGroup()
        currentMove = move
        for windows in Dictionary(grouping: items, by: \.pid).values {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                for window in windows where !move.isCancelled { work(window) }
            }
        }
        _ = group.wait(timeout: .now() + 1.5)
    }

    /// Call once the displays are off and macOS has finished rearranging.
    func fitOntoRemainingScreens(online: [UInt32]) {
        let areas = Self.visibleAreas(online: online)
        guard let fallback = areas.first else { return }
        perApp(saved.filter { !online.contains($0.display) }) { item in
            guard let frame = Self.frame(of: item.window) else { return }
            let best = areas.max { Self.overlap($0, frame) < Self.overlap($1, frame) } ?? fallback
            let area = Self.overlap(best, frame) > 0 ? best : fallback
            let target = Self.fit(frame, in: area)
            if target != frame { Self.setFrame(target, of: item.window) }
        }
    }

    /// Call once displays are back. Windows whose monitor is still off stay saved.
    func restore(online: [UInt32]) {
        perApp(saved.filter { online.contains($0.display) }) { Self.setFrame($0.frame, of: $0.window) }
        saved.removeAll { online.contains($0.display) }
    }

    /// Drops windows whose monitor came back some other way, e.g. replugged; macOS already placed those.
    func keep(onlyFor displays: [UInt32]) { saved.removeAll { !displays.contains($0.display) } }

    func forget(on displays: [UInt32]) { saved.removeAll { displays.contains($0.display) } }

    static func fit(_ window: CGRect, in area: CGRect) -> CGRect {
        let width = min(window.width, area.width), height = min(window.height, area.height)
        return CGRect(x: min(max(window.minX, area.minX), area.maxX - width),
                      y: min(max(window.minY, area.minY), area.maxY - height), width: width, height: height)
    }

    /// Usable areas (without menu bar and Dock) in top-left coordinates, main screen first.
    /// NSScreen can lag behind and still list a monitor that just went off, hence `online`.
    static func visibleAreas(online: [UInt32]) -> [CGRect] {
        guard let primary = NSScreen.screens.first else { return [] }
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.filter { online.contains(($0.deviceDescription[number] as? NSNumber)?.uint32Value ?? 0) }.map {
            let v = $0.visibleFrame
            return CGRect(x: v.minX, y: primary.frame.maxY - v.maxY, width: v.width, height: v.height)
        }
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let p = value(window, kAXPositionAttribute), let s = value(window, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func setFrame(_ frame: CGRect, of window: AXUIElement) {
        var origin = frame.origin, size = frame.size
        guard let p = AXValueCreate(.cgPoint, &origin), let s = AXValueCreate(.cgSize, &size) else { return }
        // Size is limited by the screen a window is on, so move, resize, then move again.
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
    }
}
