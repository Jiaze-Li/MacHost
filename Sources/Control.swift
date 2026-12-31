import Foundation

enum LimitReason: String {
    case memory = "内存压力", growth = "交换空间或文件对象增长过快"
    case space = "磁盘空间限制", none = "正常"
}

struct Heartbeat {
    let fields: [Substring]
    let reason: LimitReason?
    let reading: Reading?

    init?(_ stamp: String, displayOnly: Bool = false) {
        let parts = stamp.split(separator: " ")
        guard parts.count == 6 || parts.count == 12 else { return nil }
        fields = Array(parts.prefix(6))
        if parts.count == 6 {
            reason = nil
            reading = nil
            return
        }
        // A newer localized reason must not hide an otherwise verifiable action
        // in the viewer. Admission always requires a known reason.
        let why = LimitReason(rawValue: String(parts[6]))
        guard displayOnly || why != nil, let tick = Int(parts[0]),
              let container = Int64(parts[7]), let data = Int64(parts[8]),
              let objects = Int64(parts[9]), let swap = Int64(parts[10]), let pressure = Int32(parts[11])
        else { return nil }
        let sample = Reading(seconds: tick, container: container, data: data, objects: objects,
                             swap: swap, pressure: pressure)
        guard sample.complete, sample.free == Int64(parts[2]) else { return nil }
        reason = why
        reading = sample
    }
}

struct Control {
    let directory: URL
    let session: String

    init(directory: URL, session: String = "test") {
        self.directory = directory
        self.session = session
    }
    var incident: IncidentLock { IncidentLock(url: directory.appendingPathComponent("incident")) }
    var heartbeat: URL { directory.appendingPathComponent("heartbeat") }

    private func current(_ second: Int) -> (Action, String)? {
        guard !session.isEmpty, let stamp = try? String(contentsOf: heartbeat, encoding: .utf8) else { return nil }
        guard let fields = Heartbeat(stamp)?.fields else { return nil }
        guard fields.count == 6, fields[5] == session, ["live", "recovery"].contains(fields[3]), let last = Int(fields[0]), last >= 0,
              second >= last, second - last <= 15, let action = Action(rawValue: String(fields[4])), fields[3] != "recovery" || action != .allow
        else { return nil }
        return (action, "level=\(fields[1]) free=\(fields[2]) action=\(action.rawValue) age=\(second - last) mode=\(fields[3])")
    }

    func summary(at second: Int) -> String {
        let status = current(second)?.1 ?? "stale"
        return status + " locked=\(incident.active)"
    }

    private func action(at second: Int) -> Action {
        incident.active ? .stop : current(second)?.0 ?? .stop
    }

    func ready(at second: Int) -> Bool { action(at: second) == .allow }
    func mustStop(at second: Int) -> Bool {
        let current = action(at: second)
        return current == .stop || current == .shutdown
    }
}

struct Guardian {
    let control: Control
    private var sentinel: Sentinel
    private let activity: WriterProbe
    private var recordedWriter = false
    private let minutes: MinuteWriter
    private var lastEvent = ""
    private var recorded = -1
    private var window: Reading?
    private var bursts = 0
    private var drops = 0
    private var observation: Reading?
    private(set) var nextInterval: UInt32 = 5
    var mayStopProcess: Bool { activity.armed }

    init(control: Control, collectWriter: (() -> String)? = nil,
         tools: Investigator.Tools = .init(), requestPowerOff: @escaping () -> Bool) {
        self.control = control
        activity = collectWriter.map { WriterProbe(collect: $0) } ?? WriterProbe(tools: tools)
        minutes = MinuteWriter(directory: control.directory)
        let boot = control.session
        let sameBoot = control.incident.belongs(to: boot)
        sentinel = Sentinel(recovering: boot.isEmpty || (control.incident.active && !sameBoot)) { intent in
            switch intent {
            case .lock:
                return control.incident.persist(session: boot)
            case .stop: return control.incident.active
            case .shutdown: return requestPowerOff()
            }
        }
    }

    @discardableResult
    mutating func receive(_ second: Int, free: Int64?, restriction: Action = .allow, level: String = "simulation", sample: Reading? = nil) -> Action {
        var action = sentinel.tick(second, free)
        // Only the disk rules allow a termination. Memory limits and recovery mode never do.
        // One failed reading neither grants nor withdraws it: the last permission just runs out.
        if free != nil { activity.arm(action == .stop) }
        if action == .allow || (action == .hold && restriction == .stop) { action = restriction }
        let published: Action = (free ?? -1) < 0 && action == .hold ? .stop : action
        let mode = sentinel.recovering ? "recovery" : "live"
        // Publish every sample independently of the persistent incident lock.
        var stamp = "\(second) \(level) \(free ?? -1) \(mode) \(published.rawValue) \(control.session)"
        if let sample, sample.complete, !sentinel.recovering,
           let container = sample.container, let data = sample.data, let objects = sample.objects,
           let swap = sample.swap, let pressure = sample.pressure {
            let reason: LimitReason = published == .allow ? .none :
                (pressure == 4 || (action == .hold && pressure == 2)) ? .memory :
                action == restriction && bursts > 0 ? .growth : .space
            stamp += " \(reason.rawValue) \(container) \(data) \(objects) \(swap) \(pressure)"
        }
        try? stamp.write(to: control.heartbeat, atomically: true, encoding: .utf8)
        return action
    }
}

enum Slot {
    enum Outcome: Equatable { case finished(Int32), uncertain }

    // Keep the marker if the supervisor dies, or cannot prove the group is gone.
    static func run(_ file: URL, body: () -> Outcome) -> Int32 {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return 75 }
        defer { close(fd) }
        var ours = stat(), current = stat()
        guard fsync(fd) == 0, fstat(fd, &ours) == 0,
              case let .finished(status) = body(), lstat(file.path, &current) == 0,
              current.st_dev == ours.st_dev, current.st_ino == ours.st_ino,
              current.st_size == 0, unlink(file.path) == 0 else { return 74 }
        return status
    }
}

enum Supervisor {
    static func run(_ args: [String], seconds: Int, stop: () -> Bool) -> Slot.Outcome {
        guard let path = args.first, path.hasPrefix("/"), seconds > 0 else { return .finished(64) }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return .finished(71) }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else { return .finished(71) }
        var argv = args.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(nil) else { return .finished(71) }
        argv.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, nil, &attr, &argv, environ) == 0 else { return .finished(126) }
        guard pid > 1 else { return .uncertain }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let deadline = now() + Double(seconds)
        var interrupted: Int32?
        while true {
            var info = siginfo_t()
            // Keep the leader waitable until the last signal. Its PID cannot be recycled.
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
                if errno == EINTR { continue }
                return .uncertain
            }
            if info.si_pid == pid { break }
            // WNOHANG lets us poll the live heartbeat while the leader runs.
            let unsafe = stop()
            if unsafe || now() >= deadline {
                interrupted = unsafe ? 75 : 124
                killpg(pid, SIGTERM)
                usleep(200_000)
                break
            }
            usleep(50_000)
        }
        // A leader can exit while leaving helpers behind.
        killpg(pid, SIGKILL)
        let end = now() + 1
        var status: Int32 = 0
        var reaped = false
        repeat {
            if !reaped { reaped = waitpid(pid, &status, WNOHANG) == pid }
            if reaped && killpg(pid, 0) == -1 && errno == ESRCH {
                if let interrupted { return .finished(interrupted) }
                let signal = status & 127
                return .finished(signal == 0 ? status >> 8 : 128 + signal)
            }
            usleep(25_000)
        } while now() < end
        return .uncertain
    }
}

extension Control {
    static let system: Control = {
        let directory = URL(fileURLWithPath: "/private/var/db/machost")
        let unknown = Control(directory: directory, session: "")
        let key = "kern.bootsessionuuid"
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, (2...1024).contains(size) else { return unknown }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0, size == buffer.count,
              buffer.last == 0, let id = String(bytes: buffer.dropLast(), encoding: .utf8),
              UUID(uuidString: id) != nil else { return unknown }
        return Control(directory: directory, session: id)
    }()
    var protectedDirectory: Bool {
        var st = stat()
        return lstat(directory.path, &st) == 0 && st.st_uid == 0 &&
            st.st_mode & S_IFMT == S_IFDIR && st.st_mode & 0o022 == 0
    }
}

extension Command {
    static func run(_ args: [String], bytes: Int64, seconds: Int) -> Int32 {
        let state = Control.system
        func clock() -> Int { Int(ProcessInfo.processInfo.systemUptime) }
        guard getuid() != 0, geteuid() == getuid(), state.protectedDirectory,
              state.ready(at: clock()), let home = getpwuid(getuid())?.pointee.pw_dir else { return 75 }
        let file = URL(fileURLWithPath: String(cString: home)).appendingPathComponent(".machost-busy")
        return Slot.run(file) {
            guard gate(bytes: bytes) == .allow, state.ready(at: clock()) else { return .finished(75) }
            return Supervisor.run(args, seconds: seconds, stop: { state.mustStop(at: clock()) })
        }
    }
}

extension Guardian {
    @discardableResult
    mutating func accept(_ sample: Reading) -> Action {
        let free = sample.free ?? 0
        nextInterval = free <= Level.limit ? 1 : free <= 30_000_000_000 ? 2 : 5
        if let initial = window, sample.complete && sample.seconds > initial.seconds,
           sample.seconds - initial.seconds <= 30 {
            let seconds = Double(sample.seconds - initial.seconds)
            if seconds >= 5 {
                let swap = Double((sample.swap ?? 0) - (initial.swap ?? 0)) * 60 / seconds
                let objects = Double((sample.objects ?? 0) - (initial.objects ?? 0)) * 60 / seconds
                bursts = swap >= 500_000_000 || objects >= 50_000 ? min(2, bursts + 1) : 0
                let loss = Double((initial.free ?? 0) - free)
                drops = loss * 60 >= seconds * 1e9 ? min(2, drops + 1) : 0
                window = sample
            }
        } else {
            window = sample.complete ? sample : nil
            bursts = 0
            drops = 0
        }
        let restriction: Action = !sample.complete || sample.pressure == 4 || bursts == 2 ? .stop :
            sample.pressure == 2 || bursts == 1 ? .hold : .allow
        let rapid = drops == 2 && free > 30_000_000_000
        if restriction != .allow || rapid { nextInterval = 1 }
        let level = !sample.complete ? "unknown" :
            free <= Level.stop ? "critical" : free <= Level.limit ? "restricted" :
            free <= 30_000_000_000 ? "warning" : "normal"
        let action = receive(sample.seconds, free: sample.free, restriction: restriction, level: level, sample: sample)
        minutes.submit(sample)
        let observing = rapid || level != "normal" || restriction != .allow
        let phase: String
        var writer = observing ? activity.recent() : "writer=unsampled"
        if let start = observation {
            let delta = start.free.flatMap { old in sample.free.map { String($0 - old) } } ?? "unknown"
            phase = "observation=\(observing ? "ongoing" : "end") startTick=\(start.seconds) freeDelta=\(delta)"
            if !observing {
                writer = activity.endObservation()
                observation = nil
                recordedWriter = false
            }
        } else if observing {
            observation = sample
            phase = "observation=start"
        } else {
            phase = "observation=none"
        }
        for note in activity.takeNotes() { control.record("tick=\(sample.seconds) \(note)") }
        let power = sentinel.lastPower.map { $0 ? "accepted" : "rejected" } ?? "none"
        let event = "level=\(level) action=\(action.rawValue) power=\(power)"
        let key = event + " apfsQuery=\(sample.apfsQuery) rapid=\(rapid) observing=\(observing)"
        let firstWriter = observing && !recordedWriter && writer != "writer=unknown"
        if firstWriter || key != lastEvent || sample.seconds - recorded >= 60 || action == .shutdown {
            let detail = "free=\(sample.free ?? -1) data=\(sample.data ?? -1) apfs=\(sample.container ?? -1) objects=\(sample.objects ?? -1) swap=\(sample.swap ?? -1) pressure=\(sample.pressure ?? -1) apfsQuery=\(sample.apfsQuery) apfsMs=\(sample.apfsMs)"
            control.record("tick=\(sample.seconds) \(event) \(detail) rapid=\(rapid) \(writer) \(phase) recovering=\(sentinel.recovering)")
            if firstWriter { recordedWriter = true }
            lastEvent = key
            recorded = sample.seconds
        }
        return action
    }
}

extension Control {
    private var events: URL { directory.appendingPathComponent("events") }
    var history: String {
        if let data = try? String(contentsOf: events, encoding: .utf8), !data.isEmpty { return data }
        return (try? String(contentsOf: directory.appendingPathComponent("events.previous"), encoding: .utf8)) ?? ""
    }

    func recordDispatch(_ sample: Reading) {
        let level = sample.free.map { $0 <= Level.stop ? "critical" : "retry" } ?? "unknown"
        record("tick=\(sample.seconds) level=\(level) action=shutdown power=dispatched free=\(sample.free ?? -1) data=\(sample.data ?? -1) apfs=\(sample.container ?? -1)")
    }

    func record(_ message: String) {
        let fd = open(events.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_CREAT | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let bytes = Array("utc=\(Int(Date().timeIntervalSince1970)) boot=\(session) \(message)\n".utf8)
        var metadata = stat()
        guard bytes.count <= 1024, fstat(fd, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { return }
        if metadata.st_size + Int64(bytes.count) > 65536 {
            let previous = directory.appendingPathComponent("events.previous")
            guard rename(events.path, previous.path) == 0 else { return }
            let next = open(events.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard next >= 0 else { return }
            defer { close(next) }
            _ = write(next, bytes, bytes.count)
        } else {
            _ = write(fd, bytes, bytes.count)
        }
    }
}

extension Guardian {
    mutating func serve(next: () -> Reading?, pause: (UInt32) -> Void) {
        while let sample = next() {
            autoreleasepool { _ = accept(sample) }
            pause(nextInterval)
        }
    }
}
