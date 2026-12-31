import CryptoKit
import Darwin
import Foundation

/// The caller owns the input paths. Only byte counts, names, digests and bytes cross into the daemon.
enum Freeze {
    struct Input: Decodable {
        let source, name, sha256: String
    }
    struct Item: Codable {
        let name, sha256: String
        let size: Int64
    }
    struct Batch: Codable {
        let path: String
        let items: [Item]

        func validate() throws {
            var seen = Set<String>()
            guard !items.isEmpty else { throw invalid }
            for item in items {
                guard Freeze.valid(item.name), seen.insert(item.name.lowercased()).inserted,
                      item.size >= 0, item.sha256.utf8.count == 64,
                      item.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw invalid }
            }
        }
    }
    static let invalid = Failure("冻结请求无效")
    static let registry = Folders.home + "/frozen.json"
    static let limit = 32 * 1024 * 1024

    static func valid(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") &&
            name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func physical(_ path: String) -> String {
        for prefix in ["/tmp", "/var"] where path.hasPrefix(prefix + "/") {
            guard let resolved = realpath(prefix, nil) else { break }
            defer { free(resolved) }
            if String(cString: resolved) == "/private" + prefix { return "/private" + path }
        }
        return path
    }

    static func source(_ path: String) throws -> stat {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw invalid }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw Failure("来源不可用") }
        return info
    }

    static func request() throws -> Data {
        var data = Data()
        while data.count <= limit, let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
            data.append(chunk)
        }
        guard !data.isEmpty, data.count <= limit else { throw invalid }
        return data
    }

    static func submit(_ path: String) throws {
        guard getuid() != 0, let input = try? JSONDecoder().decode([Input].self, from: request())
        else { throw invalid }
        let stats = try input.map { try source($0.source) }
        let batch = Batch(path: path, items: zip(input, stats).map {
            Item(name: $0.name, sha256: $0.sha256, size: $1.st_size)
        })
        try batch.validate()
        let root = try FrozenRoot.find(path, caller: getuid())
        try root.withFolder { _ in }
        try FreezeSocket.call(batch) { socket in
            for (entry, before) in zip(input, stats) {
                let fd = open(physical(entry.source), O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { throw Failure.system("无法打开来源") }
                defer { close(fd) }
                func stable() -> Bool {
                    var s = stat()
                    return fstat(fd, &s) == 0 && s.st_ino == before.st_ino && s.st_dev == before.st_dev &&
                        s.st_size == before.st_size && s.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec &&
                        s.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
                }
                guard stable(), try transfer(before.st_size, from: fd, to: socket) == entry.sha256, stable()
                else { throw Failure("来源变化或摘要不符") }
                try FreezeSocket.confirm(socket)
            }
        }
        try root.verify()
    }
}

extension Freeze {
    static func transfer(_ count: Int64, from src: Int32, to dst: Int32? = nil) throws -> String {
        var hasher = SHA256()
        var left = count
        var buffer = [UInt8](repeating: 0, count: Int(min(left, 256 * 1024)))
        while left > 0 {
            let n = read(src, &buffer, min(buffer.count, Int(left)))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure("内容不完整") }
            try buffer.withUnsafeBytes { raw in
                let bytes = UnsafeRawBufferPointer(rebasing: raw[..<n])
                hasher.update(bufferPointer: bytes)
                if let dst { try sendAll(dst, bytes) }
            }
            left -= Int64(n)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sendAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        var sent = 0
        while sent < bytes.count {
            let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure.system("冻结写入失败") }
            sent += n
        }
    }

    static func checkFile(_ fd: Int32, owner: uid_t) throws -> stat {
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode == S_IFREG | 0o444,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_nlink == 1, Lock.noACL(fd)
        else { throw Failure("文件未锁定或未下载") }
        return info
    }

    static func openLocal(_ name: String, folder: Int32) throws -> Int32 {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw Failure("本地没有可读的普通文件") }
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.system("无法复核文件") }
        return file
    }

    static func verifyFile(_ item: Item, at folder: Int32, name: String, owner: uid_t) throws {
        let file = try openLocal(name, folder: folder)
        defer { close(file) }
        let stat = try checkFile(file, owner: owner)
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(file, F_GETPATH, &path) == 0, (String(cString: path) as NSString).lastPathComponent == name,
              stat.st_size == item.size, try transfer(item.size, from: file) == item.sha256
        else { throw Failure("文件名、大小或摘要不符") }
    }

    /// Publish only a fresh inode with no client handles. No existing entry is ever removed.
    static func publish(_ item: Item, into folder: Int32, from source: Int32, owner: uid_t) throws {
        var info = stat()
        if fstatat(folder, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard try transfer(item.size, from: source) == item.sha256 else { throw Failure("来源摘要不符") }
            try FreezeSocket.requireConfirmation(source)
            try verifyFile(item, at: folder, name: item.name, owner: owner)
            return
        }
        guard errno == ENOENT else { throw Failure.system("无法检查目标") }
        let temp = ".freeze-" + UUID().uuidString
        let fd = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.system("无法创建临时文件") }
        var staged = true
        defer { if staged { unlinkat(folder, temp, 0) } }
        do {
            defer { close(fd) }
            guard try transfer(item.size, from: source, to: fd) == item.sha256 else { throw Failure("来源摘要不符") }
            try FreezeSocket.requireConfirmation(source)
            guard fchmod(fd, 0o444) == 0, fsync(fd) == 0 else { throw Failure.system("无法冻结文件") }
        }
        try verifyFile(item, at: folder, name: temp, owner: owner)
        guard renameatx_np(folder, temp, folder, item.name, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.system("无法发布文件")
        }
        staged = false
    }
}


extension Freeze {
    static func receive(_ batch: Batch, folder: Int32, source: Int32, owner: uid_t,
                        validate: () throws -> Void) throws {
        try batch.validate()
        for (index, item) in batch.items.enumerated() {
            if index == batch.items.count - 1 {
                guard fsync(folder) == 0 else { throw Failure.system("冻结目录写入失败") }
                try validate()
            }
            try publish(item, into: folder, from: source, owner: owner)
        }
        guard fsync(folder) == 0 else { throw Failure.system("冻结目录写入失败") }
        try validate()
    }
}
