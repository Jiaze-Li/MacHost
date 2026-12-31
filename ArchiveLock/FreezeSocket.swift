import Darwin
import Foundation

/// One authenticated local byte stream. A four-byte header length, metadata, then payloads in order.
enum FreezeSocket {
    static let path = Folders.home + "/freeze.sock"
    static let failed = Failure("冻结服务未确认成功")

    static func confirm(_ fd: Int32) throws {
        var ok: UInt8 = 1
        try withUnsafeBytes(of: &ok) { try Freeze.sendAll(fd, $0) }
    }

    static func requireConfirmation(_ fd: Int32) throws {
        var byte: UInt8 = 0
        guard read(fd, &byte, 1) == 1, byte == 1 else { throw failed }
    }

    private static func stream(_ body: (Int32, UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failed }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout<sockaddr_un>.size
        addr.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        try withUnsafePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body(fd, $0, socklen_t(size)) }
        }
    }

    private static func peer(_ fd: Int32) throws -> uid_t {
        var uid: uid_t = 0, gid: gid_t = 0, seconds = timeval(tv_sec: 120, tv_usec: 0), one: Int32 = 1
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard getpeereid(fd, &uid, &gid) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &seconds, length) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &seconds, length) == 0 else { throw failed }
        return uid
    }

    static func call(_ batch: Freeze.Batch, send: (Int32) throws -> Void) throws {
        try stream { fd, address, size in
            guard connect(fd, address, size) == 0, try peer(fd) == 0 else { throw failed }
            let data = try JSONEncoder().encode(batch)
            guard data.count <= Freeze.limit else { throw Freeze.invalid }
            var count = UInt32(data.count).bigEndian
            try withUnsafeBytes(of: &count) { try Freeze.sendAll(fd, $0) }
            try data.withUnsafeBytes { try Freeze.sendAll(fd, $0) }
            try send(fd)
            try requireConfirmation(fd)
        }
    }

    private static func exact(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var received = 0
            while received < count {
                let n = read(fd, buffer.baseAddress!.advanced(by: received), count - received)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw failed }
                received += n
            }
        }
        return data
    }

    private static func process(_ fd: Int32) throws {
        let uid = try peer(fd)
        guard try FrozenRoot.load().contains(where: { $0.uid == uid }) else { throw failed }
        let length = try exact(fd, 4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0 && length <= Freeze.limit else { throw Freeze.invalid }
        let batch = try JSONDecoder().decode(Freeze.Batch.self, from: exact(fd, length))
        let root = try FrozenRoot.find(batch.path, caller: uid)
        try root.withFolder { folder in
            try Freeze.receive(batch, folder: folder, source: fd, owner: 0) {
                try root.withFolder { _ in }
            }
        }
        try root.verify()
        try confirm(fd)
    }

    static func serve() throws {
        guard geteuid() == 0 else { throw failed }
        try stream { fd, address, size in
            if unlink(path) != 0 && errno != ENOENT { throw failed }
            guard bind(fd, address, size) == 0, chmod(path, 0o666) == 0, listen(fd, 8) == 0 else { throw failed }
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 && errno == EINTR { continue }
                guard client >= 0 else { throw failed }
                defer { close(client) }
                do { try process(client) }
                catch { fputs("冻结提交失败：\(error)\n", stderr) }
            }
        }
    }
}
