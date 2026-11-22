import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration
import CoreWLAN
import PulseSensorsC

private let hostPort = mach_host_self()

// MARK: - sysctl helpers

func sysctlValue<T>(_ name: String, _ type: T.Type) -> T? {
    let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { value.deallocate() }
    var size = MemoryLayout<T>.size
    guard sysctlbyname(name, value, &size, nil, 0) == 0 else { return nil }
    return value.pointee
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

// MARK: - CPU

struct CPUReading {
    var total: Double = 0      // 0...1
    var user: Double = 0
    var system: Double = 0
    var perCore: [Double] = []
    var load1: Double = 0
}

final class CPUSensor {
    private var previous: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []

    func read() -> CPUReading {
        var count: natural_t = 0
        var infoPtr: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &count, &infoPtr, &infoCount) == KERN_SUCCESS,
              let info = infoPtr else { return CPUReading() }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }

        var current: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []
        for i in 0..<Int(count) {
            let base = Int(CPU_STATE_MAX) * i
            current.append((
                UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
            ))
        }
        defer { previous = current }
        guard previous.count == current.count else { return CPUReading(perCore: Array(repeating: 0, count: current.count)) }

        var reading = CPUReading()
        var tUser = 0.0, tSys = 0.0, tAll = 0.0
        for (now, before) in zip(current, previous) {
            let user = Double(now.user &- before.user) + Double(now.nice &- before.nice)
            let sys = Double(now.system &- before.system)
            let idle = Double(now.idle &- before.idle)
            let all = user + sys + idle
            reading.perCore.append(all > 0 ? (user + sys) / all : 0)
            tUser += user; tSys += sys; tAll += all
        }
        if tAll > 0 {
            reading.user = tUser / tAll
            reading.system = tSys / tAll
            reading.total = (tUser + tSys) / tAll
        }
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) > 0 { reading.load1 = loads[0] }
        return reading
    }
}

// MARK: - Memory

enum MemoryPressure: Int { case normal = 1, warning = 2, critical = 4 }

struct MemoryReading {
    var total: UInt64 = 0
    var app: UInt64 = 0
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    var swapUsed: UInt64 = 0
    var pressure: MemoryPressure = .normal
    var used: UInt64 { app + wired + compressed }
    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

final class MemorySensor {
    private let total = sysctlValue("hw.memsize", UInt64.self) ?? 0

    func read() -> MemoryReading {
        var r = MemoryReading(total: total)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            r.app = UInt64(stats.internal_page_count &- stats.purgeable_count) * page
            r.wired = UInt64(stats.wire_count) * page
            r.compressed = UInt64(stats.compressor_page_count) * page
        }
        if let swap = sysctlValue("vm.swapusage", xsw_usage.self) { r.swapUsed = swap.xsu_used }
        if let level = sysctlValue("kern.memorystatus_vm_pressure_level", Int32.self) {
            r.pressure = MemoryPressure(rawValue: Int(level)) ?? .normal
        }
        return r
    }
}

// MARK: - Network

struct NetworkReading {
    var downPerSec: Double = 0   // bytes/s
    var upPerSec: Double = 0
    var downDelta: UInt64 = 0     // bytes since last read
    var upDelta: UInt64 = 0
    var interfaceKind: String = "Offline"
    var ipAddress: String = "—"
}

final class NetworkSensor {
    private var last: (down: UInt64, up: UInt64, time: TimeInterval)?
    private let ignoredPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap", "ipsec", "vmenet"]
    private var lastInfoCheck: TimeInterval = 0
    /// Interface index → whether it counts toward totals. Name lookups cost a syscall each, so cache them
    /// and clear once a minute in case an index gets reused by a different interface.
    private var countsIndex: [UInt16: Bool] = [:]
    private var lastIndexReset: TimeInterval = 0
    private var cachedKind = "Offline"
    private var cachedIP = "—"

    func read() -> NetworkReading {
        let (down, up) = totals()
        let now = ProcessInfo.processInfo.systemUptime
        var r = NetworkReading()
        if let last {
            let dt = max(now - last.time, 0.001)
            // Counters can reset when an interface goes away; treat that as zero traffic.
            r.downDelta = down >= last.down ? down - last.down : 0
            r.upDelta = up >= last.up ? up - last.up : 0
            r.downPerSec = Double(r.downDelta) / dt
            r.upPerSec = Double(r.upDelta) / dt
        }
        last = (down, up, now)

        if now - lastInfoCheck > 10 {
            lastInfoCheck = now
            refreshInterfaceInfo()
        }
        r.interfaceKind = cachedKind
        r.ipAddress = cachedIP
        return r
    }

    private func totals() -> (UInt64, UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return (0, 0) }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastIndexReset > 60 { lastIndexReset = now; countsIndex = [:] }

        var down: UInt64 = 0, up: UInt64 = 0
        buf.withUnsafeBytes { raw in
            var offset = 0
            var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                defer { offset += Int(hdr.ifm_msglen) }
                guard hdr.ifm_msglen > 0 else { offset = len; return }
                guard Int32(hdr.ifm_type) == RTM_IFINFO2,
                      offset + MemoryLayout<if_msghdr2>.size <= len else { continue }
                let msg = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                guard msg.ifm_flags & IFF_UP != 0, msg.ifm_flags & IFF_LOOPBACK == 0 else { continue }
                let counts: Bool
                if let cached = countsIndex[msg.ifm_index] {
                    counts = cached
                } else {
                    if if_indextoname(UInt32(msg.ifm_index), &nameBuf) != nil {
                        let name = String(cString: nameBuf)
                        counts = !ignoredPrefixes.contains(where: { name.hasPrefix($0) })
                    } else {
                        counts = false
                    }
                    countsIndex[msg.ifm_index] = counts
                }
                guard counts else { continue }
                down &+= msg.ifm_data.ifi_ibytes
                up &+= msg.ifm_data.ifi_obytes
            }
        }
        return (down, up)
    }

    private func refreshInterfaceInfo() {
        guard let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primary = global["PrimaryInterface"] as? String else {
            cachedKind = "Offline"; cachedIP = "—"; return
        }
        let wifiNames = CWWiFiClient.shared().interfaceNames() ?? []
        cachedKind = wifiNames.contains(primary) ? "Wi‑Fi" : "Ethernet"
        cachedIP = ipv4Address(of: primary) ?? "—"
    }

    private func ipv4Address(of interface: String) -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == interface else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}

// MARK: - Disk

struct DiskReading {
    var total: Int64 = 0
    var available: Int64 = 0
    var readPerSec: Double = 0
    var writePerSec: Double = 0
    var used: Int64 { max(total - available, 0) }
    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

final class DiskSensor {
    private var last: (read: UInt64, write: UInt64, time: TimeInterval)?
    private var lastCapacityCheck: TimeInterval = -1000
    private var lastPurgeableCheck: TimeInterval = -1000
    private var capacity: (Int64, Int64) = (0, 0)
    /// Space macOS can free on demand (caches, purgeable files): Finder counts it as free.
    private var purgeable: Int64 = 0

    func read() -> DiskReading {
        let now = ProcessInfo.processInfo.systemUptime
        // The Finder-style "important usage" free space costs 8–26 ms (it sizes purgeable data), while
        // the plain free space is ~free. Measure the purgeable gap every 5 minutes and apply it to the
        // cheap value every 30 seconds.
        if now - lastCapacityCheck > 30 {
            lastCapacityCheck = now
            var url = URL(fileURLWithPath: "/")
            url.removeAllCachedResourceValues()
            let refreshPurgeable = now - lastPurgeableCheck > 300
            var keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
            if refreshPurgeable { keys.insert(.volumeAvailableCapacityForImportantUsageKey) }
            if let v = try? url.resourceValues(forKeys: keys) {
                let basic = Int64(v.volumeAvailableCapacity ?? 0)
                if refreshPurgeable, let important = v.volumeAvailableCapacityForImportantUsage {
                    lastPurgeableCheck = now
                    purgeable = max(important - basic, 0)
                }
                capacity = (Int64(v.volumeTotalCapacity ?? 0), basic + purgeable)
            }
        }
        var r = DiskReading(total: capacity.0, available: capacity.1)
        let (rd, wr) = ioTotals()
        if let last {
            let dt = max(now - last.time, 0.001)
            r.readPerSec = rd >= last.read ? Double(rd - last.read) / dt : 0
            r.writePerSec = wr >= last.write ? Double(wr - last.write) / dt : 0
        }
        last = (rd, wr, now)
        return r
    }

    /// Storage drivers, found once a minute instead of every tick (drives rarely come and go).
    private var drivers: [io_object_t] = []
    private var lastDriverScan: TimeInterval = -1000

    deinit { drivers.forEach { IOObjectRelease($0) } }

    private func ioTotals() -> (UInt64, UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastDriverScan > 60 {
            lastDriverScan = now
            drivers.forEach { IOObjectRelease($0) }
            drivers = []
            var iter: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS {
                while case let svc = IOIteratorNext(iter), svc != 0 { drivers.append(svc) }   // keep the +1 reference
                IOObjectRelease(iter)
            }
        }
        var rd: UInt64 = 0, wr: UInt64 = 0
        for svc in drivers {
            if let stats = IORegistryEntryCreateCFProperty(svc, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] {
                rd &+= (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                wr &+= (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }
        }
        return (rd, wr)
    }
}

// MARK: - Battery

struct BatteryReading {
    var present = false
    var percent: Double = 0          // 0...1
    var charging = false
    var onAC = false
    var minutesRemaining: Int?       // to empty, or to full when charging
    var health: Double?              // 0...1
    var cycles: Int?
}

final class BatterySensor {
    private var lastHealthCheck: TimeInterval = -1000
    private var health: Double?
    private var cycles: Int?

    func read() -> BatteryReading {
        var r = BatteryReading()
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return r }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  d["Type"] as? String == "InternalBattery",
                  d["Is Present"] as? Bool ?? true else { continue }
            r.present = true
            let cur = d["Current Capacity"] as? Double ?? 0
            let max = d["Max Capacity"] as? Double ?? 100
            r.percent = max > 0 ? cur / max : 0
            r.charging = d["Is Charging"] as? Bool ?? false
            r.onAC = d["Power Source State"] as? String == "AC Power"
            let key = r.charging ? "Time to Full Charge" : "Time to Empty"
            if let mins = d[key] as? Int, mins > 0, (r.charging || !r.onAC) { r.minutesRemaining = mins }
        }
        guard r.present else { return r }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHealthCheck > 300 {
            lastHealthCheck = now
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if svc != 0 {
                func prop(_ k: String) -> Int? {
                    (IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
                }
                if let raw = prop("AppleRawMaxCapacity"), let design = prop("DesignCapacity"), design > 0 {
                    health = min(Double(raw) / Double(design), 1)
                }
                cycles = prop("CycleCount")
                IOObjectRelease(svc)
            }
        }
        r.health = health
        r.cycles = cycles
        return r
    }
}

// MARK: - Temperature

final class TemperatureSensor {
    private var lastRead: TimeInterval = -100
    private var cached: Double?

    /// Sampled at most every 5 seconds — temperature changes slowly. `force` skips the wait (panel just opened).
    func read(force: Bool = false) -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        if force || now - lastRead >= 5 {
            lastRead = now
            let t = pulse_cpu_temperature()
            cached = t > 0 ? t : nil
        }
        return cached
    }
}

// MARK: - Processes

struct ProcessGroup: Identifiable {
    var id: String { name }
    var name: String
    var cpu: Double        // percent of one core, like Activity Monitor
    var memory: UInt64     // bytes
    var isSystem: Bool     // owned by macOS (root or a system account), not the logged-in user
}

/// Per-process CPU and memory, grouped by app.
///
/// The user's own processes are read directly with proc_pid_rusage (physical footprint, matching
/// Activity Monitor). Processes owned by root/system accounts (WindowServer, mds, etc.) are denied to
/// unprivileged apps, so those are filled in from Apple's setuid-root /bin/ps (resident memory,
/// cumulative CPU time). kernel_task isn't listed by ps; its time shows up as "System" CPU.
///
/// All work runs on a private serial queue; results are delivered on the main queue.
final class ProcessSensor {
    private struct Entry { var name: String; var identity: String; var cpuTime: UInt64; var isSystem: Bool }
    private var entries: [pid_t: Entry] = [:]
    private var lastTime: UInt64 = 0
    private let queue = DispatchQueue(label: "com.cernvo.pulse.processes", qos: .utility)
    private let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    func reset() {
        queue.async { self.entries = [:]; self.lastTime = 0 }
    }

    func sample(_ done: @escaping ([ProcessGroup]) -> Void) {
        queue.async {
            let groups = self.read()
            DispatchQueue.main.async { done(groups) }
        }
    }

    private func read() -> [ProcessGroup] {
        let now = mach_absolute_time()
        let wall = Double(now &- lastTime) * Double(timebase.numer) / Double(timebase.denom)
        let firstPass = lastTime == 0
        lastTime = now

        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let n = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        guard n > 0 else { return [] }

        var groups: [String: ProcessGroup] = [:]
        var next: [pid_t: Entry] = [:]
        var unreadable: [pid_t] = []

        func record(pid: pid_t, identity: String, path: () -> String, cpuTime: UInt64, memory: UInt64, isSystem: Bool) {
            var entry: Entry
            if let old = entries[pid], old.identity == identity {
                entry = old
            } else {
                entry = Entry(name: Self.displayName(path: path(), pid: pid), identity: identity, cpuTime: cpuTime, isSystem: isSystem)
            }
            let cpuDelta = cpuTime >= entry.cpuTime ? cpuTime - entry.cpuTime : 0
            entry.cpuTime = cpuTime
            next[pid] = entry

            let pct = (firstPass || wall <= 0) ? 0 : Double(cpuDelta) / wall * 100
            var g = groups[entry.name] ?? ProcessGroup(name: entry.name, cpu: 0, memory: 0, isSystem: true)
            g.cpu += pct
            g.memory += memory
            g.isSystem = g.isSystem && entry.isSystem
            groups[entry.name] = g
        }

        // 1. The user's own processes: direct, accurate.
        for pid in pids.prefix(n) where pid > 0 {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) == 0
                }
            }
            guard ok else { unreadable.append(pid); continue }
            let cpuTime = (info.ri_user_time &+ info.ri_system_time) * timebase.numer / timebase.denom
            record(pid: pid, identity: "\(info.ri_proc_start_abstime)", path: { Self.path(of: pid) },
                   cpuTime: cpuTime, memory: info.ri_phys_footprint, isSystem: false)
        }

        // 2. System-owned processes: via /bin/ps, asked only about those pids (~14 ms vs ~50 ms for all).
        if !unreadable.isEmpty {
            for row in Self.runPS(pids: unreadable) {
                record(pid: row.pid, identity: row.path, path: { row.path },
                       cpuTime: UInt64(row.cpuSeconds * 1_000_000_000), memory: row.rssBytes, isSystem: true)
            }
        }

        entries = next
        return Array(groups.values)
    }

    private struct PSRow { var pid: pid_t; var rssBytes: UInt64; var cpuSeconds: Double; var path: String }

    private static func runPS(pids: [pid_t]) -> [PSRow] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-o", "pid=,rss=,time=,comm=", "-p", pids.map(String.init).joined(separator: ",")]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        // Native Swift string: String(data:encoding:) gives an NSString-backed one that's ~10× slower to split.
        let text = String(decoding: data, as: UTF8.self)

        var rows: [PSRow] = []
        for line in text.split(separator: "\n") {
            // comm is last and may contain spaces, so split only the first three columns off.
            let cols = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard cols.count == 4, let pid = pid_t(cols[0]), let rss = UInt64(cols[1]),
                  let secs = parseCPUTime(cols[2]) else { continue }
            rows.append(PSRow(pid: pid, rssBytes: rss * 1024, cpuSeconds: secs, path: String(cols[3])))
        }
        return rows
    }

    /// ps "time": "0:00.01", "170:49.95", "1:02:03.45" or "2-01:02:03.45".
    static func parseCPUTime(_ s: Substring) -> Double? {
        var days = 0.0
        var rest = s
        if let dash = s.firstIndex(of: "-") {
            days = Double(s[..<dash]) ?? 0
            rest = s[s.index(after: dash)...]
        }
        var total = 0.0
        for part in rest.split(separator: ":") {
            guard let v = Double(part) else { return nil }
            total = total * 60 + v
        }
        return total + days * 86_400
    }

    private static func path(of pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 { return String(cString: buf) }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, UInt32(name.count))
        return String(cString: name)
    }

    /// Groups helper processes under their app: ".../Google Chrome.app/.../Helper" → "Google Chrome".
    private static func displayName(path: String, pid: pid_t) -> String {
        if path.isEmpty { return "pid \(pid)" }
        if let app = path.components(separatedBy: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(app.dropLast(4))
        }
        return (path as NSString).lastPathComponent
    }
}

// MARK: - System info

enum SystemInfo {
    static let chip = sysctlString("machdep.cpu.brand_string") ?? "Mac"
    static let computerName = Host.current().localizedName ?? "This Mac"

    static var uptime: TimeInterval {
        guard let boot = sysctlValue("kern.boottime", timeval.self) else { return 0 }
        return Date().timeIntervalSince1970 - Double(boot.tv_sec)
    }
}
