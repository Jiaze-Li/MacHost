import Foundation

func expect(_ ok: Bool, _ message: String) {
    if !ok {
        print("FAIL · " + message)
        exit(1)
    }
}

@main enum Tests {
    static func main() async {
        try! testViewerInstall()
        try! await testFileProtection()
        do {
            let six = ["0:16000", "1:15400", "2:15500", "3:15200", "4:15300", "5:15000"]
            expect(try! Command.replay(six).last == "5 shutdown", "三组峰谷的最后一次读数触发判定")
            expect(try! Command.replay(Array(six.dropFirst())).last == "5 stop", "只有五次读数不触发交替下降判定")
            expect(try! Command.replay(Array(six.dropLast()) + ["10:15000"]).last == "10 stop", "长间隔使旧读数失效")
            let trace = (0...20).map { t in "\(t):\(16000 - (t / 2) * 100 + (t % 2) * 10)" }
            expect(try! Command.replay(trace).last == "20 shutdown", "每两秒回升 10 MB 不能掩盖持续净下降")
        }
        do {
            let recovered = ["0:16000","1:16000","2:15100","3:15100","4:17000","5:14999"]
            expect(try! Command.replay(recovered).last == "5 stop", "恢复到原水位以上后单次下跌不关机")
        }
        do {
            let trace = ["0:22000","1:21000","2:19000","3:16000","4:18000","5:14999"]
            expect(try! Command.replay(trace).last == "5 stop", "单次部分恢复后仍需新的连续下降证据")
        }
        for (bytes, expected): (Int64?, Level) in [
            (nil, .unknown), (-1, .unknown), (0, .emergency), (14_999_999_999, .emergency),
            (15_000_000_001, .restricted), (19_999_999_999, .restricted), (20_000_000_001, .normal)
        ] { precondition(Level.evaluate(bytes) == expected) }
        precondition(Host.status(nil).0 == "未知")
        precondition(Host.status(.init(code: 124, text: "")).0 == "未知")
        precondition(Host.status(.init(code: 113, text: "")).0 == "未加载")
        let reply = Host.Reply(code: 0, text: "\tstate = not running\n\tlast exit code = 126\n\t\tstate = active")
        precondition(Host.status(reply) == ("已加载 · 空闲", "126"))
        precondition(Host.overrides(.init(code: 0, text: "invalid")) == nil)
        let flags = Host.overrides(.init(code: 0, text: "disabled services = {\n\t\"test.job\" => disabled\n\t\"job => name\" => enabled\n}"))
        precondition(flags?["job => name"] == "显式启用")
        precondition(flags?["test.job"] == "已禁用")
        precondition(Host.validLabel("org.example.worker-1"))
        for bad in ["", "../other", "a\nb", "a b", String(repeating: "a", count: 256)] {
            precondition(!Host.validLabel(bad))
        }
        precondition(Host.trigger(["RunAtLoad": true, "KeepAlive": false]) == "加载时")
        func file(_ args: [String], count: Int32) -> String? {
            var data = withUnsafeBytes(of: count) { Array($0) }
            for value in ["/bin/sh", "", "sh"] + args { data += value.utf8 + [0] }
            return LiveProcess.filename(data[...])
        }
        precondition(file(["-B", "/test folder/sample.py", "private"], count: 4) == "sample.py")
        precondition(file(["-c", "hidden.sh"], count: 3) == nil)
        precondition(file(["private.sh"], count: 1) == nil)
        precondition(file(["--key", "private.sh"], count: 3) == nil)
        precondition(LiveProcess.isInterpreter("python3.13") && !LiveProcess.isInterpreter("pythonHelper"))
        let sample = Data(#"{"example.job":{"name":"示例","purpose":"示例用途","historical":true}}"#.utf8)
        let note = try! Note.decode(sample)["example.job"]
        precondition((try? Note.decode(Data(#"{"../job":{"name":"x","purpose":"y"}}"#.utf8))) == nil)
        func job(_ state: String, missing: Bool = false, setting: String = "已禁用", conflict: Bool = false) -> JobState {
            let agent = Agent(id: "x", label: "example.job", override: setting, state: state, lastExit: "0", trigger: "定时")
            return Job(id: agent.label, note: note, agent: agent, missing: missing, conflict: conflict).activity
        }
        precondition(job("运行中") == .running && job("已加载 · 空闲") == .disabled)
        precondition(job("等待中") == .disabled && job("等待中", setting: "默认") == .waiting)
        precondition(job("运行中", conflict: true) == .unknown)
        let shared = Agent(id: "共享启动项/test.plist", label: "sample", override: "默认", state: "未知", lastExit: "—", trigger: "定时", source: "共享启动项")
        let unregistered = Job(id: shared.id, note: nil, agent: shared)
        precondition(unregistered.name == "sample" && unregistered.group == "共享启动项")
        precondition(job("未加载") == .disabled && job("未加载", missing: true) == .history)
        precondition(job("未知", missing: true) == .unknown)
        let now = Date()
        let running = Host.Reply(code: 0, text: "\tstate = running\n\tprogram = /private/var/db/machost/guardian")
        func disk(_ stamp: String, locked: Bool = false, service: Host.Reply? = running) -> DiskStatus {
            DiskStatus.evaluate(service: service, stamp: stamp, session: "boot", uptime: 100, locked: locked, now: now)
        }
        let newer = "95 normal 80000000000 live hold boot newer-reason 85000000000 80000000000 10 0 2"
        let upgraded = disk(newer)
        expect(upgraded.verified && upgraded.detail.contains("原因未知") && upgraded.free == 80000000000,
               "升级时只要原因是新版文案，仍能核实动作和容量")
        expect(!disk(newer.replacingOccurrences(of: "85000000000", with: "40000000000")).verified,
               "未知文案不能绕过资源一致性校验")
        let good = "95 normal 80000000000 live allow boot"
        let enabled = disk(good)
        precondition(enabled.verified && !enabled.caution && enabled.free == 80000000000)
        precondition(!enabled.displayed(at: now.addingTimeInterval(11)).verified)
        precondition(!disk(good, locked: true).verified && !disk(good, service: nil).verified)
        precondition(!disk(good, service: .init(code: 113, text: "")).verified)
        precondition(!disk(good, service: .init(code: 0, text: "\tstate = running")).verified)
        for invalid in ["84 normal 80000000000 live allow boot", "95 normal 80000000000 live allow old", "95 normal 80000000000 recovery hold boot",
                        "95 unknown -1 live stop boot", "101 normal 1 live allow boot", "95 normal 1 live allow boot", "95 critical 1 live allow boot", "bad"] {
            precondition(!disk(invalid).verified)
        }
        let hold = disk("97 restricted 19000000000 live hold boot")
        precondition(hold.verified && hold.caution)
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("heartbeat")
            let tick = Int(ProcessInfo.processInfo.systemUptime)
            try! "\(tick) normal 80000000000 live allow boot".write(to: file, atomically: true, encoding: .utf8)
            var feed = DiskStatus.updates(file: file, session: "boot", service: { running }).makeAsyncIterator()
            let first = await feed.next()
            expect(first?.free == 80000000000, "打开概览立即读取心跳")
            try! "\(tick) restricted 19000000000 live hold boot".write(to: file, atomically: true, encoding: .utf8)
            let changed = Date()
            let next = await feed.next()
            print("心跳替换至概览更新", Date().timeIntervalSince(changed), "秒")
            expect(next?.free == 19000000000 && next?.caution == true, "心跳原子替换后无需手动刷新")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let control = Control(directory: dir, session: "boot")
            var guardian = Guardian(control: control) { false }
            guardian.accept(Reading(seconds: 99, container: 85000000000, data: 80000000000,
                                    objects: 10, swap: 0, pressure: 2))
            let status = disk(try! String(contentsOf: control.heartbeat, encoding: .utf8))
            expect(status.verified && status.detail.contains("内存压力") && !control.ready(at: 100),
                   "剩余空间充足时，暂停原因应显示内存压力并禁止派发")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = MinuteHistory(directory: dir)
            let start = Date(timeIntervalSince1970: 1800000000)
            let sample = Reading(seconds: 42, container: 85000000000, data: 80000000000,
                                 objects: 10, swap: 0, pressure: 1)
            for offset in [0, 5, 60, 86340] {
                try! archive.append(sample, at: start.addingTimeInterval(Double(offset)))
            }
            let points = SpacePoint.sample(history: archive, legacy: "", now: start.addingTimeInterval(86400))
            expect(points.map(\.gb) == [85,85,85] && points.map(\.segment) == [0,0,1],
                   "每分钟只保存一次 APFS 容量，跨睡眠保留断点")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let control = Control(directory: dir, session: "boot")
            var guardian = Guardian(control: control) { false }
            guardian.accept(Reading(seconds: 10, container: 85000000000, data: 80000000000,
                                    objects: 10, swap: 0, pressure: 1))
            let history = MinuteHistory(directory: dir)
            for _ in 0..<50 where history.recent(at: Date()).isEmpty {
                try? await Task.sleep(for: .milliseconds(20))
            }
            expect(history.recent(at: Date()).last?.bytes == 85000000000, "无需查看器也能记录历史")
            let blocked = dir.appendingPathComponent("minutes")
            try! FileManager.default.removeItem(at: blocked)
            try! FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            var restarted = Guardian(control: control) { false }
            let action = restarted.accept(Reading(seconds: 20, container: 19000000000, data: 21000000000,
                                                  objects: 10, swap: 0, pressure: 1))
            expect(action == .hold && !control.ready(at: 20), "历史不可写时仍暂停派发")
        }
        do {
            let start = Date(timeIntervalSince1970: 1800000000)
            let high = MinuteHistory.Point(date: start, bytes: 51000000000)
            let low = MinuteHistory.Point(date: start.addingTimeInterval(1800), bytes: 29000000000)
            let alerts = SpaceAlerts.due([high, low], at: low.date, sent: [:])
            expect(alerts == [.drop, .low], "半小时骤降超过 20 GB 且低于 30 GB 触发两项提醒")
            expect(SpaceAlerts.due([high, low], at: low.date, sent: [.drop: start.addingTimeInterval(30),
                   .low: start]).isEmpty, "重启后仍按上次成功提醒时间去重")
            expect(SpaceAlerts.due([high, low], at: low.date.addingTimeInterval(3600), sent: [:]).isEmpty,
                   "过期样本不能触发新提醒")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            do {
                try AlertAgent(directory: dir).check(history: MinuteHistory(directory: dir))
                expect(false, "用户会话看不到 Guardian 历史时不能静默成功")
            } catch AlertAgent.Failure.unavailable {} catch { expect(false, "应报告数据源不可用") }
            let noon = ISO8601DateFormatter().date(from: "2026-12-30T12:00:00+08:00")!
            let joint = [MinuteHistory.Point(date: noon.addingTimeInterval(-1200), bytes: 65000000000),
                         MinuteHistory.Point(date: noon, bytes: 21000000000)]
            let jointDir = dir.appendingPathComponent("joint")
            var attempted = [String]()
            do {
                try AlertAgent(directory: jointDir).run(points: joint, now: noon, notify: { message in
                    attempted.append(message)
                    return attempted.count != 1
                }, diagnose: {})
                expect(false, "单项通知失败需报告")
            } catch AlertAgent.Failure.delivery {} catch { expect(false, "应报告通知失败") }
            expect(attempted.count == 2, "首项失败不能阻塞其他通知")
            try! AlertAgent(directory: jointDir).run(points: [], now: noon.addingTimeInterval(60),
                notify: { attempted.append($0); return true }, diagnose: {})
            expect(attempted.count == 3 && attempted.last == attempted.first, "重启后仅重试失败项")
            let night = ISO8601DateFormatter().date(from: "2026-12-30T22:30:00+08:00")!
            let morning = night.addingTimeInterval(30600)
            let points = [MinuteHistory.Point(date: night.addingTimeInterval(-1200), bytes: 65000000000),
                          MinuteHistory.Point(date: night, bytes: 41000000000)]
            var notices = [String]()
            var scans = 0
            func run(_ at: Date, success: Bool) throws {
                try AlertAgent(directory: dir).run(points: points, now: at, notify: { message in
                    notices.append(message)
                    return success
                }, diagnose: { scans += 1 })
            }
            try! run(night, success: true)
            expect(notices.isEmpty && scans == 1, "夜间只诊断，通知延至早晨")
            do { try run(morning, success: false); expect(false, "通知失败应报告") } catch {}
            try! run(morning.addingTimeInterval(60), success: true)
            try! run(morning.addingTimeInterval(120), success: true)
            expect(notices.count == 2 && notices.last!.contains("骤降") && scans == 1,
                   "退出后重试失败的通知，成功后不重复")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = MinuteHistory(directory: dir)
            let start = Date(timeIntervalSince1970: 1800000000)
            let sample = Reading(seconds: 42, container: 85000000000, data: 80000000000,
                                 objects: 10, swap: 0, pressure: 1)
            for i in 0..<1440 { try! archive.append(sample, at: start.addingTimeInterval(Double(i * 60))) }
            let end = start.addingTimeInterval(86340)
            let points = SpacePoint.sample(history: archive, legacy: "", now: end)
            expect(points.count == 1440 && points.first?.id == start && points.last?.id == end,
                   "近 24 小时曲线覆盖 1440 个分钟点")
            let old = stride(from: 0, to: 1440, by: 30).map { points[$0] }
            let day = archive.recent(at: end)
            expect(!SpaceComparison(legacy: old, minutes: [], now: end).complete &&
                   !SpaceComparison(legacy: old, minutes: Array(day.dropFirst()), now: end).complete &&
                   SpaceComparison(legacy: old, minutes: day, now: end).complete,
                   "没有新记录或缺分钟时不得把新旧对照判为完整")
            let drift = old.map { SpacePoint(id: $0.id, gb: 5, segment: 0) }
            expect(!SpaceComparison(legacy: drift, minutes: day, now: end).complete,
                   "覆盖完整但每个配对值都偏离时不能通过")
            expect(Host.diskHistory(history: archive, now: end).contains("Guardian") &&
                   Host.diskHistory(history: archive, now: end.addingTimeInterval(300)).contains("过期"),
                   "历史状态与曲线使用同一来源并标明断采")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let control = Control(directory: dir, session: "boot")
            var guardian = Guardian(control: control) { false }
            guardian.accept(Reading(seconds: 99, container: 85000000000, data: 80000000000,
                                    objects: 10, swap: 0, pressure: 1))
            let stamp = try! String(contentsOf: control.heartbeat, encoding: .utf8)
            let status = disk(stamp)
            expect(status.reading?.container == 85000000000 && status.free == 80000000000 &&
                   control.ready(at: 100), "概览同时保留 APFS 与保护判定容量")
            expect(!disk(stamp + " invalid").verified && !disk(stamp.replacingOccurrences(
                of: "85000000000", with: "40000000000")).verified, "拒绝损坏或矛盾的扩展心跳")
            guardian.accept(Reading(seconds: 100, container: 85000000000, data: 80000000000,
                                    objects: 10, swap: nil, pressure: 1))
            let missing = disk(try! String(contentsOf: control.heartbeat, encoding: .utf8))
            expect(!missing.verified && missing.detail.contains("不完整") && control.mustStop(at: 100),
                   "资源缺测时解释停止原因，不误报正常")
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let csv = [(-90000, "105"),(-7200, "100"),(-5400, "98"),(-3000, "NaN"),(-300, "80"),(600, "50")]
            .map { format.string(from: now.addingTimeInterval(Double($0.0))) + "," + $0.1 + ",0" }.joined(separator: "\n")
        precondition(SpacePoint.recent(csv, now: now).map(\.segment) == [0,0,1])

        precondition(Host.historyText("invalid", now: now).contains("异常"))
        precondition(Host.historyText("2020-01-01 00:00:00,NaN,1", now: now).contains("异常"))
        precondition(Host.historyText("2020-01-01 00:00:00,1,1", now: now).contains("超过"))
        do {
            expect(Level.evaluate(20_000_000_000) == .restricted, "20 GB 必须停发")
        }
        do {
            expect(Level.evaluate(15_000_000_000) == .emergency, "15 GB 含边界是紧急线")
        }
        do {
            var policy = Protection()
            expect(policy.observe(0, 20_000_000_000) == .hold, "20 GB 停发但不关机")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 20000000000)
            _ = policy.observe(30, 19500000000)
            expect(policy.observe(60, 19000000000) == .stop, "每分钟下降 1 GB 时提前停止负载")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 20000000000)
            _ = policy.observe(60, 19000000000)
            _ = policy.observe(120, 18000000000)
            _ = policy.observe(180, 17000000000)
            _ = policy.observe(240, 16000000000)
            expect(policy.observe(300, 15000000000) == .shutdown, "每分钟 1 GB 到 15 GB 不再等待")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 18300000000)
            _ = policy.observe(5, 18200000000)
            expect(policy.observe(10, 18200000000) == .stop, "18.5 GB 起即使降速也要求停止负载")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 15000002000)
            _ = policy.observe(5, 15000001000)
            expect(policy.observe(10, 15000000000) == .stop, "几 KB 抖动不构成失控")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 16000000000)
            _ = policy.observe(5, 15500000000)
            _ = policy.observe(10, 15000000000)
            expect(policy.observe(15, 14500000000) == .hold, "同事故不重复发关机")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 20000000000)
            _ = policy.observe(10, 19000000000)
            _ = policy.observe(20, 18000000000)
            _ = policy.observe(21, nil)
            expect(policy.observe(35, nil) == .shutdown, "已确认失控后连续失联 15 秒")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 16000000000)
            _ = policy.observe(5, 15500000000)
            _ = policy.observe(10, 15500000000)
            expect(policy.observe(15, 15000000000) == .shutdown, "连续下降中间读数持平仍可识别")
        }
        do {
            var policy = Protection()
            _ = policy.observe(0, 16000000000)
            _ = policy.observe(5, 15500000000)
            _ = policy.observe(10, 15100000000)
            expect(policy.observe(15, 64000000000) == .hold, "空间回升后事故锁不可自动解除")
        }
        do {
            var trace = [String]()
            var sentinel = Sentinel(recovering: false, perform: { trace.append($0.rawValue); return false })
            for (s, b): (Int, Int64) in [(0, 17), (5, 16), (10, 15)] {
                sentinel.tick(s, b * 1_000_000_000)
            }
            expect(trace.first == "lock" && trace.contains("stop") && trace.last == "shutdown",
                   "锁写入或停止失败仍要请求关机")
        }
        do {
            var events = [String]()
            var sentinel = Sentinel(recovering: true, perform: { events.append($0.rawValue); return true })
            let actions = [17,16,15,14,64].enumerated().map { sentinel.tick($0.offset * 5, Int64($0.element) * 1_000_000_000) }
            expect(events.isEmpty && actions.allSatisfy { $0 == .hold }, "带锁重启只进恢复模式，不再关机也不放行")
        }
        do {
            var events = [String]()
            var sentinel = Sentinel(recovering: false, perform: { events.append($0.rawValue); return $0 != .shutdown })
            for (i,b) in [17,16,15,14,13].enumerated() { sentinel.tick(i * 5, Int64(b) * 1_000_000_000) }
            expect(events.filter { $0 == "shutdown" }.count == 3, "关机请求被拒绝时限次重试")
        }
        do {
            let result = try? Command.replay(["0:20000","60:19000","120:18000","180:17000","240:16000","300:15000"])
            expect(result?.last == "300 shutdown", "公开回放入口使用秒和十进制 MB 并在 15 GB 请求关机")
        }
        do {
            let reading = Reading(seconds: 10, container: nil, data: 50_000_000_000, objects: nil, swap: nil, pressure: nil)
            expect(reading.free == nil, "Data 不能填补容器采样缺失")
        }
        do {
            let plist = ["Containers": [
                ["CapacityCeiling": 100, "CapacityInUse": 10, "Volumes": [["DeviceIdentifier":"diskX"]]],
                ["CapacityCeiling": 200, "CapacityInUse": 150, "Volumes": [["DeviceIdentifier":"diskY"]]]
            ]]
            expect(Reading.apfsFree(plist, device: "diskY") == 50, "按 Data 设备匹配容器而不是按第一个")
        }
        do {
            let live = Reading.sample()
            expect(live.description.contains("APFS") && live.description.contains("swap") && live.description.contains("对象") && live.description.contains("内存压力"), "只读快照须包含独立的资源字段")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let gate = Admission()
            expect(gate.check(base, current, bytes: 1_000_000, heavy: false) == .allow, "健康小任务可准入")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            expect(Admission().check(base, current, bytes: 1, heavy: true) == .isolationRequired, "重型任务禁止回落主机")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: nil)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            expect(Admission().check(base, current, bytes: 1, heavy: false) == .unknown, "压力读数不可见不准入")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 47_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            expect(Admission().check(base, current, bytes: 1, heavy: false) == .growth, "空间急降不得开始新任务")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 500000000, pressure: 1)
            expect(Admission().check(base, current, bytes: 1, heavy: false) == .growth, "swap 急升触发拒绝")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 30000, swap: 0, pressure: 1)
            expect(Admission().check(base, current, bytes: 1, heavy: false) == .growth, "对象爆增时不能只看容量")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let gate = Admission()
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                _ = gate.reserve("task-\(i)", base, current, bytes: 15_000_000_000)
            }
            expect(gate.reservationCount == 1, "两项预算不能并发占用同一份余量")
        }
        do {
            let base = Reading(seconds: 0, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let current = Reading(seconds: 5, container: 50_000_000_000, data: 48_000_000_000, objects: 200, swap: 0, pressure: 1)
            let gate = Admission()
            _ = gate.reserve("a", base, current, bytes: 1)
            gate.finish("a", exitConfirmed: false)
            expect(gate.reserve("b", base, current, bytes: 1) == .locked, "无法核实退出时整个队列停发")
        }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("incident")
            let store = IncidentLock(url: url)
            expect(!store.active && store.persist() && IncidentLock(url: url).active, "全新实例读到持久化事故锁")
        }
        do {
            let result = try? Command.replay(["0:15500","5:15000","10:14999","15:14999"])
            expect(result?.contains("10 shutdown") == false, "一次阶跃后 1 MB 抖动不算持续恶化")
        }
        do {
            let result = try? Command.replay(["0:20000","1:19000","2:18000","3:18000","18:?","23:?"])
            expect(result?.last == "23 shutdown", "一次读数持平不能抹掉刚刚确认的危险")
        }
        do {
            let result = try? Command.replay(["0:16000","5:15000","10:14000","15:14000","20:14000"])
            expect(result?.last == "20 hold", "成功下发后不重复")
            let invalid = try? Command.replay(["0:21000","5:17000","10:19000","15:14999"])
            expect(invalid?.last == "15 stop", "回升后单独一次下跌不能触发关机")
        }
        do {
            let input = """
            [{"source":"run.sh","entry":"daily","purpose":"采样","output":"logs","impact":"停止更新"},
             {"source":"run.sh","entry":"manual"}]
            """
            let rows = try? Catalog.rows(Data(input.utf8))
            expect(rows == ["run.sh | 采样 | daily、manual | logs | 停止更新"], "同一正本的多个触发入口在一行展示")
        }
        do {
            let input = #"[{"entry":"old"},{"entry":"another"}]"#
            let rows = try? Catalog.rows(Data(input.utf8))
            expect(rows?.count == 2, "两个无法定位正本的历史标签不能合并成同一脚本")
        }
        do {
            let input = #"[{"entry":"forged\nrow"}]"#
            expect((try? Catalog.rows(Data(input.utf8))) == nil, "入口不得伪造多行终端输出")
        }
        do {
            let result = try? Command.replay(["0:19000","5:18000","10:17000","15:17000","40:17000","45:?","60:?"])
            expect(result?.last == "60 hold", "稳定恢复后严重失联证据必须失效")
        }
        do {
            let result = try? Command.replay(["0:17000","5:15500","10:15001","80:15001","85:15000"])
            expect(result?.last == "85 stop", "稳定一分钟后不得把很早的跌幅用于当前关机")
        }
        print("PASS · 空间边界、未知状态、退出码、禁用记录、标签与触发条件")
    }
}
