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

    static var isAllowed: Bool { AXIsProcessTrusted() }
    static func requestPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Call before the displays go off. A window already saved keeps its first position.
    /// Only asks apps that have a window there, all at once: every busy app can take half a second
    /// to answer, and asking each running app in turn froze Pulse for several seconds.
    func remember(windowsOn displays: [UInt32]) {
        guard Self.isAllowed else { return }
        let owners = Self.appsWithWindows(on: displays)
        let apps = NSWorkspace.shared.runningApplications
            .filter { owners.contains($0.processIdentifier) && $0.activationPolicy != .prohibited && $0.bundleIdentifier != "com.apple.MenuBarAgent" }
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
