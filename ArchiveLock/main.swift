import Darwin
import Foundation

let usage = """
sudo archive-lock install-freeze     安装或更新冻结服务和归档锁程序
sudo archive-lock recover-freeze     从可信的完整登记副本恢复（标准输入）
sudo archive-lock register-freeze 新目录  独立登记只追加目录
archive-lock freeze 目录             依次封存标准输入 JSON 数组中的文件
archive-lock verify 目录             核对已登记的目录身份和权限
archive-lock status                看归档是否锁好
archive-lock unlock 文件或文件夹…    解锁，每次都要 Touch ID 或密码。改完由下一次自动处理重新锁上
sudo archive-lock lock --now       立即锁上，不等每天的自动处理
sudo archive-lock install 归档文件夹…
sudo archive-lock uninstall        停掉自动任务，把所有文件还给你，删除本工具
"""
let tool = Folders.home + "/archive-lock"
let daemon = "local.archive-lock", job = "/Library/LaunchDaemons/local.archive-lock.plist"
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

func installExecutable() throws {
    var size = UInt32(PATH_MAX), buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { throw Failure("找不到自己的位置") }
    let program = try Data(contentsOf: URL(fileURLWithPath: String(cString: buffer)))
    try FileManager.default.createDirectory(atPath: Folders.home, withIntermediateDirectories: true)
    guard chown(Folders.home, 0, 0) == 0, chmod(Folders.home, 0o755) == 0 else { throw Failure.system(Folders.home) }
    try write(program, tool, 0o755)
}

func registerFrozen(_ path: String?) throws {
    try needRoot()
    guard user != 0 else { throw Failure("请用普通账户通过 sudo 运行") }
    guard FileManager.default.fileExists(atPath: FrozenRoot.job) else { throw Failure("请先安装冻结服务") }
    let home = open(Folders.home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard home >= 0 else { throw FrozenRoot.mismatch }
    defer { close(home) }
    var info = stat()
    guard fstat(home, &info) == 0, info.st_uid == 0, info.st_mode == S_IFDIR | 0o755, Lock.noACL(home),
          flock(home, LOCK_EX | LOCK_NB) == 0 else { throw FrozenRoot.mismatch }
    var roots = try FrozenRoot.load(recovering: path == nil)
    let archived = FileManager.default.fileExists(atPath: Folders.installed) ? try Folders.load() : []
    if let path {
        if let existing = roots.first(where: { $0.path == path }) {
            guard existing.uid == user else { throw FrozenRoot.mismatch }
            try existing.verify()
            return
        }
        try FrozenRoot.disjoint([path], roots.map(\.path) + archived + [Folders.home])
        roots.append(try FrozenRoot.create(path, uid: user))
    } else {
        let restored = try JSONDecoder().decode([FrozenRoot].self, from: Freeze.request())
        try FrozenRoot.validateRecovery(restored, preserving: roots)
        try FrozenRoot.disjoint(restored.map(\.path), archived + [Folders.home])
        roots = restored
    }
    try write(JSONEncoder().encode(roots), Freeze.registry, 0o644)
    guard try FrozenRoot.load() == roots else { throw FrozenRoot.mismatch }
}

func installFreezeService() throws {
    try needRoot()
    let first = !FileManager.default.fileExists(atPath: FrozenRoot.job)
    try installExecutable()
    if first && !FileManager.default.fileExists(atPath: Freeze.registry) {
        try write(Data("[]".utf8), Freeze.registry, 0o644)
    }
    let plist: [String: Any] = [
        "Label": FrozenRoot.label, "ProgramArguments": [tool, "freeze-service"], "KeepAlive": true,
        "ProcessType": "Background", "StandardErrorPath": Folders.home + "/freeze.log"]
    try write(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), FrozenRoot.job, 0o644)
    launch("/bin/launchctl", "bootout", "system/" + FrozenRoot.label)
    guard launch("/bin/launchctl", "bootstrap", "system", FrozenRoot.job) == 0 else { throw Failure("冻结服务没有装上") }
}

func install(_ folders: [String]) throws {
    guard user != 0, let home = getpwuid(user).map({ String(cString: $0.pointee.pw_dir) }) else { throw Failure("请用普通账户通过 sudo 运行") }
    for path in folders {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { throw Failure.system(path) }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            throw Failure("这个盘忽略文件所有权，锁不住：" + path)
        }
        guard !(home + "/").hasPrefix(path + "/") else { throw Failure("不能锁整个个人文件夹：" + path) }
    }
    let exclude = try FrozenRoot.guardLegacy(folders)
    try installExecutable()
    try write(JSONEncoder().encode(folders), Folders.installed, 0o644)
    let plist: [String: Any] = [
        // RunAtLoad makes up for a day on which the Mac was off.
        "Label": daemon, "ProgramArguments": [tool, "lock"], "RunAtLoad": true, "StartCalendarInterval": ["Hour": 3, "Minute": 10],
        "ProcessType": "Background", "StandardOutPath": Folders.home + "/lock.log", "StandardErrorPath": Folders.home + "/lock.log"]
    try write(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), job, 0o644)
    if !FileManager.default.fileExists(atPath: touchID) { try write(Data(touchIDLine.utf8), touchID, 0o444) }
    print(Lock.run(folders, apply: true, settled: false, excluding: exclude).summary)
    launch("/bin/launchctl", "bootout", "system/" + daemon)
    guard launch("/bin/launchctl", "bootstrap", "system", job) == 0 else { throw Failure("自动任务没有装上") }
}

func uninstall() throws {
    guard try FrozenRoot.load().isEmpty, !FileManager.default.fileExists(atPath: FrozenRoot.job) else { throw Failure("已有独立冻结服务，不能批量卸载") }
    let folders = try Folders.load()
    launch("/bin/launchctl", "bootout", "system/" + daemon)
    // The tool and its list stay until every file is back with the user, so this can be run again.
    for path in folders { try Lock.unlock(path, to: user, leaving: nil) }
    if unlink(job) != 0 && errno != ENOENT { throw Failure.system(job) }
    if FileManager.default.contents(atPath: touchID) == Data(touchIDLine.utf8) { unlink(touchID) }
    try FileManager.default.removeItem(atPath: Folders.home)
}

func main(_ input: [String]) throws -> Int32 {
    var args = Array(input.dropFirst())
    switch input.first {
    case "install-freeze" where args.isEmpty:
        try installFreezeService()
    case "recover-freeze" where args.isEmpty:
        try Lock.withLocalFiles { try registerFrozen(nil) }
    case "register-freeze" where args.count == 1:
        try Lock.withLocalFiles { try registerFrozen(Freeze.physical(args[0])) }
    case "freeze-service" where args.isEmpty:
        try needRoot()
        try Lock.withLocalFiles { try FreezeSocket.serve() }
    case "verify" where args.count == 1:
        try Lock.withLocalFiles { try FrozenRoot.find(Freeze.physical(args[0]), caller: getuid()).verify() }
    case "freeze" where args.count == 1:
        try Lock.withLocalFiles { try Freeze.submit(Freeze.physical(args[0])) }
    case "status":
        let report = Lock.run(try Folders.load(option("--list", &args) ?? Folders.installed))
        print(report.summary)
        return report.complete ? 0 : 1
    case "lock":
        try needRoot()
        let folders = try Folders.load(option("--list", &args) ?? Folders.installed)
        let exclude = try FrozenRoot.guardLegacy(folders)
        let report = Lock.run(folders, apply: true, settled: !args.contains("--now"), excluding: exclude)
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
        let exclude = try FrozenRoot.guardLegacy(args)
        for path in args { try Lock.unlock(path, to: user, excluding: exclude); print("已解锁", path) }
    case "install" where !args.isEmpty:
        try needRoot()
        try install(args.map { path in
            guard let real = realpath(path, nil) else { throw Failure.system(path) }
            return String(cString: real)
        })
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
