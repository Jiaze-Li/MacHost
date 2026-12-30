import Foundation

// Display only. Admission and shutdown decisions stay in Control and Guardian.
struct DiskStatus {
    let title: String
    let detail: String
    var free: Int64?
    var verified = false
    var caution = true
    var expires: Date?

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
        let fields = (stamp ?? "").split(separator: " ")
        guard !session.isEmpty, fields.count == 6, fields[5] == session,
              let second = Int(fields[0]), second >= 0, second <= uptime, uptime - second <= 15,
              let action = Action(rawValue: String(fields[4])) else {
            return DiskStatus(title: "待核实", detail: "服务运行中，无法核实本次开机心跳")
        }
        if locked || fields[3] == "recovery" {
            return DiskStatus(title: "恢复锁定", detail: "暂停受控任务，需核实事故状态")
        }
        guard fields[3] == "live", let bytes = Int64(fields[2]), bytes >= 0,
              fields[1] == (bytes <= Level.stop ? "critical" : bytes <= Level.limit ? "restricted" :
                            bytes <= 30_000_000_000 ? "warning" : "normal"),
              bytes > Level.limit || action != .allow else {
            return DiskStatus(title: "待核实", detail: "服务运行中，资源采样异常")
        }
        let detail: String
        switch action {
        case .allow: detail = "允许受控任务启动"
        case .hold: detail = "暂停派发新任务"
        case .stop: detail = "要求受控任务停止"
        case .shutdown: detail = "已触发关机请求"
        }
        return DiskStatus(title: "已启用", detail: detail, free: bytes, verified: true,
                          caution: action != .allow || fields[1] != "normal",
                          expires: now.addingTimeInterval(Double(16 - (uptime - second))))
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

    static func recent(_ csv: String, now: Date) -> [SpacePoint] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var points = [SpacePoint]()
        var segment = 0
        for row in csv.split(whereSeparator: \.isNewline).suffix(96) {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 3, let date = format.date(from: String(fields[0])),
                  date <= now, now.timeIntervalSince(date) <= 86400,
                  let gb = Double(fields[1]), gb.isFinite, gb >= 0, gb < 1e10 else { continue }
            if let last = points.last {
                guard date > last.id else { continue }
                if date.timeIntervalSince(last.id) > 2700 { segment += 1 }
            }
            points.append(SpacePoint(id: date, gb: gb, segment: segment))
        }
        return points
    }

    static func sample() -> [SpacePoint] {
        guard let csv = Host.historyTail(bytes: 8192) else { return [] }
        return recent(csv, now: Date())
    }
}
