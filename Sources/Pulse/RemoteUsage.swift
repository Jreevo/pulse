import Foundation

/// Another computer Pulse can ask for its usage over SSH.
struct RemoteComputer: Codable, Equatable, Identifiable {
    enum Source: String, Codable { case tailscale, network, added }
    /// What's handed to `ssh`: a host, an entry in ~/.ssh/config, or user@host.
    var target: String
    var name: String
    var source: Source
    var online = true
    /// Where to really connect when `target` is only a ~/.ssh/config entry used for its user name and key.
    var address: String?
    var port: Int?
    /// Tailscale's own ID, which survives renaming.
    var node: String?
    /// User names are case-sensitive, host names aren't.
    var id: String {
        guard let at = target.firstIndex(of: "@") else { return target.lowercased() }
        return target[...at] + target[at...].dropFirst().lowercased()
    }
    var choiceKey: String { node.map { "tailscale:" + $0 } ?? id }

    var detail: String {
        switch source {
        case .tailscale: online ? "Tailscale" : "Tailscale, offline"
        case .network: "Local network, \(target)" + (port.map { " port \($0)" } ?? "")
        case .added: target
        }
    }

    /// Nil unless it's a plain host or user@host. Anything starting with "-" would be read as an ssh option.
    static func validTarget(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.range(of: #"^([A-Za-z0-9_][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9.:_-]*$"#, options: .regularExpression) == nil ? nil : t
    }
}

struct RemoteReading: Equatable {
    var cpu: Double         // 0...1
    var memoryUsed: UInt64
    var memoryTotal: UInt64
    var diskFree: UInt64
    var memoryFraction: Double { memoryTotal > 0 ? Double(memoryUsed) / Double(memoryTotal) : 0 }

    /// Parses one line printed by `script`: "PULSE1 <cpu %> <memory used> <memory total> <disk free>" (bytes).
    init?(line: String) {
        let parts = line.split(separator: " ")
        guard parts.count == 5, parts[0] == "PULSE1", let percent = Double(parts[1]), (0...100).contains(percent),
              let used = UInt64(parts[2]), let total = UInt64(parts[3]), total > 0, let free = UInt64(parts[4]) else { return nil }
        cpu = percent / 100
        memoryUsed = min(used, total)
        memoryTotal = total
        diskFree = free
    }

    /// Runs on the other computer; nothing is installed or written there. Prints a line about every 3 seconds
    /// with tools every Mac or Linux has. Ends by itself once the connection closes, or after an hour in case
    /// the other side never notices (Pulse then reconnects).
    /// Memory is counted the same way as MemorySensor.
    static let script = """
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
    case $(uname -s) in
    Darwin)
      page=$(sysctl -n hw.pagesize); total=$(sysctl -n hw.memsize)
      n=0
      { iostat -n 0 -w 1 -c 2; iostat -n 0 -w 3 -c 1200; } | while read -r us sy id rest; do
        case $us in ''|*[!0-9]*) continue;; esac
        n=$((n + 1)); case $n in 1|3) continue;; esac  # each iostat starts with the average since startup
        used=$(vm_stat | awk -v p="$page" '/Anonymous pages/{a=$NF} /Pages purgeable/{u=$NF} /wired down/{w=$NF} /occupied by compressor/{c=$NF} END{if(a>0 && w>0) printf "%.0f", (a-u+w+c)*p}')
        free=$({ df -k /System/Volumes/Data 2>/dev/null || df -k /; } | awk 'NR==2{printf "%.0f", $4*1024}')
        echo "PULSE1 $((100 - id)) $used $total $free" || exit 0
      done;;
    Linux)
      [ -r /proc/stat ] && [ -r /proc/meminfo ] || { echo pulse-unsupported >&2; exit 1; }
      cpu() { awk '/^cpu /{t=0; for(i=2;i<=9;i++) t+=$i; printf "%.0f %.0f", t, $5+$6}' /proc/stat; }
      set -- $(cpu); wait=1; n=0
      while [ $n -lt 1200 ] && sleep $wait; do
        n=$((n + 1)); wait=3; t=$1; i=$2; set -- $(cpu)
        load=$(awk -v t="$(($1 - t))" -v i="$(($2 - i))" 'BEGIN{v=t>0?100*(t-i)/t:0; if(v<0)v=0; if(v>100)v=100; printf "%.1f", v}')
        mem=$(awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if(t>0 && a>0) printf "%.0f %.0f", (t-a)*1024, t*1024}' /proc/meminfo)
        free=$(df -kP / | awk 'NR==2{printf "%.0f", $4*1024}')
        echo "PULSE1 $load $mem $free" || exit 0
      done;;
    *) echo pulse-unsupported >&2;;
    esac

    """

    /// Trying again by itself can't fix these; reopening the panel tries once more.
    static func isPermanent(_ error: String) -> Bool {
        let e = error.lowercased()
        return ["identification has changed", "host key verification failed", "permission denied", "too many authentication", "pulse-unsupported"]
            .contains { e.contains($0) }
    }

    /// Turns ssh's error text into something to act on.
    static func explain(_ error: String) -> String {
        let e = error.lowercased()
        if e.contains("identification has changed") || e.contains("host key verification failed") {
            return "Its identity doesn't match what this Mac saved, so Pulse didn't connect."
        }
        if e.contains("permission denied") || e.contains("too many authentication") {
            return "Sign-in refused. Set up this Mac's SSH key there. If your user name there is different, add it in Settings as name@computer."
        }
        if e.contains("connection refused") { return "Turn on Remote Login (SSH) there. On a Mac it's in System Settings > General > Sharing." }
        if e.contains("pulse-unsupported") { return "Pulse can only read Macs and Linux computers." }
        if e.contains("no readings") { return "Connected, but it isn't sending readings." }
        return "Not reachable right now."
    }
}

/// Finds this Tailscale account's other computers.
enum Tailscale {
    private struct Status: Decodable {
        struct Node: Decodable {
            var ID: String?
            var HostName: String, DNSName: String, OS: String, UserID: Int, Online: Bool?
        }
        var BackendState: String?
        var `Self`: Node
        var Peer: [String: Lossy]?
        /// One odd entry shouldn't lose the whole list.
        struct Lossy: Decodable {
            var node: Node?
            init(from decoder: Decoder) throws { node = try? Node(from: decoder) }
        }
    }

    /// Only computers of the same owner: a tailnet can also contain ones shared by other people.
    static func computers(from json: Data, sshHosts: Set<String>) -> [RemoteComputer] {
        guard let status = try? JSONDecoder().decode(Status.self, from: json), status.BackendState == "Running" else { return [] }
        return (status.Peer ?? [:]).values.compactMap(\.node)
            .filter { ["macOS", "linux"].contains($0.OS) && $0.UserID == status.`Self`.UserID }
            .compactMap { node in
                let full = node.DNSName.hasSuffix(".") ? String(node.DNSName.dropLast()) : node.DNSName
                let short = full.split(separator: ".").first.map(String.init) ?? full
                // An entry in ~/.ssh/config carries the right user name and key.
                // The address still comes from Tailscale, since that entry could point somewhere else.
                let listed = sshHosts.contains(short.lowercased())
                guard let address = RemoteComputer.validTarget(full), let target = RemoteComputer.validTarget(listed ? short : full) else { return nil }
                return RemoteComputer(target: target, name: node.HostName, source: .tailscale, online: node.Online ?? false, address: address, node: node.ID)
            }
            .sorted { ($0.name.lowercased(), $0.target) < ($1.name.lowercased(), $1.target) }
    }

    static func sshHosts(config: String) -> Set<String> {
        Set(config.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            let words = line.prefix { $0 != "#" }.split(whereSeparator: { " \t=".contains($0) }).map { $0.lowercased() }
            guard words.first == "host" else { return [] }
            return words.dropFirst().filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
        })
    }

    static func status() -> Data? {
        let places = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let tool = places.first(where: FileManager.default.isExecutableFile) else { return nil }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["status", "--json"]
        // Without this the app's own binary would try to open Tailscale's window instead.
        process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        // Killing it also closes the pipe, which ends the read below.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}

/// One `ssh` process that keeps reporting until it's stopped. Use from the main queue; callbacks arrive there too.
final class RemoteConnection {
    private let process = Process()
    private let output = Pipe(), errors = Pipe(), input = Pipe()
    private let onReading: (RemoteReading) -> Void, onEnd: (String) -> Void
    private let parser = LineParser(), errorText = ErrorTail()
    private var ended = false
    private var watchdog: DispatchWorkItem?

    /// Everything in ~/.ssh/config that could redirect, share or background this connection is overridden;
    /// what's left of it (user, key, port) is what Pulse wants.
    static func arguments(for computer: RemoteComputer) -> [String] {
        var options = [
            "BatchMode=yes",   // never asks for anything
            "ConnectTimeout=8", "ServerAliveInterval=5", "ServerAliveCountMax=2", "LogLevel=ERROR",
            // Remembers a computer the first time and refuses if its identity ever changes.
            "StrictHostKeyChecking=accept-new", "UserKnownHostsFile=~/.ssh/known_hosts",
            "ControlMaster=no", "ControlPath=none", "ControlPersist=no",
            "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "Tunnel=no", "PermitLocalCommand=no",
            "RemoteCommand=none", "SessionType=default", "StdinNull=no", "ForkAfterAuthentication=no", "RequestTTY=no",
        ]
        if let address = computer.address { options += ["HostName=\(address)", "HostKeyAlias=\(address)", "ProxyCommand=none"] }
        let port = computer.port.map { ["-p", String($0)] } ?? []
        return options.flatMap { ["-o", $0] } + port + ["--", computer.target, "/bin/sh -s"]
    }

    init(computer: RemoteComputer, onReading: @escaping (RemoteReading) -> Void, onEnd: @escaping (String) -> Void) {
        self.onReading = onReading
        self.onEnd = onEnd
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.arguments(for: computer)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Parsed right here rather than queued, so a flood slows the sender down instead of filling memory.
        output.fileHandleForReading.readabilityHandler = { [weak self, parser] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            guard let reading = parser.latest(in: data) else { return }
            DispatchQueue.main.async { self?.received(reading) }
        }
        errors.fileHandleForReading.readabilityHandler = { [errorText] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            errorText.add(data)
        }
        process.terminationHandler = { [weak self, errorText] _ in
            // A moment for the last error text to arrive.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self?.end(errorText.text) }
        }
    }

    func start() throws {
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // The script starts once this end is closed. If ssh already failed, `onEnd` says why.
        try? input.fileHandleForWriting.write(contentsOf: Data(RemoteReading.script.utf8))
        try? input.fileHandleForWriting.close()
        expectReading()
    }

    func stop() {
        ended = true
        watchdog?.cancel()
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func received(_ reading: RemoteReading) {
        guard !ended else { return }
        expectReading()
        onReading(reading)
    }

    /// Old numbers must not look current, so silence counts as a failure.
    private func expectReading() {
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.end("no readings") }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    private func end(_ error: String) {
        guard !ended else { return }
        stop()
        onEnd(error)
    }

    /// Finds readings in whatever pieces the output arrives in. Only used from the read handler.
    final class LineParser: @unchecked Sendable {
        private var rest = Data()
        private var last = -Double.infinity

        /// The newest reading in this piece, at most one per second.
        func latest(in data: Data, now: Double = ProcessInfo.processInfo.systemUptime) -> RemoteReading? {
            var lines = (rest + data).split(separator: 10, omittingEmptySubsequences: false)
            rest = lines.popLast().map { $0.count > 4096 ? Data() : Data($0) } ?? Data()
            guard now - last >= 1 else { return nil }
            for line in lines.reversed() where line.count < 200 {
                if let reading = RemoteReading(line: String(decoding: line, as: UTF8.self)) { last = now; return reading }
            }
            return nil
        }
    }

    private final class ErrorTail: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ more: Data) { lock.withLock { data = Data((data + more).suffix(4096)) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }
}
