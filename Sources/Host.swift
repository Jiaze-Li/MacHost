import Foundation

// Preview only. Never grant authority based on these readings.
enum Level: String, CaseIterable {
    case unknown = "数据未知", emergency = "紧急线", restricted = "限制写入", normal = "未触发"
    static let stop: Int64 = 15_000_000_000
    static let limit: Int64 = 20_000_000_000

    static func evaluate(_ bytes: Int64?) -> Level {
        guard let bytes, bytes >= 0 else { return .unknown }
        if bytes <= stop { return .emergency }
        return bytes <= limit ? .restricted : .normal
    }

    var suggestion: String {
        switch self {
        case .unknown: "暂停新任务，先恢复采样"
        case .emergency: "锁住受控任务，确认失控时请求关机"
        case .restricted: "限制受控写入，暂停新建重型任务"
        case .normal: "当前读数未触发两条空间规则"
        }
    }
}

struct Agent: Identifiable, Sendable {
    let id: String
    let label: String
    let override: String
    let state: String
    let lastExit: String
    let trigger: String
    var source: String = "用户启动项"
}

struct Snapshot: Sendable {
    let date: Date
    let resources: Reading
    var available: Int64? { resources.data }
    let agents: [Agent]
    let warnings: [String]
    let heartbeat: String

    var capacity: String {
        guard let available else { return "未知" }
        return String(format: "%.2f GB", Double(available) / 1e9)
    }
    var level: Level { Level.evaluate(resources.free) }
    var summary: String {
        (["MacHost · 只读快照", "Data 可用 \(capacity) · \(level.rawValue) · \(level.suggestion)"]
         + [resources.description, heartbeat] + warnings + agents.map { "\($0.label)  \($0.override)  \($0.state)  上次退出 \($0.lastExit)  \($0.trigger)" })
            .joined(separator: "\n")
    }
}

enum Host {
    struct Reply {
        let code: Int32
        let text: String
    }

    // Never invoke a job or evaluate any command from its plist.
    static func launchctl(_ action: String, _ target: String, timeout: Double = 2) -> Reply? {
        guard let reply = SystemTool.run(["/bin/launchctl", action, target], timeout: timeout) else { return nil }
        return Reply(code: reply.status, text: String(decoding: reply.data, as: UTF8.self))
    }

    static func validLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.count <= 255 &&
        label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
            || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func overrides(_ reply: Reply?) -> [String: String]? {
        guard let reply, reply.code == 0, reply.text.contains("disabled services = {"),
              reply.text.contains("}") else { return nil }
        var result = [String: String]()
        for line in reply.text.split(separator: "\n") {
            let row = line.trimmingCharacters(in: .whitespaces)
            if row == "disabled services = {" || row == "}" { continue }
            guard let split = row.range(of: " => ", options: .backwards) else { return nil }
            let value = row[split.upperBound...]
            guard value == "enabled" || value == "disabled" else { return nil }
            var label = row[..<split.lowerBound]
            if label.count >= 2 && label.first == "\"" && label.last == "\"" {
                label = label.dropFirst().dropLast()
            }
            result[String(label)] = value == "disabled" ? "已禁用" : "显式启用"
        }
        return result
    }

    static func status(_ reply: Reply?) -> (String, String) {
        guard let reply else { return ("未知", "未知") }
        if reply.code == 113 { return ("未加载", "—") }
        guard reply.code == 0 else { return ("未知", "未知") }
        var state = "未知", exit = "未知"
        for line in reply.text.split(separator: "\n") {
            if line.hasPrefix("\tstate = ") {
                let value = String(line.dropFirst("\tstate = ".count))
                state = ["running": "运行中", "not running": "已加载 · 空闲",
                         "spawn scheduled": "等待启动", "waiting": "等待中", "exited": "已退出"][value] ?? "已加载 · 状态未知"
            } else if line.hasPrefix("\tlast exit code = ") {
                let value = String(line.dropFirst("\tlast exit code = ".count))
                if let code = Int(value) { exit = String(code) }
                if value == "(never exited)" { exit = "尚未退出" }
            }
        }
        return (state, exit)
    }

    static func trigger(_ job: [String: Any]) -> String {
        var items = [String]()
        if job["RunAtLoad"] as? Bool == true { items.append("加载时") }
        if let s = job["StartInterval"] as? Int, s > 0 { items.append(s % 60 == 0 ? "每 \(s / 60) 分钟" : "每 \(s) 秒") }
        if job["StartCalendarInterval"] != nil { items.append("定时") }
        if job["WatchPaths"] != nil { items.append("路径变化") }
        if job["KeepAlive"] as? Bool == true { items.append("保活") }
        if job["KeepAlive"] is [String: Any] { items.append("条件保活") }
        return items.isEmpty ? "其他 / 未知" : items.joined(separator: "、")
    }

    static func sample(shared: Bool = false, resources: Reading? = nil) -> Snapshot {
        let fm = FileManager.default
        let folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let domain = "gui/\(getuid())"
        var warnings = [String]()
        var agents = [Agent]()
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        func collect(_ folder: URL, _ domain: String, _ source: String) {
            let flags = overrides(launchctl("print-disabled", domain))
            if flags == nil { warnings.append("无法核实启停设置") }
            let files = fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                                      options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles],
                                      errorHandler: { _, _ in warnings.append("启动目录读取不完整"); return false })
            if let files {
                for (index, item) in files.prefix(129).enumerated() {
                    guard let file = item as? URL else { continue }
                    if index >= 128 || agents.count >= 64 || ProcessInfo.processInfo.systemUptime >= deadline {
                        warnings.append("达到本次采集上限，清单不完整"); break
                    }
                    guard file.pathExtension == "plist" else { continue }
                    guard let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                          attrs.isRegularFile == true, attrs.isSymbolicLink == false,
                          let size = attrs.fileSize, size <= 262144,
                          let data = try? Data(contentsOf: file),
                          let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let label = job["Label"] as? String, validLabel(label) else {
                        warnings.append("已跳过无法安全解析的启动配置"); continue
                    }
                    let (state, exit) = status(launchctl("print", domain + "/" + label))
                    agents.append(Agent(id: source + "/" + file.lastPathComponent, label: label,
                                        override: flags.map { $0[label] ?? "默认" } ?? "未知",
                                        state: state, lastExit: exit, trigger: trigger(job), source: source))
                }
            } else { warnings.append("启动目录不可用") }
        }
        collect(folder, domain, "用户启动项")
        if shared {
            collect(URL(fileURLWithPath: "/Library/LaunchAgents"), domain, "共享启动项")
            collect(URL(fileURLWithPath: "/Library/LaunchDaemons"), "system", "系统守护")
        }
        let reading = resources ?? Reading.sample()
        return Snapshot(date: Date(), resources: reading,
                        agents: agents.sorted { $0.label < $1.label }, warnings: warnings, heartbeat: diskHistory())
    }
}

extension Host {
    static func diskHistory(history: MinuteHistory = .system, now: Date = Date()) -> String {
        if let point = history.recent(at: now).last {
            let status = now.timeIntervalSince(point.date) < 180 ? "每分钟记录" : "记录已过期"
            return "Guardian · " + point.date.formatted(date: .omitted, time: .standard) + " · " + status
        }
        guard let csv = historyTail(bytes: 1024) else { return "历史采样 · 未接入或不可读" }
        return "diskwatch · " + historyText(csv, now: now)
    }

    static func historyTail(bytes: UInt64) -> String? {
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/diskwatch/diskwatch.csv")
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: end > bytes ? end - bytes : 0)
            let data = try handle.read(upToCount: Int(bytes)) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch { return nil }
    }

    static func historyText(_ csv: String, now: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let row = csv.split(whereSeparator: \.isNewline).last?.split(separator: ",", omittingEmptySubsequences: false)
        guard let row, row.count == 3, let sample = format.date(from: String(row[0])),
              let gb = Double(row[1]), gb.isFinite, gb >= 0, sample <= now else {
            return "历史采样 · 记录异常"
        }
        let age = now.timeIntervalSince(sample)
        let state = age > 2700 ? "超过 45 分钟" : "45 分钟内有记录"
        return "历史采样 · \(format.string(from: sample)) · \(state)"
    }
}
