// Root helper that changes fan speeds for Pulse. launchd starts it when Pulse connects and it
// exits shortly after it's no longer needed. The only thing it can do is hold the fans between
// their own minimum and maximum speed, or give them back to macOS.
import Foundation
import PulseFanCore
import SystemConfiguration

final class HelperService: NSObject, NSXPCListenerDelegate {
    /// Everything below runs on this queue.
    private let queue = DispatchQueue(label: FanHelper.label)
    private let engine: FanEngine
    private var timer: DispatchSourceTimer?
    private var signals: [DispatchSourceSignal] = []
    private var connections = Set<ObjectIdentifier>()
    /// The connection holding the fans, and the account it belongs to.
    private var owner: (id: ObjectIdentifier, user: uid_t)?
    private var idleSince = ProcessInfo.processInfo.systemUptime
    private let identity = CodeIdentity.own()

    override init() {
        engine = FanEngine(hardware: SMCFans(), leftover: Self.recordedFans(), record: Self.record)
        super.init()
    }

    // MARK: Crash record

    private static func record(_ fans: [Int]) -> Bool {
        if fans.isEmpty { return unlink(FanHelper.recordPath) == 0 || errno == ENOENT }
        let text = FanHelper.recordText(fans)
        return (try? text.write(toFile: FanHelper.recordPath, atomically: true, encoding: .utf8)) != nil
    }

    private static func recordedFans() -> [Int] {
        if access(FanHelper.recordPath, F_OK) != 0, errno == ENOENT { return [] }
        if let text = try? String(contentsOfFile: FanHelper.recordPath, encoding: .utf8), let ids = FanHelper.parseRecord(text) { return ids }
        // Something was held but the note is damaged: release every fan. If they can't be listed
        // either, fail so launchd starts the helper again.
        guard let fans = SMCFans().fans() else { exit(1) }
        return fans.map(\.id)
    }

    // MARK: Running

    func start() {
        queue.sync {
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
                source.setEventHandler { [self] in shutDown() }
                source.resume()
                signals.append(source)
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
            t.setEventHandler { [self] in tick() }
            t.resume()
            timer = t
        }
    }

    private func shutDown() {
        for _ in 0..<10 {
            if engine.release() { exit(0) }
            usleep(300_000)
        }
        exit(1)   // launchd restarts it after a failure, and the record says which fans to release
    }

    private func tick() {
        // Fast user switching: whoever is at the screen now didn't choose this speed.
        if let owner, owner.user != Self.consoleUser() { letGo() }
        engine.tick()
        let now = ProcessInfo.processInfo.systemUptime
        if !connections.isEmpty || engine.isHolding || engine.releasePending { idleSince = now }
        if now - idleSince > 10 { exit(0) }
    }

    private func letGo() {
        owner = nil
        if engine.isHolding { engine.release() }
    }

    // MARK: Connections

    private static func consoleUser() -> uid_t? {
        var user: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &user, nil) != nil, user != 0 else { return nil }
        return user
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Only the person at the screen (not other accounts or background services).
        guard connection.effectiveUserIdentifier == Self.consoleUser() else { return false }
        switch identity {
        case .local: break
        case .developer(let team):
            connection.setCodeSigningRequirement(CodeIdentity.requirement(identifier: FanHelper.appIdentifier, team: team))
        case .unknown: return false
        }
        let id = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: FanHelperProtocol.self)
        connection.exportedObject = Client(service: self, id: id, user: connection.effectiveUserIdentifier)
        // Pulse quit or crashed. `connection` is kept alive until here so its id can't be reused.
        connection.invalidationHandler = { [self] in
            queue.async { [self] in
                withExtendedLifetime(connection) {
                    connections.remove(id)
                    if owner?.id == id { letGo() }
                }
                connection.invalidationHandler = nil
            }
        }
        queue.sync { _ = connections.insert(id) }
        connection.resume()
        return true
    }

    // MARK: Requests

    final class Client: NSObject, FanHelperProtocol {
        private let service: HelperService
        private let id: ObjectIdentifier
        private let user: uid_t
        init(service: HelperService, id: ObjectIdentifier, user: uid_t) {
            self.service = service; self.id = id; self.user = user
        }

        func version(reply: @escaping (Int) -> Void) { reply(FanHelper.version) }

        func state(reply: @escaping (Int) -> Void) {
            service.queue.async { [service] in reply(service.engine.state.rawValue) }
        }

        func setSpeed(_ fraction: Double, reply: @escaping (String?) -> Void) {
            service.queue.async { [service, id, user] in
                // The connection may have closed while this waited; nobody would release the fans then.
                guard service.connections.contains(id), user == HelperService.consoleUser() else {
                    return reply("Pulse disconnected from its fan helper.")
                }
                if let owner = service.owner, owner.id != id {
                    return reply("Another copy of Pulse is already controlling the fans.")
                }
                guard SMCFans.supportsControl() else { return reply("Pulse can't control this Mac's fans.") }
                do {
                    try service.engine.set(fraction)
                    service.owner = (id, user)
                    reply(nil)
                } catch { reply((error as? FanError)?.rawValue ?? error.localizedDescription) }
            }
        }

        func setAutomatic(reply: @escaping (String?) -> Void) {
            service.queue.async { [service, id] in
                if let owner = service.owner, owner.id != id { return reply(nil) }   // not this one's to release
                service.owner = nil
                reply(service.engine.release() ? nil : FanError.notReleased.rawValue)
            }
        }
    }
}

if CommandLine.arguments.dropFirst().first == "--version" {
    print(FanHelper.version)
    exit(0)
}
guard getuid() == 0 else {
    print("This helper is started by macOS for Pulse and isn't meant to be run directly.")
    exit(1)
}
let service = HelperService()
service.start()
let listener = NSXPCListener(machServiceName: FanHelper.label)
listener.delegate = service
listener.resume()
dispatchMain()
