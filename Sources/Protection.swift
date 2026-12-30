enum Action: String { case allow, hold, stop, shutdown }

struct Protection {
    private var samples: [(time: Int, free: Int64)] = []

    // Keep five prior readings. The current free value is always the sixth.
    private var recent: [Int64] = []
    private(set) var locked = false
    private var requested = false
    private var danger: Int?
    private var lastTick = -1
    private var missed = 0

    mutating func observe(_ second: Int, _ free: Int64?) -> Action {
        if requested { return .hold }
        guard second > lastTick else { return .hold }
        if lastTick >= 0 && second - lastTick > 5 { recent.removeAll() }
        lastTick = second
        guard let free, free >= 0 else {
            recent.removeAll()
            missed += 1
            if let danger, missed >= 2, second - danger >= 15 {
                requested = true
                return .shutdown
            }
            return .hold
        }
        missed = 0
        if free > 18_500_000_000 || (danger.map { second - $0 >= 30 } ?? false) { danger = nil }
        defer {
            if recent.count == 5 { recent.removeFirst() }
            recent.append(free)
        }
        if let prior = samples.last, free - prior.free >= 10_000_000 {
            samples.removeAll()
            danger = nil
        }
        samples.removeAll { second - $0.time > 120 }
        samples.append((second, free))
        guard free <= Level.limit else { return locked ? .hold : .allow }
        if free <= 18_500_000_000 { locked = true }
        // Require two distinct rebounds, with both peaks and troughs falling.
        // A single recovery followed by a cliff still needs fresh confirmation.
        if recent.count == 5,
           recent[0] > recent[2], recent[2] > recent[4],
           recent[1] < recent[2], recent[3] < recent[4],
           recent[1] - recent[3] >= 5_000_000, recent[3] - free >= 5_000_000 {
            if free <= 18_500_000_000 { danger = second }
            if free <= Level.stop { requested = true; return .shutdown }
        }
        if let middle = samples.dropLast().last(where: { $0.free - free >= 5_000_000 }),
           second - middle.time <= 60,
           let start = samples.last(where: { $0.time < middle.time && $0.free - middle.free >= 5_000_000 }) {
            let falling = samples.dropLast().last.map { $0.free > free } ?? false
            let fast = Double(start.free - free) * 60 >= Double(second - start.time) * 1e9
            if falling && free <= 18_500_000_000 { danger = second }
            if falling && free <= Level.stop { requested = true; return .shutdown }
            if falling && fast { locked = true; return .stop }
        }
        if let earlier = samples.dropLast().last(where: { second - $0.time >= 10 }),
           Double(earlier.free - free) * 60 >= Double(second - earlier.time) * 1e9 {
            locked = true
            return .stop
        }
        return free <= 18_500_000_000 ? .stop : .hold
    }
}

// The prototype emits intents only. Drivers must be bounded and nonblocking.
struct Sentinel {
    enum Intent: String { case lock, stop, shutdown }
    private var policy = Protection()
    let recovering: Bool
    let perform: (Intent) -> Bool
    private(set) var failed = [Intent]()
    private(set) var lastPower: Bool?
    private var persisted = false
    private var retries = 0
    private var previous = -1

    init(recovering: Bool, perform: @escaping (Intent) -> Bool) {
        self.recovering = recovering
        self.perform = perform
    }

    private mutating func send(_ intent: Intent) -> Bool {
        let accepted = perform(intent)
        if intent == .shutdown { lastPower = accepted }
        if !accepted && !failed.contains(intent) { failed.append(intent) }
        return accepted
    }

    @discardableResult
    mutating func tick(_ second: Int, _ free: Int64?) -> Action {
        lastPower = nil
        guard !recovering, second > previous else { return .hold }
        previous = second
        let action = policy.observe(second, free)
        if policy.locked && !persisted { persisted = send(.lock) }
        if action == .stop { _ = send(.stop) }
        if action == .shutdown { retries = 3 }
        if retries > 0 {
            retries -= 1
            if send(.shutdown) { retries = 0 }
            return .shutdown
        }
        return action
    }
}

import Foundation

// The guardian requires a protected parent. Partial records remain locked for recovery.
struct IncidentLock {
    let url: URL

    var active: Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    func belongs(to session: String) -> Bool {
        guard !session.isEmpty, session.utf8.count <= 1024 else { return false }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        let expected = Array((session + "\n").utf8)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == expected.count else { return false }
        var record = [UInt8](repeating: 0, count: expected.count)
        return read(fd, &record, expected.count) == expected.count && record == expected
    }

    func persist(session: String? = nil) -> Bool {
        if let session, session.isEmpty || session.utf8.count > 1024 { return false }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            guard errno == EEXIST, let session else { return false }
            return belongs(to: session)
        }
        defer { close(fd) }
        if let session {
            let record = Array((session + "\n").utf8)
            guard write(fd, record, record.count) == record.count else { return false }
        }
        return fsync(fd) == 0
    }
}
