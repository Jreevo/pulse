import AppKit
import PulseFanCore

enum FanMode: Hashable { case automatic, custom, full }

/// Fan speeds for the panel. Reading is done here; changing goes through the root helper, which
/// gives the fans back to macOS as soon as this app's connection to it closes.
@MainActor
final class FanController: ObservableObject {
    /// The last good reading. `readable` says whether it's current.
    @Published private(set) var fans: [FanReading] = []
    @Published private(set) var readable = true
    @Published private(set) var canControl = SMCFans.supportsControl()
    @Published private(set) var mode = FanMode.automatic
    @Published private(set) var note: String?
    @Published private(set) var busy = false
    @Published private(set) var otherFanApp = false
    @Published private(set) var helperInstalled = FanHelperInstaller.isInstalled
    /// Something of the helper is on this Mac, so Settings offers to remove it.
    @Published private(set) var helperRemovable = FanHelperInstaller.hasLeftovers
    @Published private(set) var removalError: String?
    /// Slider position, 0 (slowest) to 1 (fastest).
    @Published var customSpeed: Double

    private let hardware = SMCFans()
    private let identity = CodeIdentity.own()
    private var panelOpen = false
    /// The note appeared while the panel was closed (it closes for the password prompt), so keep it for the next opening.
    private var noteUnseen = false

    private var connection: NSXPCConnection?
    /// Goes up with every connection and every request, so late answers to old ones are ignored.
    private var generation = 0
    private var requested: FanMode?
    private var polling = false

    init() {
        customSpeed = min(max(UserDefaults.standard.object(forKey: "fanSpeed") as? Double ?? 0.5, 0), 1)
    }

    // MARK: Reading (only while the panel is open)

    func panelOpened() {
        panelOpen = true
        if noteUnseen { noteUnseen = false } else if mode == .automatic, !busy, connection == nil { note = nil }
        otherFanApp = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.crystalidea.macsfancontrol").isEmpty
        if !canControl { canControl = SMCFans.supportsControl() }
        checkInstallation()
        refresh()
    }

    func panelClosed() { panelOpen = false }

    func refresh() {
        let now = hardware.fans()
        if let now, now != fans { fans = now }
        if readable != (now != nil) { readable = now != nil }
        checkHelperState()
    }

    private func checkInstallation() {
        helperInstalled = FanHelperInstaller.isInstalled
        helperRemovable = FanHelperInstaller.hasLeftovers
    }

    private func show(_ text: String?) {
        if note != text { note = text }
        noteUnseen = text != nil && !panelOpen
    }

    /// While a speed is held, or while macOS hasn't taken the fans back yet.
    private func checkHelperState() {
        guard connection != nil, !busy, !polling else { return }
        polling = true
        let asked = generation
        Task {
            defer { polling = false }
            guard let raw = try? await call({ $0.state(reply: $1) }), asked == generation, !busy else { return }
            switch (FanState(rawValue: raw), mode) {
            case (.releasing, _): letGo(FanError.notReleased.rawValue, keepConnection: true)
            case (_, .automatic): letGo(nil)
            case (.holding, _): show(nil)
            case (.cooling, _): show("Your Mac is hot, so the fans are at full speed until it cools down.")
            case (.stoppedConflict, _): letGo("Another app kept changing the fans, so Pulse let go.")
            case (.stoppedFault, _): letGo("A fan or temperature sensor stopped responding, so macOS is back in control.")
            case (.automatic, _), (nil, _): letGo("Fan control was reset, so macOS is back in control.")
            }
        }
    }

    // MARK: Changing

    func choose(_ newMode: FanMode) {
        guard canControl else { return }
        mode = newMode
        show(nil)
        requested = newMode
        guard !busy else { return }   // the running loop picks up the latest choice
        busy = true
        Task {
            while let next = requested {
                requested = nil
                generation += 1
                await perform(next)
            }
            busy = false
        }
    }

    func customSpeedChanged() {
        UserDefaults.standard.set(customSpeed, forKey: "fanSpeed")
        if mode == .custom { choose(.custom) }
    }

    func removeHelper() {
        guard !busy else { return }
        busy = true
        removalError = nil
        Task {
            await perform(.automatic)
            mode = .automatic
            // The script itself refuses to delete the helper if the fans aren't confirmed released.
            do {
                try await FanHelperInstaller.remove()
                disconnect()
                show(nil)
            } catch FanHelperInstaller.Failure.cancelled {
            } catch { removalError = error.localizedDescription }
            checkInstallation()
            busy = false
            if let next = requested { choose(next) }   // chosen while the password prompt was up
        }
    }

    private func perform(_ target: FanMode) async {
        if target == .automatic {
            guard connection != nil else { return }
            if case .success(let failure?) = await result({ try await call { $0.setAutomatic(reply: $1) } }) {
                letGo(failure, keepConnection: true)   // the helper keeps trying; checkHelperState follows along
            } else {
                disconnect()   // also makes the helper let go, in case it never got the message
            }
            return
        }
        do {
            guard identity != .unknown else { throw FanHelperInstaller.Failure.unsigned }
            try await ensureHelper()
            guard requested == nil else { return }   // changed their mind during the password prompt
            let speed = target == .full ? 1 : customSpeed
            if let failure = try await call({ $0.setSpeed(speed, reply: $1) }) {
                // If a fan is still held, stay connected so checkHelperState can follow the retries.
                return letGo(failure, keepConnection: failure == FanError.notReleased.rawValue)
            }
            if connection == nil { letGo(Self.stopped) }
        } catch FanHelperInstaller.Failure.cancelled {
            if requested != .automatic { requested = nil }   // don't ask for the password again
            letGo(nil)
        } catch {
            letGo(error.localizedDescription)
        }
    }

    private func result<T>(_ work: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private func letGo(_ why: String?, keepConnection: Bool = false) {
        if !keepConnection { disconnect() }
        if requested == nil { mode = .automatic }
        show(why)
    }

    /// Installs the helper the first time, and again if it's outdated or not answering.
    private func ensureHelper() async throws {
        if FanHelperInstaller.isInstalled {
            var version = await helperVersion()
            if version == nil {   // it may just have been exiting; don't ask for a password over that
                disconnect()
                version = await helperVersion()
            }
            if version == FanHelper.version { return }
            if let version, version > FanHelper.version { throw HelperError.newer }
        }
        // Also asks the file itself: a newer helper may be installed but not running or answering.
        if let installed = FanHelperInstaller.installedVersion(), installed > FanHelper.version { throw HelperError.newer }
        disconnect()
        try await FanHelperInstaller.install(identity: identity)
        checkInstallation()
        guard await helperVersion() == FanHelper.version else { throw HelperError.unreachable }
    }

    private func helperVersion() async -> Int? { try? await call { $0.version(reply: $1) } }

    // MARK: Connection

    private enum HelperError: LocalizedError {
        case unreachable, newer
        var errorDescription: String? {
            switch self {
            case .unreachable: "The fan helper isn't answering. In System Settings, open General > Login Items & Extensions and check that Pulse is allowed in the background."
            case .newer: "The fan helper on this Mac is from a newer Pulse. Update Pulse to use it."
            }
        }
    }

    private func connected() -> NSXPCConnection {
        if let connection { return connection }
        generation += 1
        let mine = generation
        let new = NSXPCConnection(machServiceName: FanHelper.label, options: .privileged)
        new.remoteObjectInterface = NSXPCInterface(with: FanHelperProtocol.self)
        // A Pulse signed by a developer only trusts a helper from the same one, not a local build's.
        if case .developer(let team) = identity {
            new.setCodeSigningRequirement(CodeIdentity.requirement(identifier: FanHelper.label, team: team))
        }
        connectionNumber = mine
        // The helper stopped or was removed. It releases the fans itself, so just show that.
        let lost: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.connection != nil, self.connectionNumber == mine else { return }
                self.disconnect()
                if !self.busy, self.mode != .automatic { self.letGo(Self.stopped) }
            }
        }
        new.interruptionHandler = lost
        new.invalidationHandler = lost
        new.resume()
        connection = new
        return new
    }
    private var connectionNumber = 0
    private static let stopped = "The fan helper stopped. It restarts by itself to give the fans back to macOS."

    private func disconnect() {
        let old = connection
        connection = nil
        old?.invalidate()
    }

    /// Sends one request and waits for its answer, a connection error, or a timeout, whichever is first.
    private func call<T>(_ send: (FanHelperProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
        let connection = connected()
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            func finish(_ result: Result<T, Error>) { if once.claim() { continuation.resume(with: result) } }
            let proxy = connection.remoteObjectProxyWithErrorHandler { finish(.failure($0)) }
            guard let helper = proxy as? FanHelperProtocol else { return finish(.failure(HelperError.unreachable)) }
            send(helper) { finish(.success($0)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { finish(.failure(HelperError.unreachable)) }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }
}
