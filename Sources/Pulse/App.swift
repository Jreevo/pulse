import AppKit
import SwiftUI
import Combine
import ServiceManagement

@main
enum PulseMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor = SystemMonitor()
    private lazy var alerts = AlertManager(monitor: monitor)
    private let prefs = Prefs.shared
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
        }

        let actions = PanelActions(
            openActivityMonitor: { [weak self] in self?.openActivityMonitor() },
            openSettings: { [weak self] in self?.openSettings() },
            quit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingController(rootView: PanelView(monitor: monitor, actions: actions))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        monitor.tick.sink { [weak self] in
            self?.renderStatusItem()
            self?.alerts.evaluate()
        }.store(in: &cancellables)
        prefs.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.renderStatusItem() }
        }.store(in: &cancellables)

        _ = alerts
        renderStatusItem()
        enableLaunchAtLoginOnFirstRun()

        // Test hooks: `open Pulse.app --args --open-panel` / `--open-settings`.
        let args = CommandLine.arguments
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if args.contains("--open-panel") {
                self?.popover.behavior = .applicationDefined   // stay open for screenshots
                self?.togglePopover()
            }
            if args.contains("--open-settings") { self?.openSettings() }
        }
    }

    /// Menu bar monitors are only useful if they're always there, so default "Open at login" to on.
    /// Runs once; after that the Settings toggle is the source of truth.
    private func enableLaunchAtLoginOnFirstRun() {
        let key = "loginItemConfigured"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            NSLog("Pulse: couldn't enable open at login: %@", error.localizedDescription)
        }
        NSLog("Pulse: login item status = %d", SMAppService.mainApp.status.rawValue)
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.saveTotals()
    }

    // MARK: Status item

    private func renderStatusItem() {
        guard let button = statusItem.button else { return }
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let label = MenuBarLabel(
            style: prefs.style, showCPU: prefs.showCPU, showRAM: prefs.showRAM, showNet: prefs.showNet,
            cpu: monitor.cpu.total, cpuHistory: monitor.cpuHistory.values,
            memory: monitor.memory.fraction, pressure: monitor.memory.pressure,
            down: monitor.network.downPerSec, up: monitor.network.upPerSec,
            downHistory: monitor.downHistory.values, upHistory: monitor.upHistory.values,
            isDark: isDark
        )
        let renderer = ImageRenderer(content: label)
        let scale = button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return }
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
        image.isTemplate = prefs.style == .numbers
        button.image = image

        let m = monitor.memory
        button.toolTip = "CPU \(Fmt.pct(monitor.cpu.total)) · Memory \(Fmt.gb(m.used)) of \(Fmt.gb(m.total)) GB · ↓ \(Fmt.rate(monitor.network.downPerSec)) ↑ \(Fmt.rate(monitor.network.upPerSec))"
        button.setAccessibilityLabel("Pulse. " + (button.toolTip ?? ""))
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            monitor.panelVisible = true
            NSApp.activate()
            // Size to the content up front; otherwise the first open uses a default 320×320 frame.
            if let view = popover.contentViewController?.view {
                view.layoutSubtreeIfNeeded()
                popover.contentSize = view.fittingSize
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        monitor.panelVisible = false
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Activity Monitor", action: #selector(menuActivityMonitor), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(menuSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Pulse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuActivityMonitor() { openActivityMonitor() }
    @objc private func menuSettings() { openSettings() }

    // MARK: Actions

    private func openActivityMonitor() {
        popover.performClose(nil)
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    private func openSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let view = SettingsView(monitor: monitor, sendTestAlert: { [weak self] in
                self?.alerts.requestAuthorizationIfNeeded()
                self?.alerts.sendTest()
            })
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: hosting)
            window.title = "Pulse Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
