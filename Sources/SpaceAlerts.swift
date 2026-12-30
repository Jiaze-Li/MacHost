import Foundation

enum SpaceAlerts: String, Codable {
    case drop = "磁盘空间骤降", low = "磁盘空间不足"

    static func due(_ points: [MinuteHistory.Point], at now: Date,
                    sent: [SpaceAlerts: Date]) -> [SpaceAlerts] {
        guard let last = points.last, now >= last.date, now.timeIntervalSince(last.date) < 180 else { return [] }
        var result: [SpaceAlerts] = []
        if now.timeIntervalSince(sent[.drop] ?? .distantPast) >= 1800,
           points.contains(where: {
               let elapsed = last.date.timeIntervalSince($0.date)
               return elapsed > 0 && elapsed <= 1800 && $0.bytes - last.bytes > 20_000_000_000
           }) { result.append(.drop) }
        if last.bytes < 30_000_000_000 && now.timeIntervalSince(sent[.low] ?? .distantPast) >= 21600 {
            result.append(.low)
        }
        return result
    }
}

struct AlertAgent {
    let directory: URL
    private struct State: Codable, Equatable {
        var sent = [SpaceAlerts: Date]()
        var pending = [SpaceAlerts: String]()
    }
    enum Failure: Error { case delivery, unavailable }

    func run(points: [MinuteHistory.Point], now: Date, notify: (String) -> Bool,
             diagnose: () -> Void) throws {
        let file = directory.appendingPathComponent("space-alerts.json")
        let initial = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) : State()
        var state = initial
        func save() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
        }
        var scan = false
        if let last = points.last {
            for alarm in SpaceAlerts.due(points, at: now, sent: state.sent) where state.pending[alarm] == nil {
                let stamp = ISO8601DateFormatter().string(from: last.date)
                state.pending[alarm] = alarm.rawValue + String(format: " · 当时剩余 %.1f GB · ", Double(last.bytes)/1e9) + stamp
                if alarm == .drop { scan = true }
            }
        }
        if state != initial { try save() }
        if scan { diagnose() }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        guard (420..<1350).contains(minute) else { return }
        var failed = false
        for (alarm, message) in state.pending {
            guard notify(message) else {
                failed = true
                continue
            }
            state.sent[alarm] = now
            state.pending.removeValue(forKey: alarm)
            try save()
        }
        if failed { throw Failure.delivery }
    }

    static func check() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folder = home.appendingPathComponent("Library/Application Support/MacHost")
        try AlertAgent(directory: folder).check(history: .system)
    }

    func check(history: MinuteHistory) throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let now = Date()
        // The job consumes only the public 0644 minute feed, never private events.
        let points = history.recent(at: now)
        try run(points: points, now: now,
            notify: { message in
                SystemTool.run(["/usr/bin/osascript", "-e", "on run argv", "-e",
                                "display notification (item 1 of argv) with title \"MacHost\"",
                                "-e", "end run", message], timeout: 5)?.status == 0
            }, diagnose: {
                let roots = ["Downloads", "Movies", "Documents", "Desktop", "Library/Caches",
                             "Library/Containers", "Library/Application Support"].map { home.appendingPathComponent($0).path }
                let result = SystemTool.run(["/usr/bin/find"] + roots +
                    ["-xdev", "-type", "f", "-size", "+200M", "-mmin", "-40", "-print0"], timeout: 20)
                let paths = (result?.data ?? Data()).split(separator: 0).compactMap { bytes -> (Int, String)? in
                    let path = String(decoding: bytes, as: UTF8.self)
                    guard let size = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
                    return (size, path)
                }.sorted { $0.0 > $1.0 }.prefix(10)
                let report = [now.description, result?.status == 0 ? "近期大文件" : "扫描不完整或超时"] +
                    paths.map { "\($0.0) \($0.1)" }
                do {
                    try report.joined(separator: "\n").write(to: directory.appendingPathComponent("last-drop.txt"),
                                                             atomically: true, encoding: .utf8)
                } catch { NSLog("MacHost: 诊断记录失败 %@", error.localizedDescription) }
            })
        // Retry queued notifications even if this minute's input is unavailable.
        guard let last = points.last, now.timeIntervalSince(last.date) < 180 else {
            throw Failure.unavailable
        }
    }
}
