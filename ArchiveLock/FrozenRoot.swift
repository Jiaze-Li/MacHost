import Darwin
import Foundation

/// Persistent enrollment binds a fresh directory and its parent to a single ordinary caller.
struct FrozenRoot: Codable {
    let path: String
    let uid: uid_t
    let device: dev_t
    let inode, parent: ino_t

    static let rule = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n"
    static let mismatch = Failure("冻结目录身份或权限不符")
    static let unregistered = Failure("未登记此冻结目录")

    static func load() throws -> [Self] {
        var info = stat()
        if lstat(Freeze.registry, &info) != 0 {
            if errno == ENOENT { return [] }
            throw Failure.system(Freeze.registry)
        }
        let fd = open(Freeze.registry, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw mismatch }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode == S_IFREG | 0o644, info.st_uid == 0,
              info.st_nlink == 1, Lock.rule(fd) == nil,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd()
        else { throw mismatch }
        return try JSONDecoder().decode([Self].self, from: bytes)
    }

    static func find(_ path: String, caller: uid_t) throws -> Self {
        guard caller != 0, let root = try load().first(where: { $0.path == path && $0.uid == caller })
        else { throw unregistered }
        return root
    }

    static func disjoint(_ paths: [String], _ roots: [String]) throws {
        for path in paths {
            let p = path.lowercased() + "/"
            for root in roots {
                let r = root.lowercased() + "/"
                guard !p.hasPrefix(r), !r.hasPrefix(p) else { throw Failure("不能对冻结目录使用普通归档操作") }
            }
        }
    }

    /// Check configured overlaps, then stop recursive walkers by inode even if a parent moved.
    /// Never require unrelated frozen directories to be online for the old daily task.
    static func guardLegacy(_ paths: [String], registered: [Self]? = nil) throws -> (stat) -> Bool {
        let roots = try registered ?? load()
        guard !roots.isEmpty else { return { _ in false } }
        let resolved = paths.map { path -> String in
            guard let real = realpath(path, nil) else { return path }
            defer { free(real) }
            return String(cString: real)
        }
        try disjoint(resolved, roots.map(\.path))
        return { info in roots.contains { $0.device == info.st_dev && $0.inode == info.st_ino } }
    }

    func withFolder<T>(_ body: (Int32) throws -> T) throws -> T {
        let folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw Self.mismatch }
        defer { close(folder) }
        var info = stat(), above = stat()
        guard fstat(folder, &info) == 0, info.st_dev == device, info.st_ino == inode, info.st_uid == 0,
              info.st_mode == S_IFDIR | 0o755, Lock.rule(folder) == Self.rule,
              fstatat(folder, "..", &above, AT_SYMLINK_NOFOLLOW) == 0, above.st_dev == device, above.st_ino == parent
        else { throw Self.mismatch }
        return try body(folder)
    }

    func verify() throws {
        try withFolder { folder in
            guard let dir = fdopendir(openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
            else { throw Self.mismatch }
            defer { closedir(dir) }
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    guard errno == 0 else { throw Self.mismatch }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
                }
                if name == "." || name == ".." || name.hasPrefix(".freeze-") { continue }
                guard Freeze.valid(name) else { throw Self.mismatch }
                let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw Self.mismatch }
                defer { close(file) }
                _ = try Freeze.checkFile(file, owner: 0)
            }
        }
        try withFolder { _ in }
    }
}

extension FrozenRoot {
    static let label = "local.archive-freeze"
    static let job = "/Library/LaunchDaemons/" + label + ".plist"

    static func create(_ path: String, uid: uid_t) throws -> Self {
        let name = (path as NSString).lastPathComponent
        let base = (path as NSString).deletingLastPathComponent
        guard path.hasPrefix("/"), !["", ".", ".."].contains(name), path == base + "/" + name,
              let real = realpath(base, nil) else { throw mismatch }
        defer { free(real) }
        guard String(cString: real) == base else { throw mismatch }
        let parentFD = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw mismatch }
        defer { close(parentFD) }
        var above = stat(), volume = statfs()
        guard fstat(parentFD, &above) == 0, fstatfs(parentFD, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0
        else { throw mismatch }

        // Stage in our root-only namespace. Never chmod or take ownership of a user-selected inode.
        let stage = Folders.home + "/.register-" + UUID().uuidString
        guard mkdir(stage, 0o700) == 0 else { throw Failure.system("无法准备冻结目录") }
        defer { rmdir(stage) }
        let fd = open(stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw mismatch }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_dev == above.st_dev,
              let acl = acl_from_text(rule) else { throw mismatch }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard fchmod(fd, 0o755) == 0, acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0,
              Lock.rule(fd) == rule else { throw mismatch }
        guard renameatx_np(AT_FDCWD, stage, parentFD, name, UInt32(RENAME_EXCL)) == 0
        else { throw Failure.system("需要同卷的全新目录") }
        let root = Self(path: path, uid: uid, device: info.st_dev, inode: info.st_ino, parent: above.st_ino)
        try root.verify()
        return root
    }
}
