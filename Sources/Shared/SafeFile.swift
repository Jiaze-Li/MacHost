import Foundation

enum SafeFile {
    static func read(_ path: URL, limit: Int, tail: Bool = false) throws -> Data {
        let fd = open(path.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              tail || info.st_size <= limit else { throw POSIXError(.EINVAL) }
        if info.st_size > limit { try handle.seek(toOffset: UInt64(info.st_size) - UInt64(limit)) }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw POSIXError(.EFBIG) }
        if info.st_size > limit {
            guard let newline = data.firstIndex(of: 10) else { throw POSIXError(.EFBIG) }
            return Data(data.dropFirst(newline + 1))
        }
        return data
    }
}
