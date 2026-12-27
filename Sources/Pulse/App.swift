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
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let monitor = SystemMonitor()
    private lazy var alerts = AlertManager(monitor: monitor)
    private let prefs = Prefs.shared
    private let monitors = MonitorController()
    private let fans = FanController()
    private let computers = RemoteComputers()
    private let instaBox = InstaBoxAccount()
    private let boat = BoatAccount()
    private var termination: DispatchSourceSignal?
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var lastContent: MenuBarContent?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
        }

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        monitor.tick.sink { [weak self] in
            Prof.t("render") { self?.renderStatusItem() }
            Prof.t("alerts") { self?.alerts.evaluate() }
            if self?.monitor.panelVisible == true {
                Prof.t("fans") { self?.fans.refresh() }
                self?.updatePanelHeight()
            }
        }.store(in: &cancellables)
        prefs.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.renderStatusItem() }
        }.store(in: &cancellables)

        monitors.willTurnOff = { [weak self] ids in self?.closePanel(ifOn: ids) }

        _ = alerts
        renderStatusItem()
        quitNormallyWhenTerminated()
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

    /// `kill` and system shutdown should quit normally too, so monitors come back on.
    private func quitNormallyWhenTerminated() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Via the run loop: terminating inside this block would stall the main queue,
        // which the delayed quit needs in order to finish.
        source.setEventHandler { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
        source.resume()
        termination = source
    }

    /// Never leave a monitor dark. Fans need nothing here: the helper releases them when Pulse goes away.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        computers.panelClosed()
        let waiting = monitors.restoreBeforeQuitting { NSApp.reply(toApplicationShouldTerminate: true) }
        return waiting ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.saveTotals()
    }

    // MARK: Status item

    private func renderStatusItem() {
        guard let button = statusItem.button else { return }
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let content = monitor.menuBarContent(prefs: prefs, isDark: isDark)
        if content == lastContent { return }   // nothing visible changed
        lastContent = content
        button.image = MenuBarRenderer.image(content)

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
            monitors.panelOpened()
            fans.panelOpened()
            computers.panelOpened()
            instaBox.panelOpened()
            boat.panelOpened()
            // The panel is built on open and dropped on close, so a hidden panel never redraws in the background.
            popover.contentViewController = makePanel()
            NSApp.activate()
            // Size to the content up front; otherwise the first open uses a default 320×320 frame.
            if let view = popover.contentViewController?.view {
                view.layoutSubtreeIfNeeded()
                popover.contentSize = view.fittingSize
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            guard popover.isShown else { return panelClosed() }   // can fail while screens are changing
            updatePanelHeight()
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func closePanel(ifOn displays: [UInt32]) {
        let number = popover.contentViewController?.view.window?.screen?
            .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        if popover.isShown, let number, displays.contains(number.uint32Value) { popover.close() }
    }

    func popoverDidClose(_ notification: Notification) { panelClosed() }

    private func panelClosed() {
        monitor.panelVisible = false
        monitors.panelClosed()
        fans.panelClosed()
        computers.panelClosed()
        instaBox.panelClosed()
        boat.panelClosed()
        popover.contentViewController = nil
    }

    private var panelHeightLimit: CGFloat {
        let screen = popover.contentViewController?.view.window?.screen ?? statusItem.button?.window?.screen
        return min(700, (screen?.visibleFrame.height ?? 720) - 20)
    }

    // Keep the same hosting controller and tab if the visible screen changes while open.
    private func updatePanelHeight() {
        guard let host = popover.contentViewController as? NSHostingController<PanelView> else { return }
        let limit = panelHeightLimit
        if host.rootView.maximumHeight != limit { host.rootView.maximumHeight = limit }
    }

    private func makePanel() -> NSViewController {
        let actions = PanelActions(
            openActivityMonitor: { [weak self] in self?.openActivityMonitor() },
            openSettings: { [weak self] in self?.openSettings() },
            quit: { NSApp.terminate(nil) }
        )
        let hosting = NSHostingController(rootView: PanelView(
            monitor: monitor, monitors: monitors, fans: fans, computers: computers,
            boat: boat, instaBox: instaBox, actions: actions, maximumHeight: panelHeightLimit
        ))
        hosting.sizingOptions = .preferredContentSize
        return hosting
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
            var view = SettingsView(monitor: monitor, fans: fans, computers: computers, sendTestAlert: { [weak self] in
                self?.alerts.requestAuthorizationIfNeeded()
                self?.alerts.sendTest()
            })
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = .preferredContentSize
            // Leaves room for the title bar, and for options that appear when an alert is turned on.
            let available = (NSScreen.main?.visibleFrame.height ?? .infinity) - 50
            if hosting.view.fittingSize.height > available - 150 {
                view.scrollHeight = min(available, hosting.view.fittingSize.height)
                hosting.rootView = view
            }
            let window = NSWindow(contentViewController: hosting)
            window.title = "Pulse Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        computers.search()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Drop the Settings window when closed; its live previews would otherwise keep redrawing unseen.
    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            computers.stopSearching()
            DispatchQueue.main.async { self.settingsWindow = nil }
        }
    }
}
