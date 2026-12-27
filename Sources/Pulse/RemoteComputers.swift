import AppKit
import SystemConfiguration

/// Usage of the user's other computers. Connects only while the panel is open, so it costs nothing otherwise.
/// Tailscale computers appear by themselves; ones found on the local network have to be turned on in Settings,
/// so Pulse never tries to sign in to strangers' computers on a shared network.
@MainActor
final class RemoteComputers: NSObject, ObservableObject {
    struct Entry: Identifiable, Equatable {
        var computer: RemoteComputer
        var reading: RemoteReading?
        var problem: String?
        var live = false
        var id: String { computer.id }
    }

    /// Shown in the panel.
    @Published private(set) var entries: [Entry] = []
    /// Offered in Settings.
    @Published private(set) var known: [RemoteComputer] = []

    private var tailscale: [RemoteComputer] = []
    private var nearby: [RemoteComputer] = []
    private var chosen: [RemoteComputer] { didSet { defaults.set(try? JSONEncoder().encode(chosen), forKey: "remoteChosen") } }
    private var hidden: Set<String> { didSet { defaults.set(Array(hidden).sorted(), forKey: "remoteHidden") } }
    private let defaults: UserDefaults
    private var connections: [String: RemoteConnection] = [:]
    private var panelOpen = false
    /// Tailscale's list is checked again before connecting, since computers come, go and change owner.
    private var tailscaleChecked = false
    @Published private(set) var checkingForComputers = false
    private var discovering = false
    private var recheck: DispatchWorkItem?
    private var retries: [String: DispatchWorkItem] = [:]
    /// Failed in a way that trying again can't fix.
    private var gaveUp = Set<String>()
    private var browser: NetServiceBrowser?
    private var services: [NetService] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        chosen = defaults.data(forKey: "remoteChosen").flatMap { try? JSONDecoder().decode([RemoteComputer].self, from: $0) } ?? []
        hidden = Set(defaults.stringArray(forKey: "remoteHidden") ?? [])
        super.init()
        update()
    }

    // MARK: Panel

    func panelOpened() {
        panelOpen = true
        tailscaleChecked = false
        checkingForComputers = true
        gaveUp = []
        update()
        findTailscaleComputers()
    }

    func panelClosed() {
        panelOpen = false
        recheck?.cancel()
        retries.values.forEach { $0.cancel() }
        retries = [:]
        connections.values.forEach { $0.stop() }
        connections = [:]
        for i in entries.indices { entries[i].live = false }
    }

    private func findTailscaleComputers() {
        recheck?.cancel()
        guard !discovering else { return }
        discovering = true
        Task { [weak self] in
            let found = await Task.detached { () -> [RemoteComputer]? in
                let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
                let hosts = Tailscale.sshHosts(config: (try? String(contentsOf: config, encoding: .utf8)) ?? "")
                return Tailscale.status().map { Tailscale.computers(from: $0, sshHosts: hosts) }
            }.value
            guard let self else { return }
            discovering = false
            checkingForComputers = false
            // If Tailscale didn't answer, keep showing the last list but don't connect to it.
            if let found { tailscale = found; tailscaleChecked = true }
            update()
            guard panelOpen else { return }
            // Computers that come online or go offline while the panel is open.
            let next = DispatchWorkItem { [weak self] in self?.findTailscaleComputers() }
            recheck = next
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: next)
        }
    }

    // MARK: Choosing

    func isShown(_ computer: RemoteComputer) -> Bool {
        guard !hidden.contains(computer.choiceKey) else { return false }
        return computer.source == .tailscale || chosen.contains { $0.id == computer.id }
    }

    func setShown(_ computer: RemoteComputer, _ shown: Bool) {
        gaveUp.remove(computer.id)
        if shown { hidden.remove(computer.choiceKey) } else if computer.source != .network { hidden.insert(computer.choiceKey) }
        switch computer.source {
        case .tailscale:
            chosen.removeAll { $0.id == computer.id }   // this switch decides, not an older entry for the same one
        case .network:
            chosen.removeAll { $0.id == computer.id }
            if shown { chosen.append(computer) }
        case .added:
            if !chosen.contains(where: { $0.id == computer.id }) { chosen.append(computer) }
        }
        update()
    }

    /// For ones typed in by hand; the others leave the list by themselves.
    func remove(_ computer: RemoteComputer) {
        chosen.removeAll { $0.id == computer.id }
        hidden.remove(computer.choiceKey)
        update()
    }

    func add(_ text: String) -> Bool {
        guard let target = RemoteComputer.validTarget(text) else { return false }
        if let twin = tailscale.first(where: { $0.target.lowercased() == target.lowercased() || $0.address?.lowercased() == target.lowercased() }) {
            setShown(twin, true)
            return true
        }
        let name = target.split(separator: "@").last.map(String.init) ?? target
        setShown(RemoteComputer(target: target, name: name, source: .added), true)
        return true
    }

    private func update() {
        // The same computer can be on both networks; Tailscale works from anywhere, so it wins.
        let names = Set(tailscale.filter { $0.online && isShown($0) }.map { $0.name.lowercased() })
        let others = nearby.filter { n in !names.contains(n.name.lowercased()) && !chosen.contains { $0.id == n.id } }
        let picked = chosen.filter { c in !tailscale.contains { $0.id == c.id } }
        let all = tailscale + picked + others.filter { o in !tailscale.contains { $0.id == o.id } }
        if all != known { known = all }

        let wanted = all.filter { isShown($0) && $0.online }
        let now = wanted.map { computer -> Entry in
            var entry = entries.first { $0.id == computer.id } ?? Entry(computer: computer)
            entry.computer = computer
            return entry
        }
        if now != entries { entries = now }
        for (id, connection) in connections where !wanted.contains(where: { $0.id == id }) {
            connection.stop()
            connections[id] = nil
        }
        if panelOpen { wanted.forEach(connect) }
    }

    // MARK: Connections

    private func connect(_ computer: RemoteComputer) {
        guard panelOpen, connections[computer.id] == nil, retries[computer.id] == nil, !gaveUp.contains(computer.id),
              computer.source != .tailscale || tailscaleChecked, entries.contains(where: { $0.id == computer.id }) else { return }
        let id = computer.id
        let connection = RemoteConnection(computer: computer) { [weak self] reading in
            MainActor.assumeIsolated { self?.change(id) { $0.reading = reading; $0.problem = nil; $0.live = true } }
        } onEnd: { [weak self] error in
            MainActor.assumeIsolated { self?.failed(id, error) }
        }
        connections[id] = connection
        do { try connection.start() } catch { failed(id, error.localizedDescription) }
    }

    private func failed(_ id: String, _ why: String) {
        connections[id] = nil
        change(id) { $0.problem = RemoteReading.explain(why); $0.live = false }
        guard panelOpen else { return }
        if RemoteReading.isPermanent(why) { gaveUp.insert(id); return }
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            retries[id] = nil
            if let entry = entries.first(where: { $0.id == id }) { connect(entry.computer) }
        }
        retries[id] = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: retry)
    }

    private func change(_ id: String, _ edit: (inout Entry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        var entry = entries[i]
        edit(&entry)
        if entry != entries[i] { entries[i] = entry }
    }

    // MARK: Looking around the local network (only while Settings is open)

    func search() {
        findTailscaleComputers()
        guard browser == nil else { return }
        let new = NetServiceBrowser()
        new.delegate = self
        new.searchForServices(ofType: "_ssh._tcp.", inDomain: "local.")
        browser = new
    }

    func stopSearching() {
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        services.forEach { $0.delegate = nil; $0.stop() }
        services = []
        nearby = []
        update()
    }

    private func found(_ service: NetService) {
        guard let host = service.hostName, services.contains(service) else { return }
        let address = host.hasSuffix(".") ? String(host.dropLast()) : host
        let own = (SCDynamicStoreCopyLocalHostName(nil) as String? ?? "") + ".local"
        guard address.lowercased() != own.lowercased(), let target = RemoteComputer.validTarget(address) else { return }
        nearby.removeAll { $0.id == target.lowercased() }
        nearby.append(RemoteComputer(target: target, name: service.name, source: .network, port: service.port == 22 ? nil : service.port))
        nearby.sort { $0.name.lowercased() < $1.name.lowercased() }
        update()
    }
}

extension RemoteComputers: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            services.append(service)
            service.delegate = self
            service.resolve(withTimeout: 5)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            services.removeAll { $0 == service }
            nearby.removeAll { $0.name == service.name }
            update()
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated { found(sender) }
    }
}
