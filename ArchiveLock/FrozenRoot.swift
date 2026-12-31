import Darwin
import Foundation

/// Persistent enrollment binds a fresh directory and its parent to a single ordinary caller.
struct FrozenRoot: Codable, Equatable {
    let path: String
    let uid: uid_t
    let device: dev_t
    let inode, parent: ino_t

    static let rule = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n"
    static let mismatch = Failure("冻结目录身份或权限不符")
    static let unregistered = Failure("未登记此冻结目录")

    static func load(recovering: Bool = false) throws -> [Self] {
        var info = stat()
        if lstat(Freeze.registry, &info) != 0 {
            if errno == ENOENT && (recovering || !FileManager.default.fileExists(atPath: job)) { return [] }
            throw Failure("缺少冻结登记，请用可信登记副本恢复")
        }
        let fd = open(Freeze.registry, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw mismatch }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode == S_IFREG | 0o644, info.st_uid == 0,
              info.st_nlink == 1, Lock.noACL(fd) else { throw mismatch }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        do { return try JSONDecoder().decode([Self].self, from: bytes) }
        catch { if recovering { return [] }; throw error }
    }

    /// Only an explicit administrator recovery may supply the original root identities.
    static func validateRecovery(_ roots: [Self], preserving current: [Self]) throws {
        guard !roots.isEmpty, current.allSatisfy(roots.contains),
              Set(roots.map(\.path)).count == roots.count, Set(roots.map(\.inode)).count == roots.count
        else { throw mismatch }
        for root in roots {
            guard root.uid != 0, root.path.hasPrefix("/"), !root.path.utf8.contains(0),
                  let real = realpath(root.path, nil) else { throw mismatch }
            defer { free(real) }
            guard String(cString: real) == root.path else { throw mismatch }
            try root.verify()
        }
    }

    static func find(_ path: String, caller: uid_t) throws -> Self {
        guard caller != 0, let root = try load().first(where: { $0.path == path && $0.uid == caller })
        else { throw unregistered }
        return root
    }

    static func disjoint(_ paths: [String], _ roots: [String], sensitive: Bool? = nil) throws {
        // All registered roots are on the service volume. Canonicalize both sides, including
        // system aliases of unavailable paths. Never fold case on a case-sensitive volume.
        // /Library exists before the helper is installed, including in a clean build or recovery.
        let volume = URL(fileURLWithPath: Folders.home).deletingLastPathComponent()
        let caseSensitive = try sensitive ?? volume.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames ?? false
        func key(_ path: String) -> String {
            let physical = Freeze.physical(path)
            let result: String
            if let real = realpath(physical, nil) {
                defer { free(real) }
                result = String(cString: real)
            } else {
                result = physical
            }
            let value = caseSensitive ? result : result.lowercased()
            return value == "/" ? value : value + "/"
        }
        let registered = roots.map(key)
        for p in paths.map(key) {
            for r in registered {
                guard !p.hasPrefix(r), !r.hasPrefix(p) else { throw Failure("不能对冻结目录使用普通归档操作") }
            }
        }
    }

    /// Check configured overlaps, then stop recursive walkers by inode even if a parent moved.
    /// Never require unrelated frozen directories to be online for the old daily task.
    static func guardLegacy(_ paths: [String], registered: [Self]? = nil) throws -> (stat) -> Bool {
        let roots = try registered ?? load()
        guard !roots.isEmpty else { return { _ in false } }
        try disjoint(paths, roots.map(\.path))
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
                let file = try Freeze.openLocal(name, folder: folder)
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
