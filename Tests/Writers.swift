import Foundation

func expect(_ ok: Bool, _ message: String) { if !ok { print("FAIL · " + message); exit(1) } }

// test: real kernel evidence from own short-lived writers, with a recorder in place of signals. Safe on a host.
// identity: real signals, only inside the disposable guest and only as root.
// Otherwise one bounded writer: at most 3 GB of new data and 900 seconds.
@main enum Runaway {
    static func virtual() -> Bool {
        var model = [CChar](repeating: 0, count: 128)
        var size = model.count
        return sysctlbyname("hw.model", &model, &size, nil, 0) == 0 && String(cString: model).hasPrefix("VirtualMac")
    }

    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 2, args[1] == "identity" { try identity(); return }
        if args.count == 2, args[1] == "test" { rules(); try permission(); try evidence(); return }
        guard args.count >= 4, let megabytes = Double(args[3]), megabytes > 0, megabytes <= 200 else { exit(64) }
        let folder = URL(fileURLWithPath: args[2], isDirectory: true)
        if args.contains("stubborn") { signal(SIGTERM, SIG_IGN) }
        // Real data, so compression and sparse files cannot hide the growth.
        let block = (0..<8192).flatMap { _ in withUnsafeBytes(of: UInt64.random(in: 0 ... .max)) { Array($0) } }
        let chunk = Data(block)
        let start = ProcessInfo.processInfo.systemUptime
        var written = 0
        var count = 0
        func open(_ name: String) throws -> FileHandle {
            let url = folder.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try FileHandle(forWritingTo: url)
        }
        let file = ["small", "replace"].contains(args[1]) ? nil : try open(args[1] + "-\(getpid())")
        if args[1] == "overwrite" { for _ in 0..<320 { try file?.write(contentsOf: chunk) } }
        while args[1] == "overwrite" || args[1] == "replace" || written < 3_000_000_000 {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if elapsed > 900 { break }
            if Double(written) > elapsed * megabytes * 1e6 { usleep(2000); continue }
            switch args[1] {
            case "small":
                // Same shape as the 30 December incident: one helper, endless new files.
                try chunk.write(to: folder.appendingPathComponent("item-\(getpid())-\(count)"))
            case "replace":
                try chunk.write(to: folder.appendingPathComponent("saved-\(getpid())"), options: .atomic)
            case "append": try file?.write(contentsOf: chunk)
            case "overwrite":
                if count % 320 == 0 { try file?.seek(toOffset: 0) }
                try file?.write(contentsOf: chunk)
            default: exit(64)
            }
            written += chunk.count
            count += 1
        }
    }

    static func rules() {
        typealias S = Finding.Suspect
        func who(_ lost: Int64, _ list: [S], _ others: Int64 = 0) -> Int? {
            Finding.culprit(lost: lost, suspects: list, others: others)
        }
        let grower = S(written: 100, direct: 100, growing: true)
        let database = S(written: 400, overwriting: true)
        expect(who(100, [grower]) == 0 && who(100, [database, grower]) == 1 && who(100, [grower, database]) == 0,
               "写得最多的覆盖写不背锅，真正增长的一方与排名无关")
        expect(who(100, [S(written: 400)]) == nil && who(100, [database]) == nil, "只有写入量没有净增长时未知")
        expect(who(100, [grower], 50) == nil, "其他进程的写入足以解释时未知")
        // Shares are fractions of the loss: 60 of 100 is enough, 59 is not.
        expect(who(100, [S(written: 60, direct: 60, growing: true)], 40) == 0 &&
               who(100, [S(written: 59, direct: 59, growing: true)]) == nil &&
               who(100, [S(written: 60, direct: 60, growing: true)], 41) == nil, "六成和四成边界")
        // Writers that were examined closely still count against the candidate unless proven harmless.
        expect(who(100, [grower, S(written: 41)]) == nil && who(100, [grower, S(written: 40)]) == 0 &&
               who(100, [grower, S(written: 30)], 11) == nil, "被细看的其他写入者照样计入")
        expect(who(200, [grower, grower]) == nil, "两个进程各占一半时未知")
        expect(who(1000, [grower]) == nil && who(0, [grower]) == nil, "只解释小部分或主机没有下降时未知")
        expect(who(100, [S(written: 10, direct: 100, growing: true)]) == nil, "别人写大了它打开的文件时未知")
        expect(who(100, [S(written: 110, born: 20, survived: 19)]) == 0, "大量新建且留存的小文件可以归因")
        expect(who(100, [S(written: 110, born: 7, survived: 7)]) == nil && who(100, [S(written: 110, born: 20, survived: 3)]) == nil,
               "样本太少或文件大多已删除时未知")
        expect(who(100, [S(written: 110, born: 20, survived: 20, overwriting: true)]) == nil, "同时在覆盖旧文件时不能按比例估算")
        expect(!Finding.urgent(free: 18_000_000_000, lost: 5_000_000, seconds: 1), "慢速下载离关机线还远时不动")
        expect(Finding.urgent(free: 15_400_000_000, lost: 5_000_000, seconds: 1) &&
               Finding.urgent(free: 19_900_000_000, lost: 100_000_000, seconds: 1), "两分钟内将到关机线才处置")
        var activity = Activity()
        _ = activity.advance([.init(pid: 7, born: 1, bytes: 10)], at: 100)
        let deltas = activity.advance([.init(pid: 7, born: 1, bytes: 30), .init(pid: 8, born: 150, bytes: 40),
                                       .init(pid: 9, born: 50, bytes: 900)], at: 200).deltas
        expect(deltas == [.init(pid: 7, born: 1): 20, .init(pid: 8, born: 150): 40], "新进程计全部写入，刚能读取的旧进程只建基线")
    }

    static func permission() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("permission-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func guardian(_ name: String, boot: String = "test") throws -> Guardian {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Guardian(control: Control(directory: folder, session: boot), requestPowerOff: { false })
        }
        var live = try guardian("live")
        live.receive(1, free: 30_000_000_000)
        expect(!live.mayStopProcess, "空间充足时没有终止授权")
        live.receive(2, free: 18_000_000_000)
        expect(live.mayStopProcess, "磁盘规则要求停止时授权")
        live.receive(3, free: nil)
        expect(live.mayStopProcess, "单次读数失败不撤回刚给出的授权")
        live.receive(4, free: 25_000_000_000)
        expect(!live.mayStopProcess, "空间恢复立即撤回")
        live.receive(5, free: nil)
        expect(!live.mayStopProcess, "读数失败不能产生授权")
        var memory = try guardian("memory")
        memory.receive(1, free: 80_000_000_000, restriction: .stop)
        expect(!memory.mayStopProcess, "内存和 swap 规则不授权终止")
        expect(IncidentLock(url: root.appendingPathComponent("live/incident")).active, "事故锁照旧写入")
        var recovering = try guardian("live", boot: "next")
        recovering.receive(1, free: 16_000_000_000)
        expect(!recovering.mayStopProcess, "恢复模式不授权终止")
    }

    // Free space is computed from the files themselves, so other work on this machine cannot disturb the result.
    static func evidence() throws {
        struct Case { let name: String; let writers: [(String, String)]; var leak = 0.0; var armed = true; let expected: Int? }
        let cases = [
            Case(name: "追加写加更大的覆盖写", writers: [("overwrite", "16"), ("append", "4")], expected: 1),
            Case(name: "持续新建小文件加覆盖写", writers: [("small", "4"), ("overwrite", "8")], expected: 0),
            Case(name: "两个同等追加写", writers: [("append", "4"), ("append", "4")], expected: nil),
            Case(name: "覆盖写时空间被看不见的来源消耗", writers: [("overwrite", "4")], leak: 4e6, expected: nil),
            Case(name: "反复原子保存同一文件", writers: [("replace", "4")], leak: 4e6, expected: nil),
            Case(name: "主机规则未授权", writers: [("append", "4")], armed: false, expected: nil),
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runaway-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = NSLock()
        var failures: [String] = []
        DispatchQueue.concurrentPerform(iterations: cases.count) { index in
            let item = cases[index]
            let folder = root.appendingPathComponent("\(index)")
            try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let children = item.writers.map { mode, rate in
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = [mode, folder.path, rate]
                try! child.run()
                return child
            }
            defer { children.forEach { $0.terminate(); $0.waitUntilExit() } }
            usleep(300_000)
            let start = ProcessInfo.processInfo.systemUptime
            var signals: [Int32] = []
            var tools = Investigator.Tools()
            tools.step = 8_000_000
            tools.list = { ids in
                for (i, child) in children.enumerated() { ids[i] = child.processIdentifier }
                return Int32(children.count)
            }
            tools.free = {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                let used = names.reduce(Int64(0)) { sum, name in
                    var st = stat()
                    return lstat(folder.appendingPathComponent(name).path, &st) == 0 ? sum + st.st_blocks * 512 : sum
                }
                return 15_300_000_000 - used - Int64((ProcessInfo.processInfo.systemUptime - start) * item.leak)
            }
            tools.signal = { target, _ in signals.append(target.pid); return false }
            let investigator = Investigator(tools: tools)
            var last = ""
            while ProcessInfo.processInfo.systemUptime - start < 12 && signals.isEmpty {
                last = investigator.round(armed: { item.armed }, note: { _ in })
                usleep(200_000)
            }
            let wanted = item.expected.map { [children[$0].processIdentifier] } ?? []
            let attributed = item.armed || last.contains("cause=\(children[0].processIdentifier)x")
            lock.withLock { if signals != wanted || !attributed { failures.append("\(item.name): \(signals) \(wanted) \(last)") } }
        }
        expect(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS · \(cases.count) 组真实写入归因，全程未发信号")
    }

    // Root in the guest, against programs that know nothing about it.
    static func identity() throws {
        guard virtual(), geteuid() == 0 else { exit(77) }
        func start(_ script: String) throws -> Process {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            child.arguments = ["-n", "-u", "nobody", "/bin/sh", "-c", script]
            child.standardInput = FileHandle.nullDevice
            try child.run()
            return child
        }
        func pid(_ marker: String) -> Int32 {
            // sudo and a freshly booted guest can take a moment to start the target.
            for _ in 0..<50 {
                let reply = SystemTool.run(["/usr/bin/pgrep", "-n", "-f", marker], timeout: 3)
                if let found = reply.flatMap({ Int32(String(decoding: $0.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }) {
                    return found
                }
                usleep(100_000)
            }
            expect(false, "target never started: " + marker)
            return -1
        }
        let first = try start("exec /bin/sleep 61.25")
        guard let target = ProcessIdentity(pid("^/bin/sleep 61.25")) else { expect(false, "root obtains a foreign identity"); return }
        expect(target.running && ProcessIdentity.deliver(target, SIGTERM), "signal by identity")
        first.waitUntilExit()
        expect(!target.running && !ProcessIdentity.deliver(target, SIGKILL), "an exited identity is refused")

        // Same program and arguments again: a new identity, the old one stays invalid.
        let second = try start("exec /bin/sleep 61.25")
        guard let restarted = ProcessIdentity(pid("^/bin/sleep 61.25")) else { expect(false, "restarted identity"); return }
        expect(restarted != target && !ProcessIdentity.deliver(target, SIGKILL) && restarted.running, "restart is not the old target")
        expect(ProcessIdentity.deliver(restarted, SIGKILL), "clean up restart")
        second.waitUntilExit()

        // exec keeps the PID and must still invalidate the old identity.
        let third = try start("/bin/sleep 6; exec /bin/sleep 62.5")
        guard let shell = ProcessIdentity(pid("^/bin/sh -c /bin/sleep 6; exec")) else { expect(false, "shell identity"); return }
        sleep(4)
        guard let image = ProcessIdentity(pid("^/bin/sleep 62.5")) else { expect(false, "new image"); return }
        expect(image.pid == shell.pid && image != shell, "exec keeps the PID, not the identity")
        expect(!ProcessIdentity.deliver(shell, SIGKILL) && image.running, "a signal for the old image is refused")
        expect(ProcessIdentity.deliver(image, SIGKILL), "clean up exec")
        third.waitUntilExit()
        expect(ProcessIdentity(1) == nil && ProcessIdentity(0) == nil, "launchd and the kernel are never targets")
        print("PASS · kernel identity: exit, restart and exec all refuse the old target")
    }
}
