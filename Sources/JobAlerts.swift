import Foundation

/// Tells the user once when one of their own background jobs starts failing.
enum JobAlerts {
    static func failing() -> [String]? {
        guard let report = try? OperationArea.automation.load() else { return nil }
        return report.rows.filter { $0.group == Operations.own && $0.needsAttention }.map(\.title)
    }

    /// Returns the jobs already reported. A recovered job is forgotten, so a new failure notifies again.
    static func run(failing: [String], sent: Set<String>, now: Date, notify: (String) -> Bool) -> Set<String> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        var kept = sent.intersection(failing)
        let new = failing.filter { !kept.contains($0) }
        if !new.isEmpty, (420..<1350).contains(minute),
           notify("后台任务失败 · " + new.joined(separator: "、")) {
            kept.formUnion(new)
        }
        return kept
    }

    static func check(now: Date = Date()) throws {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacHost")
        let file = directory.appendingPathComponent("job-alerts.json")
        // The agent wakes every minute; job status only needs checking every five.
        let checked = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard now.timeIntervalSince(checked ?? .distantPast) >= 290, let failing = failing() else { return }
        let sent = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))) ?? []
        let kept = run(failing: failing, sent: sent, now: now) { message in
            SystemTool.run(["/usr/bin/osascript", "-e", "on run argv", "-e",
                            "display notification (item 1 of argv) with title \"MacHost\"",
                            "-e", "end run", message], timeout: 5)?.status == 0
        }
        // Written even when unchanged: the modification date is the last check.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(kept).write(to: file, options: .atomic)
    }
}
