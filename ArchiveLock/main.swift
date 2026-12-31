import Darwin
import Foundation

let usage = """
archive-lock status                看归档是否锁好
archive-lock unlock 文件或文件夹…    解锁，每次都要 Touch ID 或密码。改完由下一次自动处理重新锁上
sudo archive-lock lock --now       立即锁上，不等每天的自动处理
archive-lock compare               立即比对一次
sudo archive-lock install --library 资料库 --copies 手填信息副本 归档文件夹…
sudo archive-lock uninstall        停掉自动任务，把所有文件还给你，删除本工具
"""
let tool = Folders.home + "/archive-lock"
let daemon = "local.archive-lock", agent = "local.archive-compare"
let jobs = ["/Library/LaunchDaemons/\(daemon).plist", "/Library/LaunchAgents/\(agent).plist"]
let touchID = "/etc/pam.d/sudo_local", touchIDLine = "auth sufficient pam_tid.so\n"
let user = uid_t(ProcessInfo.processInfo.environment["SUDO_UID"] ?? "") ?? 0

@discardableResult func launch(_ command: String...) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command[0])
    process.arguments = Array(command.dropFirst())
    do { try process.run() } catch { return 127 }
    process.waitUntilExit()
    return process.terminationStatus
}

func needRoot() throws {
    guard geteuid() == 0 else { throw Failure("需要 sudo") }
}

func option(_ name: String, _ args: inout [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    defer { args.removeSubrange(index...index + 1) }
    return args[index + 1]
}

func write(_ data: Data, _ path: String, _ mode: mode_t) throws {
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    guard chown(path, 0, 0) == 0, chmod(path, mode) == 0 else { throw Failure.system(path) }
}

func install(_ folders: Folders) throws {
    guard user != 0, let home = getpwuid(user).map({ String(cString: $0.pointee.pw_dir) }) else { throw Failure("请用普通账户通过 sudo 运行") }
    for path in folders.locked {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { throw Failure.system(path) }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            throw Failure("这个盘忽略文件所有权，锁不住：" + path)
        }
        guard !(home + "/").hasPrefix(path + "/"), !(folders.library + "/").hasPrefix(path + "/"),
              !(path + "/").hasPrefix(folders.library + "/") else { throw Failure("不能锁个人文件夹或 Library：" + path) }
    }
    var size = UInt32(PATH_MAX), buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { throw Failure("找不到自己的位置") }
    let program = try Data(contentsOf: URL(fileURLWithPath: String(cString: buffer)))
    try FileManager.default.createDirectory(atPath: Folders.home, withIntermediateDirectories: true)
    guard chown(Folders.home, 0, 0) == 0, chmod(Folders.home, 0o755) == 0 else { throw Failure.system(Folders.home) }
    try write(program, tool, 0o755)
    try write(JSONEncoder().encode(folders), Folders.installed, 0o644)
    let common: [String: Any] = ["ProcessType": "Background"]
    let plists: [[String: Any]] = [
        // RunAtLoad makes up for a day on which the Mac was off.
        ["Label": daemon, "ProgramArguments": [tool, "lock"], "RunAtLoad": true, "StartCalendarInterval": ["Hour": 3, "Minute": 10],
         "StandardOutPath": Folders.home + "/lock.log", "StandardErrorPath": Folders.home + "/lock.log"],
        // Asks daily and runs once a month, so a month is not missed when the Mac is off on one day.
        ["Label": agent, "ProgramArguments": [tool, "compare", "--monthly"], "StartCalendarInterval": ["Hour": 12, "Minute": 40]],
    ]
    for (path, plist) in zip(jobs, plists) {
        let data = try PropertyListSerialization.data(fromPropertyList: plist.merging(common) { a, _ in a }, format: .xml, options: 0)
        try write(data, path, 0o644)
    }
    if !FileManager.default.fileExists(atPath: touchID) { try write(Data(touchIDLine.utf8), touchID, 0o444) }
    print(Lock.run(folders.locked, apply: true, settled: false).summary)
    for (domain, label, path) in [("system", daemon, jobs[0]), ("gui/\(user)", agent, jobs[1])] {
        launch("/bin/launchctl", "bootout", "\(domain)/\(label)")
        guard launch("/bin/launchctl", "bootstrap", domain, path) == 0 else { throw Failure("自动任务没有装上：" + label) }
    }
}

func uninstall() throws {
    let folders = try Folders.load()
    launch("/bin/launchctl", "bootout", "system/" + daemon)
    launch("/bin/launchctl", "bootout", "gui/\(user)/" + agent)
    // The tool and its list stay until every file is back with the user, so this can be run again.
    for path in folders.locked { try Lock.unlock(path, to: user, leaving: nil) }
    for path in jobs where unlink(path) != 0 && errno != ENOENT { throw Failure.system(path) }
    if FileManager.default.contents(atPath: touchID) == Data(touchIDLine.utf8) { unlink(touchID) }
    try FileManager.default.removeItem(atPath: Folders.home)
}

func main(_ input: [String]) throws -> Int32 {
    var args = Array(input.dropFirst())
    switch input.first {
    case "status":
        let report = Lock.run(try Folders.load(option("--list", &args) ?? Folders.installed).locked)
        print(report.summary)
        return report.complete ? 0 : 1
    case "lock":
        try needRoot()
        let folders = try Folders.load(option("--list", &args) ?? Folders.installed)
        let report = Lock.run(folders.locked, apply: true, settled: !args.contains("--now"))
        print(Date().formatted(.iso8601), report.summary)
        return report.failed.isEmpty ? 0 : 1
    case "unlock" where !args.isEmpty:
        if geteuid() != 0 {
            // -k ignores an earlier authorisation: every unlock is confirmed on its own.
            let command = ["/usr/bin/sudo", "-k", tool, "unlock"] + args
            var pointers = command.map { strdup($0) } + [nil]
            execv(command[0], &pointers)
            throw Failure.system(command[0])
        }
        for path in args { try Lock.unlock(path, to: user); print("已解锁", path) }
    case "compare":
        let folders = try Folders.load(option("--list", &args) ?? Folders.installed)
        let monthly = args.contains("--monthly")
        if monthly {
            guard (7..<22).contains(Int(Compare.stamp("H")) ?? 0) else { return 0 }
            if Compare.last(folders.copies)?.name.hasPrefix(Compare.stamp("yyyy-MM")) == true { return 0 }
        }
        var message = ""
        do {
            var compare = Compare(folders)
            let (problems, folder) = try compare.run()
            print("问题 \(problems) 个，结果在 \(folder)/\(Compare.result)")
            if problems == 0 { return 0 }
            message = "发现 \(problems) 个问题，见 \(folder)/\(Compare.result)"
        } catch {
            message = "比对没有完成：\(error)"
            print(message)
        }
        if monthly {
            launch("/usr/bin/osascript", "-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"SpinLab 每月比对\"",
                   "-e", "end run", message)
        }
        return 1
    case "install":
        try needRoot()
        guard let library = option("--library", &args), let copies = option("--copies", &args), !args.isEmpty else { print(usage); return 64 }
        if mkdir(copies, 0o755) != 0 && errno != EEXIST { throw Failure.system(copies) }
        let real = try ([library, copies] + args).map { path in
            guard let real = realpath(path, nil) else { throw Failure.system(path) }
            return String(cString: real)
        }
        try install(Folders(archive: Array(real[2...]), library: real[0], copies: real[1]))
    case "uninstall":
        try needRoot()
        try uninstall()
    default:
        print(usage)
        return 64
    }
    return 0
}

setvbuf(stdout, nil, _IOLBF, 0)
do { exit(try main(Array(CommandLine.arguments.dropFirst()))) }
catch { FileHandle.standardError.write(Data("archive-lock：\(error)\n".utf8)); exit(1) }
