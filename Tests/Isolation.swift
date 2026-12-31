import Foundation

func expect(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL · " + message); exit(1) }
}

@main enum Isolation {
    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "claim" {
            exit(Slot.run(URL(fileURLWithPath: CommandLine.arguments[2])) { .finished(0) })
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let dir = root.appendingPathComponent("last-clue")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var baseline = true
            var monitor = Guardian(control: state, collectWriter: {
                defer { baseline = false }
                return baseline ? "writer=unknown" : "writer=456 born=1 logicalDelta=512"
            }, requestPowerOff: { fatalError() })
            monitor.accept(Reading(seconds: 0, container: 29_000_000_000, data: 29_000_000_000,
                                   objects: 100, swap: 0, pressure: 1))
            usleep(100_000)
            monitor.accept(Reading(seconds: 1, container: 29_000_000_000, data: 29_000_000_000,
                                   objects: 100, swap: 0, pressure: 1))
            usleep(100_000)
            monitor.accept(Reading(seconds: 2, container: 31_000_000_000, data: 31_000_000_000,
                                   objects: 100, swap: 0, pressure: 1))
            expect(state.history.contains("writer=456 ") && state.history.contains("observation=end"),
                   "结束时只取已完成的最后线索，不等待下一次调查")
        }
        do {
            let dir = root.appendingPathComponent("stable-recovery")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir, session: "new")
            expect(state.incident.persist(session: "old"), "模拟重启后的事故锁")
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            monitor.accept(Reading(seconds: 1, container: 80_000_000_000, data: 80_000_000_000,
                                   objects: 100, swap: 0, pressure: 1))
            expect(!state.ready(at: 1) && state.history.contains("writer=unsampled"),
                   "恢复锁继续禁止准入，主机正常时不因旧锁持续扫描进程")
        }
        do {
            let dir = root.appendingPathComponent("short-warning")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, collectWriter: { "writer=123 born=5 logicalDelta=1048576" },
                                   requestPowerOff: { fatalError() })
            for t in 0...20 {
                monitor.accept(Reading(seconds: t, container: 29_000_000_000, data: 29_000_000_000,
                                       objects: 100, swap: 0, pressure: 1))
                usleep(10_000)
            }
            let evidence = state.history.split(separator: "\n").filter { $0.contains("writer=123 ") }
            expect(evidence.count == 1, "短告警也保留首个有效线索，同一状态不逐秒落盘")
        }
        do {
            // A real writer outside Supervisor. Restrict enumeration to this disposable process.
            let file = root.appendingPathComponent("cat-output")
            try Data().write(to: file)
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            let input = Pipe()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/cat")
            child.standardInput = input
            child.standardOutput = output
            try child.run()
            defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
            let pid = child.processIdentifier
            var activity = Activity()
            let first = activity.sample { ids in ids[0] = pid; return 1 }
            expect(first == "writer=unknown", "新出现的外部进程只有基线")
            try input.fileHandleForWriting.write(contentsOf: Data(repeating: 42, count: 1_048_576))
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while try output.offset() < 1_048_576 && ProcessInfo.processInfo.systemUptime < deadline { usleep(10000) }
            try output.synchronize()
            let clue = activity.sample { ids in ids[0] = pid; return 1 }
            expect(clue.contains("writer=\(pid) ") && clue.contains("logicalDelta=") && child.isRunning,
                   "未登记进程可被识别，只有写入线索不能终止它")
        }
        do {
            let dir = root.appendingPathComponent("incident-summary")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            for (t, mb) in [(0,80000),(5,79000),(10,78000),(15,77900),(20,77900)] {
                let bytes = Int64(mb) * 1_000_000
                monitor.accept(Reading(seconds: t, container: bytes, data: bytes, objects: 5, swap: 0, pressure: 1))
            }
            expect(state.history.contains("observation=start") &&
                   state.history.contains("observation=end startTick=10 freeDelta=-100000000"),
                   "短时高水位调查保留开始和结束读数，净变化从调查起点计算")
        }
        do {
            let probe = WriterProbe { "writer=123 born=1 logicalDelta=5000" }
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while probe.recent() == "writer=unknown" && ProcessInfo.processInfo.systemUptime < deadline {
                usleep(10_000)
            }
            expect(probe.recent().contains("writer=123"), "本轮能读取已完成的线索")
            probe.endObservation()
            expect(probe.recent() == "writer=unknown", "下一次异常不采用上轮结果或未完成的采样")
        }
        do {
            let dir = root.appendingPathComponent("rapid")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            for (i, mb) in [80000, 76000, 76000, 75500, 75000, 75000, 75200].enumerated() {
                let free = Int64(mb) * 1_000_000
                let action = monitor.accept(Reading(seconds: 5*i, container: free, data: free,
                                                    objects: 100, swap: 0, pressure: 1))
                expect(action == .allow && state.ready(at: 5*i), "高水位调查不停止任务")
                expect(monitor.nextInterval == (i == 4 ? 1 : 5), "高水位仅连续两个窗口快速消耗才提频，稳定后退出")
            }
            expect(state.history.contains("rapid=true") && !state.incident.active, "提前调查进入事件记录，不落事故锁")
        }
        do {
            let state = Control(directory: root)
            expect(!state.ready(at: 0), "没有守护服务时禁止新任务")
        }
        do {
            let state = Control(directory: root)
            var guardService = Guardian(control: state, requestPowerOff: { false })
            guardService.receive(10, free: 50_000_000_000)
            let reader = Control(directory: root)
            expect(!reader.incident.active && reader.ready(at: 15), "健康心跳独立于事故锁")
            let start = ProcessInfo.processInfo.systemUptime
            var polls = 0
            let result = Supervisor.run(["/bin/sleep", "8"], seconds: 10) {
                polls += 1
                if polls == 2 { guardService.receive(11, free: 50_000_000_000, restriction: .stop) }
                return reader.mustStop(at: 11)
            }
            expect(result == .finished(75) && !reader.incident.active &&
                   ProcessInfo.processInfo.systemUptime - start < 3, "运行中收到停止心跳应立即终止，无需事故锁")
            guardService.receive(12, free: 50_000_000_000)
            expect(state.ready(at: 15) && !state.ready(at: 28), "健康心跳才放行，失联关闭入口")
        }
        do {
            let state = Control(directory: root)
            var power = 0
            var service = Guardian(control: state, requestPowerOff: { power += 1; return true })
            service.receive(20, free: 20_000_000_000)
            expect(!state.ready(at: 20) && !state.mustStop(at: 20), "20 GB 只关入口")
            service.receive(80, free: 19_000_000_000)
            expect(state.mustStop(at: 80) && state.incident.active, "停止指令应跨进程可见")
            service.receive(140, free: 15_000_000_000)
            expect(power == 1, "持续恶化直达关机")
            var reboot = Guardian(control: Control(directory: root, session: "second"), requestPowerOff: { power += 1; return true })
            for i in 1...4 { reboot.receive(i, free: Int64(15-i) * 1_000_000_000) }
            expect(power == 1 && !state.ready(at: 4), "重启锁保持且不再关机")
        }
        do {
            let slot = root.appendingPathComponent("busy")
            let status = Slot.run(slot) {
                let rival = Process()
                rival.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                rival.arguments = ["claim", slot.path]
                try! rival.run()
                rival.waitUntilExit()
                expect(rival.terminationStatus == 75, "跨进程重复占用应拒绝")
                return .finished(9)
            }
            expect(status == 9 && Slot.run(slot) { .uncertain } == 74, "验证退出后才释放名额")
            expect(Slot.run(slot) { .finished(0) } == 75, "退出未核实则保留名额")
        }
        do {
            expect(Supervisor.run(["/bin/sh", "-c", "exit 17"], seconds: 2, stop: { false }) == .finished(17), "正常退出码应保留")
        }
        do {
            let start = ProcessInfo.processInfo.systemUptime
            let result = Supervisor.run(["/bin/sh", "-c", "trap \"\" TERM; sleep 4 & wait"], seconds: 1, stop: { false })
            expect(result == .finished(124) && ProcessInfo.processInfo.systemUptime - start < 3, "超时强停整个受控组并核验")
        }
        do {
            let state = Control(directory: root.appendingPathComponent("missing"))
            expect(Supervisor.run(["/bin/sleep", "2"], seconds: 4, stop: { state.mustStop(at: 100) }) == .finished(75), "心跳失联时终止已在运行的受控组")
        }
        do {
            let sandbox = Control(directory: root.appendingPathComponent("vm"))
            try FileManager.default.createDirectory(at: sandbox.directory, withIntermediateDirectories: false)
            var service = Guardian(control: sandbox, requestPowerOff: { false })
            service.receive(1, free: 19_000_000_000)
            service.receive(61, free: 18_000_000_000)
            var powers = 0
            var restarted = Guardian(control: sandbox, requestPowerOff: { powers += 1; return true })
            for i in 1...3 { restarted.receive(61+i, free: Int64(18-i) * 1_000_000_000) }
            expect(powers == 1, "同次开机中守护服务重启不能吞掉持续危险")
        }
        do {
            let path = root.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            let old = Control(directory: path, session: "A")
            var service = Guardian(control: old, requestPowerOff: { false })
            service.receive(3, free: 40_000_000_000)
            expect(!Control(directory: path, session: "B").ready(at: 4), "跨重启的旧心跳无效")
        }
        do {
            let folder = root.appendingPathComponent("independent")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let state = Control(directory: folder)
            var power = 0
            var watcher = Guardian(control: state, requestPowerOff: { power += 1; return true })
            let inputs: [Int64] = [24, 20, 19, 15]
            for (index, value) in inputs.enumerated() {
                let sample = Reading(seconds: index * 60, container: value * 1_000_000_000, data: 25_000_000_000, objects: 32, swap: 0, pressure: 1)
                watcher.accept(sample)
            }
            expect(power == 1 && state.incident.active, "独立监控即便没有受控任务也必须以容器较低值触发")
        }
        do {
            let dir = root.appendingPathComponent("blind")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var service = Guardian(control: state, requestPowerOff: { false })
            service.receive(1, free: 50_000_000_000)
            for second in 2...20 { service.receive(second, free: nil) }
            expect(!state.ready(at: 20) && state.mustStop(at: 20), "持续缺测不能靠无效心跳续命")
        }
        do {
            let folder = root.appendingPathComponent("offline")
            let state = Control(directory: folder)
            var requests = 0
            var service = Guardian(control: state, requestPowerOff: { requests += 1; return true })
            for t in 0...2 { service.receive(t, free: Int64(17-t) * 1_000_000_000) }
            expect(requests == 1 && !state.ready(at: 3), "状态目录不可写也不阻止关机请求")
        }
        do {
            let marker = root.appendingPathComponent("replaced")
            let status = Slot.run(marker) {
                try! FileManager.default.moveItem(at: marker, to: root.appendingPathComponent("old"))
                try! Data("unrelated".utf8).write(to: marker)
                return .finished(0)
            }
            expect(status == 74 && (try? Data(contentsOf: marker)) == Data("unrelated".utf8), "队列标记被替换时不能删别人的文件")
        }
        do {
            let low = Reading(seconds: 1, container: 16_000_000_000, data: 16_000_000_000, objects: 42, swap: 0, pressure: 1)
            let blind = Reading(seconds: 2, container: nil, data: 16_000_000_000, objects: 42, swap: 0, pressure: 1)
            expect(low.complete && !blind.complete, "低水位有效样本可以验收采集，不能当作准入许可")
        }
        do {
            let dir = root.appendingPathComponent("no-session")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir, session: "")
            var requests = 0
            var service = Guardian(control: state, requestPowerOff: { requests += 1; return true })
            for t in 0...2 { service.receive(t, free: Int64(17-t) * 1_000_000_000) }
            expect(requests == 0 && !state.ready(at: 3), "缺少开机身份不能进入演练或放行")
        }
        do {
            let url = root.appendingPathComponent("generation")
            let lock = IncidentLock(url: url)
            expect(lock.persist(session: "one") && lock.persist(session: "one"), "同一开机重复持久化幂等")
            expect(!lock.persist(session: "two") && lock.belongs(to: "one"), "后一次开机不得覆盖原始事故身份")
            let torn = IncidentLock(url: root.appendingPathComponent("torn"))
            expect(torn.persist() && !torn.belongs(to: "") && !torn.persist(session: "one"), "缺失身份的中断写入只允许恢复")
        }
        do {
            let reply = SystemTool.run(["/usr/bin/printf", "capacity=17"], timeout: 2)
            expect(reply?.status == 0 && reply?.data == Data("capacity=17".utf8), "无外部 timeout 工具也可采集系统命令结果")
        }
        do {
            let start = ProcessInfo.processInfo.systemUptime
            var timedOut = false
            let reply = SystemTool.run(["/bin/sleep", "2"], timeout: 0.15, onTimeout: { timedOut = true })
            expect(timedOut && reply == nil && ProcessInfo.processInfo.systemUptime - start < 1.5, "系统工具挂起时按本地时钟超时，不能把无输出当成功")
        }
        do {
            let output = SystemTool.run(["/usr/bin/head", "-c", "4194305", "/dev/zero"], timeout: 5)
            expect(output == nil, "系统工具输出超过 4 MiB 必须拒绝")
        }
        do {
            let dir = root.appendingPathComponent("slow-list")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, collectWriter: { "writer=unknown" }, requestPowerOff: { fatalError() })
            var fs = statfs()
            expect(statfs("/System/Volumes/Data", &fs) == 0, "读取测试机 Data 设备")
            let id = withUnsafeBytes(of: fs.f_mntfromname) {
                String(decoding: $0.dropFirst(5).prefix { $0 != 0 }, as: UTF8.self)
            }
            let info = try PropertyListSerialization.data(fromPropertyList: [
                "DeviceIdentifier": id, "APFSContainerSize": 500_000_000_000,
                "APFSContainerFree": 128_000_000_000, "FreeSpace": 0
            ], format: .xml, options: 0)
            let sample = Reading.sample { args, _, timeout in
                if args == ["/usr/sbin/diskutil", "info", "-plist", "/System/Volumes/Data"] {
                    return .init(status: 0, data: info)
                }
                timeout()
                return nil
            }
            expect(sample.container == 128_000_000_000, "全盘枚举超时时仍可取得 Data 所在容器的实时容量")
            monitor.accept(Reading(seconds: 100, container: sample.container, data: 127_000_000_000,
                                   objects: 100, swap: 0, pressure: 1))
            expect(state.ready(at: 100) && state.summary(at: 100).contains("free=127000000000 "),
                   "全盘枚举阻塞不应中断有完整读数的任务，仍取较小值")
            let legacy = try PropertyListSerialization.data(fromPropertyList: [
                "Containers": [["Volumes": [["DeviceIdentifier": id]], "CapacityCeiling": 500_000_000_000,
                                "CapacityFree": 15_000_000_000]]
            ], format: .xml, options: 0)
            let partial = try PropertyListSerialization.data(fromPropertyList: ["DeviceIdentifier": id],
                                                              format: .xml, options: 0)
            let compatible = Reading.sample { args, budget, _ in
                expect(budget > 0 && budget <= 6, "兼容查询不得延长原有采样预算")
                return .init(status: 0, data: args.contains("list") ? legacy : partial)
            }
            expect(compatible.container == 15_000_000_000, "定向结果缺少容器字段时仍能识别原接口报告的危险容量")
            let failed = Reading.sample { _, _, timeout in
                timeout()
                return nil
            }
            monitor.accept(failed)
            expect(state.mustStop(at: failed.seconds) && state.summary(at: failed.seconds).contains("free=-1 "),
                   "无实时容器读数时禁止沿用先前容量")
            expect(state.history.contains("apfsQuery=timeout ") && state.history.contains("apfsMs="),
                   "私有事件须区分 APFS 超时并记录耗时")
            let invalid = Reading.sample { _, _, _ in .init(status: 0, data: Data()) }
            monitor.accept(invalid)
            expect(state.mustStop(at: invalid.seconds) && state.history.contains("apfsQuery=plist "),
                   "连续缺测时仍须区分无效 plist 与超时")
        }
        do {
            var info: [String: Any] = ["DeviceIdentifier": "diskX", "APFSContainerSize": 100,
                                       "APFSContainerFree": 31, "FreeSpace": 0]
            expect(Reading.apfsFree(info, device: "diskX") == 31, "Data 定向查询须读取容器空闲量，不能使用卷 FreeSpace")
            expect(Reading.apfsFree(info, device: "diskY") == nil, "拒绝其他设备的容器读数")
            info["APFSContainerFree"] = 101
            expect(Reading.apfsFree(info, device: "diskX") == nil, "拒绝超过容器大小的读数")
            for invalid in [NSNumber(value: false), NSNumber(value: 0.1)] {
                info["APFSContainerFree"] = invalid
                expect(Reading.apfsFree(info, device: "diskX") == nil, "不能把布尔或小数容量当成满盘")
            }
            info["APFSContainerFree"] = 0
            expect(Reading.apfsFree(info, device: "diskX") == 0, "满盘是有效危险读数")
        }
        do {
            let direct = ["Containers": [["CapacityCeiling": 100, "CapacityFree": 31, "Volumes": [["DeviceIdentifier": "diskX"]]]]]
            expect(Reading.apfsFree(direct, device: "diskX") == 31, "支持容器直接提供的空闲字节")
        }
        do {
            let conflict = ["Containers": [["CapacityCeiling": 100, "CapacityInUse": 78, "CapacityFree": 99, "Volumes": [["DeviceIdentifier": "diskX"]]]]]
            expect(Reading.apfsFree(conflict, device: "diskX") == nil, "矛盾的容量报告不得放行")
        }
        do {
            let dir = root.appendingPathComponent("monitor")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let control = Control(directory: dir)
            var monitor = Guardian(control: control, requestPowerOff: { false })
            monitor.accept(Reading(seconds: 10, container: 30_000_000_000, data: 31_000_000_000, objects: 50, swap: 0, pressure: 1))
            expect(monitor.nextInterval == 2 && control.ready(at: 10), "30 GB 加密采样但允许健康轻任务")
            monitor.accept(Reading(seconds: 12, container: 20_000_000_000, data: 21_000_000_000, objects: 55, swap: 0, pressure: 1))
            expect(monitor.nextInterval == 1 && !control.ready(at: 12), "20 GB 每秒采样并停发")
        }
        do {
            let dir = root.appendingPathComponent("memory")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            for (i, p) in [Int32(1), 2, 4].enumerated() {
                let result = monitor.accept(Reading(seconds: i, container: 80_000_000_000, data: 80_000_000_000, objects: 50, swap: 0, pressure: p))
                expect(result == [Action.allow, .hold, .stop][i], "内存警告暂停派发，严重时停受控任务，不触发关机")
            }
            expect(state.mustStop(at: 2), "停止传给执行器")
        }
        do {
            let dir = root.appendingPathComponent("velocity")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            for i in 0...2 {
                let reading = Reading(seconds: 6*i, container: 50_000_000_000, data: 50_000_000_000, objects: 50 + Int64(i)*5000, swap: Int64(i)*50_000_000, pressure: 1)
                let action = monitor.accept(reading)
                expect(action == [Action.allow, .hold, .stop][i], "连续两个窗口 swap 或对象急增才终止受控组")
            }
            expect(!state.incident.active, "仅资源突增不用写永久磁盘事故锁")
        }
        do {
            let dir = root.appendingPathComponent("history")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var monitor = Guardian(control: state, requestPowerOff: { false })
            for i in 0...3 {
                let gb: [Int64] = [30, 19, 17, 15]
                monitor.accept(Reading(seconds: 10*i, container: gb[i]*1_000_000_000, data: 31_000_000_000, objects: 50, swap: 0, pressure: 1))
            }
            let events = state.history
            expect(events.contains("level=warning") && events.contains("action=stop") && events.contains("action=shutdown") && events.contains("free=15000000000") && events.contains("power=rejected"), "记录预警、事故与关机请求结果")
        }
        do {
            let dir = root.appendingPathComponent("bounded")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            for i in 0..<400 { state.record("event=\(i) " + String(repeating: "x", count: 200)) }
            expect(state.history.utf8.count <= 65536 && state.history.contains("event=399 "), "事故记录限长并保留最新一条")
        }
        do {
            var census = Activity()
            let start = Activity.Counter(pid: 90, born: 1, bytes: 1024)
            _ = census.update([start, .init(pid: 91, born: 5, bytes: 5000)])
            let leader = census.update([.init(pid: 90, born: 1, bytes: 3024), .init(pid: 91, born: 6, bytes: 99999)])
            expect(leader?.pid == 90 && leader?.bytes == 2000, "按进程写入增量记录线索，排除 PID 复用")
        }
        do {
            var activity = Activity()
            let start = ProcessInfo.processInfo.systemUptime
            let clue = activity.sample()
            expect(clue == "writer=unknown" && ProcessInfo.processInfo.systemUptime - start < 1, "首轮进程采样无基线时不能归因")
        }
        do {
            let folder = root.appendingPathComponent("watch")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let state = Control(directory: folder)
            var monitor = Guardian(control: state, requestPowerOff: { false })
            let result = monitor.accept(Reading(seconds: 1, container: 28_000_000_000, data: 29_000_000_000, objects: 100, swap: 0, pressure: 1))
            expect(result == .allow && state.history.contains("writer=unknown") && state.summary(at: 2).contains("warning") && state.summary(at: 17).contains("stale"), "预警与过期状态对 CLI 可见")
        }
        do {
            let dir = root.appendingPathComponent("resident")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir)
            var requests = 0
            var service = Guardian(control: state, requestPowerOff: { requests += 1; return true })
            var samples = [Int64(21), 19, 17, 15].enumerated().makeIterator()
            var intervals: [UInt32] = []
            service.serve(next: {
                guard let (t, value) = samples.next() else { return nil }
                return Reading(seconds: t * 5, container: value*1_000_000_000, data: 31_000_000_000, objects: 1, swap: 0, pressure: 1)
            }, pause: { intervals.append($0) })
            expect(requests == 1 && intervals == [2, 1, 1, 1] && state.incident.active, "常驻循环持续采集并独立执行保护")
        }
        do {
            let makeSample: (Int, Int64) -> Reading = { time, free in
                Reading(seconds: time, container: free, data: 40_000_000_000, objects: 50, swap: 0, pressure: 1)
            }
            let stable = [0, 15, 30].map { makeSample($0, 35_000_000_000) }
            expect(Command.clearance(stable), "高于 30 GB 且稳定 30 秒可人工验收")
            expect(!Command.clearance(Array(stable.prefix(2))) && !Command.clearance([stable[0], makeSample(15, 30_000_000_000), stable[2]]), "中间一次低位或不足观察窗口均不可恢复")
        }
        do {
            let dir = root.appendingPathComponent("reboot-risk")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let state = Control(directory: dir, session: "new")
            expect(state.incident.persist(session: "prior"), "旧事故锁已设")
            var monitor = Guardian(control: state, requestPowerOff: { fatalError() })
            monitor.accept(Reading(seconds: 1, container: 12_000_000_000, data: 13_000_000_000, objects: 5, swap: 0, pressure: 1))
            let summary = state.summary(at: 2)
            expect(summary.contains("level=critical") && summary.contains("mode=recovery") && state.summary(at: 18).contains("stale") && !state.ready(at: 2), "恢复锁独立于当前危险水位和采样新鲜度")
        }
        do {
            let slow = WriterProbe { Thread.sleep(forTimeInterval: 0.6); return "writer=delayed" }
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<3 { expect(slow.recent() == "writer=unknown", "等待进程统计时应返回未知") }
            expect(ProcessInfo.processInfo.systemUptime - start < 0.4, "进程统计不得阻塞关机与心跳")
        }
        do {
            let folder = root.appendingPathComponent("previous")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let state = Control(directory: folder)
            try Data("retained".utf8).write(to: folder.appendingPathComponent("events.previous"))
            expect(state.history == "retained", "当前日志无法创建时仍能读取上一代记录")
        }
        do {
            let done = SystemTool.run(["/bin/sh", "-c", "/bin/sleep 0.7 & exit 0"], timeout: 1)
            expect(done?.status == 0, "系统子命令成功退出，后台进程暂持输出管道时仍能核验退出状态")
        }
        do {
            var launched = 0
            let tool = SystemTool.run(["/bin/sh", "-c", "/bin/sleep 0.7 & echo ignored; exit 0"], timeout: 0.4, statusOnly: true, onLaunch: { launched += 1 })
            expect(tool?.status == 0 && tool?.data.isEmpty == true && launched == 1, "仅检查退出码时不依赖输出管道并在启动后立即报告")
            let failed = SystemTool.run(["/nonexistent/machost-tool"], timeout: 0.5, statusOnly: true, onLaunch: { launched += 1 })
            expect(failed == nil && launched == 1, "未启动的命令不得记录为已派发")
        }
        do {
            let folder = root.appendingPathComponent("dispatch")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let state = Control(directory: folder, session: "old")
            let reading = Reading(seconds: 53, container: 14_999_990_000, data: 15_500_000_000, objects: 1, swap: 0, pressure: 1)
            state.recordDispatch(reading)
            expect(state.history.contains("boot=old tick=53 level=critical action=shutdown power=dispatched free=14999990000") && !state.history.contains("power=accepted"), "关机进程启动即保留原开机标识与临界实测值，不能冒充命令成功")
        }
        print("PASS · isolated")
    }
}
