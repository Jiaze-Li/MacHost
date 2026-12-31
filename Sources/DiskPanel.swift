import Foundation

// Display only. Admission and shutdown decisions stay in Control and Guardian.
struct DiskStatus {
    let title: String
    let detail: String
    var free: Int64?
    var verified = false
    var caution = true
    var expires: Date?
    var reading: Reading?

    func displayed(at now: Date) -> DiskStatus {
        guard let expires, now >= expires else { return self }
        return DiskStatus(title: "待核实", detail: "心跳已过期，等待刷新")
    }

    static func evaluate(service: Host.Reply?, stamp: String?, session: String, uptime: Int,
                         locked: Bool, now: Date) -> DiskStatus {
        let state = Host.status(service).0
        if state == "未加载" { return DiskStatus(title: "未启用", detail: "系统保护服务未加载") }
        guard state == "运行中", service?.text.split(separator: "\n").contains("\tprogram = /private/var/db/machost/guardian") == true
        else { return DiskStatus(title: "待核实", detail: "未确认系统保护程序正在运行") }
        let beat = Heartbeat(stamp ?? "", displayOnly: true)
        let fields = beat?.fields ?? []
        guard !session.isEmpty, fields.count == 6, fields[5] == session,
              let second = Int(fields[0]), second >= 0, second <= uptime, uptime - second <= 15,
              let action = Action(rawValue: String(fields[4])) else {
            return DiskStatus(title: "待核实", detail: "服务运行中，无法核实本次开机心跳")
        }
        if locked || fields[3] == "recovery" {
            return DiskStatus(title: "恢复锁定", detail: "暂停受控任务，需核实事故状态")
        }
        if fields[1] == "unknown", action == .stop {
            return DiskStatus(title: "待核实", detail: "要求受控任务停止 · 资源采样不完整")
        }
        guard fields[3] == "live", let bytes = Int64(fields[2]), bytes >= 0,
              fields[1] == (bytes <= Level.stop ? "critical" : bytes <= Level.limit ? "restricted" :
                            bytes <= 30_000_000_000 ? "warning" : "normal"),
              bytes > Level.limit || action != .allow else {
            return DiskStatus(title: "待核实", detail: "服务运行中，资源采样异常")
        }
        var detail: String
        switch action {
        case .allow: detail = "允许受控任务启动"
        case .hold: detail = "暂停派发新任务"
        case .stop: detail = "要求受控任务停止"
        case .shutdown: detail = "已触发关机请求"
        }
        if action != .allow {
            if let reason = beat?.reason, reason != .none { detail += " · " + reason.rawValue }
            else if beat?.reading != nil { detail += " · 原因未知（服务版本差异）" }
            else { detail += bytes <= Level.limit ? " · 磁盘空间不足" : " · 旧版服务未提供原因" }
        }
        return DiskStatus(title: "已启用", detail: detail, free: bytes, verified: true,
                          caution: action != .allow || fields[1] != "normal",
                          expires: now.addingTimeInterval(Double(16 - (uptime - second))), reading: beat?.reading)
    }

    // Reopen the atomically replaced file. A missed filesystem event or wake
    // must not strand the view, even when the inventory is busy.
    static func updates(file: URL = Control.system.heartbeat, session: String = Control.system.session,
                        service: @escaping @Sendable () -> Host.Reply? = {
                            Host.launchctl("print", "system/local.machost.guardian")
                        }) -> AsyncStream<DiskStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let task = Task.detached(priority: .utility) {
                let control = Control(directory: file.deletingLastPathComponent(), session: session)
                var previous: String?
                var lastCheck = Date.distantPast
                while !Task.isCancelled {
                    let trusted = file.path != Control.system.heartbeat.path || control.protectedDirectory
                    let stamp = trusted ? try? String(contentsOf: file, encoding: .utf8) : nil
                    if stamp != previous || abs(lastCheck.timeIntervalSinceNow) >= 5 {
                        let reply = service()
                        lastCheck = Date()
                        stream.yield(evaluate(service: reply, stamp: stamp, session: session,
                                              uptime: Int(ProcessInfo.processInfo.systemUptime),
                                              locked: control.incident.active, now: lastCheck))
                        previous = stamp
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                }
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    static func sample() -> DiskStatus {
        let service = Host.launchctl("print", "system/local.machost.guardian")
        let control = Control.system
        let stamp = control.protectedDirectory ? try? String(contentsOf: control.heartbeat, encoding: .utf8) : nil
        return evaluate(service: service, stamp: stamp, session: control.session,
                        uptime: Int(ProcessInfo.processInfo.systemUptime), locked: control.incident.active, now: Date())
    }
}

struct SpacePoint: Identifiable {
    let id: Date
    let gb: Double
    let segment: Int

    static func sample(history: MinuteHistory = .system, now: Date = Date()) -> [SpacePoint] {
        var points = [SpacePoint]()
        var segment = 0
        for minute in history.recent(at: now) {
            if let last = points.last {
                guard minute.date > last.id else { continue }
                if minute.date.timeIntervalSince(last.id) > 120 { segment += 1 }
            }
            points.append(SpacePoint(id: minute.date, gb: Double(minute.bytes) / 1e9, segment: segment))
        }
        return points
    }
}
