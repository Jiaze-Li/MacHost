import Foundation

struct Reading {
    let seconds: Int
    let container: Int64?
    let data: Int64?
    let objects: Int64?
    let swap: Int64?
    let pressure: Int32?
    var apfsQuery = "unsampled"
    var apfsMs = 0

    var complete: Bool {
        free != nil && (objects ?? -1) >= 0 && (swap ?? -1) >= 0 && [1, 2, 4].contains(pressure ?? 0)
    }

    var free: Int64? {
        guard let container, let data, min(container, data) >= 0 else { return nil }
        return min(container, data)
    }
}

extension Reading {
    static func apfsFree(_ plist: [String: Any], device: String) -> Int64? {
        func bytes(_ raw: Any?) -> Int64? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(n) else { return nil }
            return Int64(exactly: n)
        }
        if plist["Containers"] == nil {
            guard plist["DeviceIdentifier"] as? String == device,
                  let size = bytes(plist["APFSContainerSize"]), size > 0,
                  let free = bytes(plist["APFSContainerFree"]), (0...size).contains(free)
            else { return nil }
            return free
        }
        guard let containers = plist["Containers"] as? [[String: Any]] else { return nil }
        let matched = containers.filter { container in
            let volumes = container["Volumes"] as? [[String: Any]]
            return volumes?.contains { $0["DeviceIdentifier"] as? String == device } == true
        }
        guard matched.count == 1, let row = matched.first,
              let capacity = bytes(row["CapacityCeiling"]), capacity > 0 else { return nil }
        if let raw = row["CapacityFree"] {
            guard let free = bytes(raw), (0...capacity).contains(free) else { return nil }
            if let used = row["CapacityInUse"] {
                guard bytes(used) == capacity - free else { return nil }
            }
            return free
        }
        guard let used = bytes(row["CapacityInUse"]),
              (0...capacity).contains(used) else { return nil }
        return capacity - used
    }
}

extension Reading {
    typealias Query = ([String], Double, () -> Void) -> SystemTool.Reply?

    private static func containerFree(_ device: String, query: Query, outcome: inout String) -> Int64? {
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        func read(_ args: [String]) -> [String: Any]? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { outcome = "timeout"; return nil }
            var timedOut = false
            guard let result = query(args, remaining, { timedOut = true }) else {
                outcome = timedOut ? "timeout" : "tool"
                return nil
            }
            guard result.status == 0 else { outcome = "exit-\(result.status)"; return nil }
            guard let root = try? PropertyListSerialization.propertyList(from: result.data, format: nil) as? [String: Any]
            else { outcome = "plist"; return nil }
            return root
        }
        guard let info = read(["/usr/sbin/diskutil", "info", "-plist", "/System/Volumes/Data"]) else { return nil }
        guard info["DeviceIdentifier"] as? String == device else { outcome = "device"; return nil }
        // Only missing fields justify an older API. Never retry a timeout or contradictory reading.
        let fallback = info["APFSContainerFree"] == nil || info["APFSContainerSize"] == nil
        let free: Int64?
        if fallback {
            guard let list = read(["/usr/sbin/diskutil", "apfs", "list", "-plist"]) else { return nil }
            guard list["Containers"] != nil else { outcome = "capacity"; return nil }
            free = apfsFree(list, device: device)
        } else {
            free = apfsFree(info, device: device)
        }
        outcome = free == nil ? "capacity" : (fallback ? "list" : "ok")
        return free
    }

    static func sample(query: Query = { SystemTool.run($0, timeout: $1, onTimeout: $2) }) -> Reading {
        var outcome = "statfs"
        var elapsed = 0
        var fs = statfs()
        var container: Int64?, data: Int64?, objects: Int64?
        if statfs("/System/Volumes/Data", &fs) == 0 {
            let device = withUnsafeBytes(of: fs.f_mntfromname) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            outcome = "device"
            if device.hasPrefix("/dev/disk") {
                let start = ProcessInfo.processInfo.systemUptime
                container = containerFree(String(device.dropFirst(5)), query: query, outcome: &outcome)
                elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
            data = Int64(exactly: fs.f_bavail * UInt64(fs.f_bsize))
            if fs.f_files >= fs.f_ffree { objects = Int64(exactly: fs.f_files - fs.f_ffree) }
        }

        var swap = xsw_usage()
        var size = MemoryLayout.size(ofValue: swap)
        let swapOK = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
        var pressure: Int32 = 0
        size = MemoryLayout.size(ofValue: pressure)
        let pressureOK = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0
        return Reading(seconds: Int(ProcessInfo.processInfo.systemUptime), container: container,
                       data: data, objects: objects, swap: swapOK ? Int64(exactly: swap.xsu_used) : nil,
                       pressure: pressureOK ? pressure : nil, apfsQuery: outcome, apfsMs: elapsed)
    }

    var description: String {
        func gb(_ n: Int64?) -> String { n.map { String(format: "%.2f GB", Double($0)/1e9) } ?? "未知" }
        let state = pressure.flatMap { [1: "正常", 2: "警告", 4: "严重"][Int($0)] } ?? "未知"
        return "APFS 容器 \(gb(container)) · Data \(gb(data)) · 对象 \(objects.map(String.init) ?? "未知") · swap \(gb(swap)) · 内存压力 \(state)"
    }
}

// One ledger per scheduling service. A standalone check never promises a reservation.
final class Admission: @unchecked Sendable {
    private let mutex = NSLock()
    private var reservations = [String: Int64]()

    private var paused = false

    func finish(_ id: String, exitConfirmed: Bool) {
        mutex.withLock {
            if !exitConfirmed { paused = true }
            else { reservations.removeValue(forKey: id) }
        }
    }

    var reservationCount: Int { mutex.withLock { reservations.count } }

    func reserve(_ id: String, _ before: Reading, _ now: Reading, bytes: Int64) -> Result {
        mutex.withLock {
            guard !id.isEmpty, reservations[id] == nil, bytes > 0 else { return .denied }
            let (total, overflow) = reservations.values.reduce(0, +).addingReportingOverflow(bytes)
            guard !overflow else { return .capacity }
            let result = evaluate(before, now, bytes: total, heavy: false)
            if result == .allow { reservations[id] = bytes }
            return result
        }
    }
    enum Result: String { case allow, isolationRequired, unknown, denied, locked, capacity, pressure, growth }

    func check(_ before: Reading, _ now: Reading, bytes: Int64, heavy: Bool) -> Result {
        mutex.withLock { evaluate(before, now, bytes: bytes, heavy: heavy) }
    }

    private func evaluate(_ before: Reading, _ now: Reading, bytes: Int64, heavy: Bool) -> Result {
        if paused { return .locked }
        if heavy { return .isolationRequired }
        guard let free = now.free, before.free != nil, bytes > 0,
              before.seconds >= 0, now.seconds > before.seconds, now.seconds - before.seconds <= 60
        else { return .unknown }
        for sample in [before, now] {
            guard let p = sample.pressure, [1, 2, 4].contains(p),
                  let swap = sample.swap, swap >= 0, let count = sample.objects, count >= 0 else { return .unknown }
            if p != 1 { return .pressure }
        }
        let elapsed = Double(now.seconds - before.seconds)
        if let initial = before.free, Double(initial - free) * 60 >= elapsed * 1e9 { return .growth }
        if let a = before.swap, let b = now.swap, Double(b - a) * 60 >= elapsed * 500_000_000 { return .growth }
        if let a = before.objects, let b = now.objects, Double(b - a) * 60 >= elapsed * 50_000 { return .growth }
        return free - bytes > Level.limit ? .allow : .capacity
    }
}

struct Activity {
    struct Counter {
        let pid: Int32
        let born: UInt64
        let bytes: UInt64
    }

    struct Key: Hashable { let pid: Int32, born: UInt64 }

    private var previous: [Int32: Counter] = [:]
    private var previousTime: UInt64?
    mutating func update(_ counters: [Counter]) -> Counter? { advance(counters).leader }

    // A process started since the last round counts in full. One that was unreadable then only sets a baseline.
    mutating func advance(_ counters: [Counter], at time: UInt64 = mach_absolute_time())
        -> (leader: Counter?, deltas: [Key: Int64]) {
        var latest: [Int32: Counter] = [:]
        var leader: Counter?
        var deltas: [Key: Int64] = [:]
        for counter in counters {
            latest[counter.pid] = counter
            let key = Key(pid: counter.pid, born: counter.born)
            guard let old = previous[counter.pid], old.born == counter.born else {
                if let previousTime, counter.born >= previousTime {
                    deltas[key] = Int64(clamping: counter.bytes)
                }
                continue
            }
            guard counter.bytes > old.bytes else { continue }
            let delta = counter.bytes - old.bytes
            deltas[key] = Int64(clamping: delta)
            if delta > leader?.bytes ?? 0 {
                leader = Counter(pid: counter.pid, born: counter.born, bytes: delta)
            }
        }
        previous = latest
        previousTime = time
        return (leader, deltas)
    }
}

extension Activity {
    static func everyProcess(_ ids: inout [Int32]) -> Int32 {
        proc_listallpids(&ids, Int32(ids.count * MemoryLayout<Int32>.stride))
    }

    private static func readCounter(_ pid: Int32) -> Counter? {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard ok == 0 else { return nil }
        return Counter(pid: pid, born: info.ri_proc_start_abstime, bytes: info.ri_logical_writes)
    }

    // Incomplete when the list or the 40 ms budget cut processes off.
    func counters(_ list: (inout [Int32]) -> Int32) -> ([Counter], complete: Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.04
        var pids = [Int32](repeating: 0, count: 2048)
        let n = list(&pids)
        var counters: [Counter] = []
        for pid in pids.prefix(max(0, Int(n))) where pid > 0 {
            if ProcessInfo.processInfo.systemUptime >= deadline { return (counters, false) }
            if let counter = Self.readCounter(pid) { counters.append(counter) }
        }
        return (counters, n > 0 && Int(n) < pids.count)
    }

    mutating func sample(list: (inout [Int32]) -> Int32 = Activity.everyProcess) -> String {
        Self.describe(update(counters(list).0))
    }

    static func name(_ pid: Int32) -> String {
        var label = [CChar](repeating: 0, count: 128)
        guard proc_name(pid, &label, UInt32(label.count)) > 0 else { return "unknown" }
        let safe = label.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }.map {
            (33...126).contains($0) && $0 != 61 ? $0 : 95
        }
        return String(decoding: safe, as: UTF8.self)
    }

    static func describe(_ top: Counter?) -> String {
        guard let top else { return "writer=unknown" }
        let label = name(top.pid)
        guard label != "unknown", readCounter(top.pid)?.born == top.born else { return "writer=unknown" }
        return "writer=\(top.pid) name=\(label) born=\(top.born) logicalDelta=\(top.bytes)"
    }
}

// One in-flight observation at most. Only a completed, recent result can be logged.
final class WriterProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var latest: (Double, String)?
    private let collect: (Bool) -> String
    private var reset = true

    init(collect: @escaping () -> String) { self.collect = { _ in collect() } }

    // Renewed by every reading that still demands a stop. Lasts longer than one reading can take:
    // diskutil may stall for six seconds exactly when the disk is busiest.
    static let permission = 10.0
    private var armedAt = -Double.infinity
    private var notes: [String] = []

    init(tools: Investigator.Tools = .init()) {
        var investigator = Investigator(tools: tools)
        weak var owner: WriterProbe?
        collect = { fresh in
            if fresh { investigator = Investigator(tools: tools) }
            return investigator.round(armed: { owner?.armed ?? false }, note: { owner?.add($0) })
        }
        owner = self
    }

    var armed: Bool {
        lock.withLock { ProcessInfo.processInfo.systemUptime - armedAt <= Self.permission }
    }
    private func add(_ note: String) {
        lock.withLock { if notes.count < 32 { notes.append(note) } }
    }
    func takeNotes() -> [String] {
        lock.withLock { defer { notes = [] }; return notes }
    }
    func arm(_ allowed: Bool) {
        lock.withLock { armedAt = allowed ? ProcessInfo.processInfo.systemUptime : -.infinity }
    }

    @discardableResult
    func endObservation() -> String {
        lock.withLock {
            defer { latest = nil; reset = true }
            guard let latest, ProcessInfo.processInfo.systemUptime - latest.0 <= 10 else { return "writer=unknown" }
            return latest.1
        }
    }

    func recent() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            if !active {
                active = true
                let fresh = reset || latest.map { now - $0.0 > 10 } ?? true
                reset = false
                DispatchQueue.global(qos: .utility).async { [self] in
                    let result = collect(fresh)
                    lock.withLock {
                        if !reset { latest = (now, result) }
                        active = false
                    }
                }
            }
            guard let latest, now - latest.0 <= 10 else { return "writer=unknown" }
            return latest.1
        }
    }
}
