import Darwin
import Foundation

/// The folders this Mac keeps locked. Root owns the list; nothing else decides what is locked.
enum Folders {
    static let home = "/Library/ArchiveLock"
    static let installed = home + "/folders.json"

    static func load(_ path: String = installed) throws -> [String] {
        try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
    static func system(_ text: String) -> Failure { Failure(text + "：" + String(cString: strerror(errno))) }
}

/// Every item is reached through open descriptors and links are never followed, so a program that swaps
/// a folder for a link while root is working cannot steer root to another place.
enum Tree {
    static func walk(_ root: String, excluding: (stat) -> Bool = { _ in false }, visit: (String, Int32, stat) -> Void, failed: (String, String) -> Void) {
        func enter(_ path: String, _ fd: Int32, _ device: dev_t?) {
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return failed(path, String(cString: strerror(errno))) }
            guard device == nil || device == info.st_dev else { return failed(path, "在另一个盘上") }
            guard !excluding(info) else { return failed(path, "独立冻结目录") }
            visit(path, fd, info)
            guard info.st_mode & S_IFMT == S_IFDIR else { return }
            guard let folder = fdopendir(openat(fd, ".", O_RDONLY | O_CLOEXEC)) else {
                return failed(path, String(cString: strerror(errno)))
            }
            var names = [String]()
            errno = 0
            while let entry = readdir(folder) {
                names.append(withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
                })
            }
            if errno != 0 { failed(path, String(cString: strerror(errno))) }
            closedir(folder)
            for name in names.sorted() where name != "." && name != ".." {
                let child = path + "/" + name
                var entry = stat()
                guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                    failed(child, String(cString: strerror(errno)))
                    continue
                }
                // A link holds no data of its own.
                if entry.st_mode & S_IFMT == S_IFLNK { continue }
                guard [S_IFREG, S_IFDIR].contains(entry.st_mode & S_IFMT) else {
                    failed(child, "不是普通文件")
                    continue
                }
                let next = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                if next < 0 { failed(child, String(cString: strerror(errno))) } else { enter(child, next, info.st_dev) }
            }
        }
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if fd < 0 { failed(root, String(cString: strerror(errno))) } else { enter(root, fd, nil) }
    }
}

enum Lock {
    private static let everyone = "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:"
    private static let staff = "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF00000014:staff:20:"
    /// On folders: anyone may add, nobody may delete or rename, and what is added inherits this at once.
    static let folderRule = "!#acl 1\n"
        + everyone + "deny,file_inherit,directory_inherit:delete,delete_child\n"
        + staff + "allow,directory_inherit:read,write,execute,append,readattr,readextattr,readsecurity\n"
    /// On one unlocked item: it may be deleted although its folder is still locked.
    static let openRule = "!#acl 1\n" + everyone + "allow:delete\n"

    struct Report {
        var locked = 0, waiting = [String](), online = [String](), failed = [String]()
        var complete: Bool { waiting.isEmpty && online.isEmpty && failed.isEmpty }
        var summary: String {
            ([complete ? "已锁好 · \(locked) 项" : "未全部锁好 · 已锁 \(locked) 项"]
                + [("没锁上", waiting), ("只在云端，没有锁", online), ("处理不了", failed)].flatMap { title, rows in
                    rows.isEmpty ? [] : ["\(title) \(rows.count) 项"] + rows.prefix(20).map { "  " + $0 }
                }).joined(separator: "\n")
        }
    }

    static func rule(_ fd: Int32) -> String? {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return "" }
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// Missing ACL and a failed ACL read are different lock states.
    static func noACL(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }

    static func isLocked(_ fd: Int32, _ info: stat) -> Bool {
        let folder = info.st_mode & S_IFMT == S_IFDIR
        return info.st_uid == 0 && info.st_mode & (folder ? 0o022 : 0o222) == 0 && rule(fd) == (folder ? folderRule : nil)
    }

    private static func set(_ fd: Int32, _ owner: uid_t, _ group: gid_t, _ mode: mode_t, _ rule: String?) -> Bool {
        guard let acl = rule.map({ acl_from_text($0) }) ?? acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        // The mode goes first and last: root must never own a file that still carries a set-user-ID bit.
        return fchmod(fd, mode) == 0 && fchown(fd, owner, group) == 0 && fchmod(fd, mode) == 0
            && acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0
    }

    static func withLocalFiles<T>(_ body: () throws -> T) throws -> T {
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let policy = getiopolicy_np(kind, scope)
        guard policy >= 0, setiopolicy_np(kind, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Failure.system("无法禁用云文件自动下载") }
        defer { setiopolicy_np(kind, scope, policy) }
        return try body()
    }

    /// Without `apply` this only looks. `settled` skips whatever changed within the last hour.
    static func run(_ roots: [String], apply: Bool = false, settled: Bool = true, excluding: (stat) -> Bool = { _ in false }) -> Report {
        do {
            return try withLocalFiles { scan(roots, apply: apply, settled: settled, excluding: excluding) }
        } catch { return Report(failed: [String(describing: error)]) }
    }

    private static func scan(_ roots: [String], apply: Bool, settled: Bool, excluding: (stat) -> Bool) -> Report {
        var report = Report()
        let recent = time(nil) - 3600
        for root in roots {
            Tree.walk(root, excluding: excluding, visit: { path, fd, info in
                let folder = info.st_mode & S_IFMT == S_IFDIR
                if isLocked(fd, info) {
                    report.locked += 1
                } else if info.st_flags & UInt32(SF_DATALESS) != 0 {
                    // Only the cloud has the content. Leave it to the sync client until it is downloaded.
                    report.online.append(path)
                } else if !folder && info.st_nlink != 1 {
                    report.failed.append(path + "：有硬链接，文件夹外面也能改到它")
                } else if !apply || (settled && info.st_ctimespec.tv_sec > recent) {
                    report.waiting.append(path)
                } else if set(fd, 0, 0, folder ? 0o755 : 0o444 | info.st_mode & 0o111, folder ? folderRule : nil) {
                    report.locked += 1
                } else {
                    report.failed.append(path + "：" + String(cString: strerror(errno)))
                }
            }, failed: { report.failed.append($0 + "：" + $1) })
        }
        return report
    }

    /// Gives one file, or one folder with everything in it, back to the user.
    static func unlock(_ path: String, to user: uid_t, leaving rule: String? = openRule, excluding: (stat) -> Bool = { _ in false }) throws {
        guard user != 0, let account = getpwuid(user) else { throw Failure("请用普通账户通过 sudo 运行") }
        guard let real = realpath(path, nil).map({ String(cString: $0) }) else { throw Failure.system(path) }
        var place = real, inside = false
        while place != "/" && !inside {
            let fd = open(place, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.system(place) }
            var entry = stat()
            guard fstat(fd, &entry) == 0, !excluding(entry) else { close(fd); throw Failure("不能解锁冻结目录") }
            inside = Self.rule(fd) == folderRule
            close(fd)
            place = (place as NSString).deletingLastPathComponent
        }
        guard inside else { throw Failure("不在锁好的文件夹里：" + real) }
        var problems = [String]()
        func release(_ path: String, _ fd: Int32, _ info: stat) {
            guard info.st_mode & S_IFMT == S_IFDIR || info.st_nlink == 1 else { return problems.append(path + "：有硬链接") }
            let mode = info.st_mode & 0o111 | (info.st_mode & S_IFMT == S_IFDIR ? 0o755 : 0o644)
            if !set(fd, user, account.pointee.pw_gid, mode, path == real ? rule : nil) {
                problems.append(path + "：" + String(cString: strerror(errno)))
            }
        }
        var info = stat()
        let fd = open(real, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0, fstat(fd, &info) == 0 else { throw Failure.system(real) }
        if info.st_mode & S_IFMT == S_IFDIR {
            Tree.walk(real, excluding: excluding, visit: release, failed: { problems.append($0 + "：" + $1) })
        } else {
            release(real, fd, info)
        }
        close(fd)
        guard problems.isEmpty else { throw Failure("没有全部解锁：\n" + problems.joined(separator: "\n")) }
    }
}
