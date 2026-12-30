import Foundation

// Single writer in Guardian's protected directory. Only UTC and APFS bytes
// are public. Keep two bounded generations independent of private diagnostics.
struct MinuteHistory: Sendable {
    let directory: URL
    static let system = MinuteHistory(directory: Control.system.directory)
    private var current: URL { directory.appendingPathComponent("minutes") }
    private var prior: URL { directory.appendingPathComponent("minutes.previous") }

    struct Point {
        let date: Date
        let bytes: Int64
    }

    private func tail(_ file: URL, bytes: UInt64) -> [Point] {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_size > 0, st.st_size <= 1_048_640 else { return [] }
        let offset = UInt64(st.st_size) > bytes ? UInt64(st.st_size) - bytes : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: Int(bytes)) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").dropFirst(offset > 0 ? 1 : 0).compactMap {
            let pair = $0.split(separator: ",")
            guard pair.count == 2, let seconds = Int64(pair[0]), seconds > 0,
                  let capacity = Int64(pair[1]), capacity >= 0 else { return nil }
            return Point(date: Date(timeIntervalSince1970: Double(seconds)), bytes: capacity)
        }
    }

    func recent(at now: Date) -> [Point] {
        let latest = tail(current, bytes: 65536)
        let cutoff = now.addingTimeInterval(-86400)
        let older = (latest.first?.date ?? now) > cutoff ? tail(prior, bytes: 65536) : []
        return (older + latest).filter { $0.date >= cutoff && $0.date <= now }
    }

    func append(_ reading: Reading, at now: Date) throws {
        guard reading.complete, let bytes = reading.container else { return }
        let second = Int64(now.timeIntervalSince1970)
        if let last = tail(current, bytes: 128).last,
           Int64(last.date.timeIntervalSince1970) / 60 == second / 60 { return }
        let fd = open(current.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_uid == geteuid(), st.st_mode & 0o022 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let row = Array("\(second),\(bytes)\n".utf8)
        guard st.st_size <= 1_048_576, write(fd, row, row.count) == row.count else {
            throw CocoaError(.fileWriteUnknown)
        }
        if st.st_size + Int64(row.count) > 1_048_576, rename(current.path, prior.path) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

// No queued backlog if storage stalls. Never wait for I/O on the protection loop.
final class MinuteWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false
    private var saved: Int?
    private let history: MinuteHistory

    init(directory: URL) { history = MinuteHistory(directory: directory) }

    func submit(_ reading: Reading, at now: Date = Date()) {
        let minute = Int(now.timeIntervalSince1970 / 60)
        guard reading.complete, lock.withLock({
            guard !inFlight, saved != minute else { return false }
            inFlight = true
            return true
        }) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { lock.withLock { inFlight = false } }
            do {
                try history.append(reading, at: now)
                lock.withLock { saved = minute }
            } catch {
                NSLog("MacHost: 无法记录分钟历史 %@", error.localizedDescription)
                lock.withLock { saved = minute }
            }
        }
    }
}
