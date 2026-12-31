import CryptoKit
import Darwin
import Foundation

/// Same publication code on a disposable user-owned directory. The root boundary is tested in hosted CI.
@main
enum FreezeStoreTests {
    static func main() throws {
        precondition(!Lock.noACL(-1))
        let prior = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        try Lock.withLocalFiles {
            precondition(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        }
        precondition(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == prior)
        let fm = FileManager.default
        let base = URL(fileURLWithPath: Freeze.physical(fm.temporaryDirectory.path)).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let folder = open(base.path, O_DIRECTORY | O_RDONLY)
        precondition(folder >= 0)
        defer { close(folder) }
        let source = base.appendingPathComponent("source")
        let expected = Data("example".utf8)
        let digest = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
        let name = "obj-" + digest
        let object = base.appendingPathComponent(name)
        let manifest = "snap-20261231T123456123Z-" + digest + ".zlib"
        let last = base.appendingPathComponent(manifest)
        try expected.write(to: source)
        let writer = try FileHandle(forWritingTo: source)
        defer { try? writer.close() }

        func publish(_ name: String, _ data: Data, _ hash: String = "") throws {
            let item = Freeze.Item(name: name, sha256: hash.isEmpty ? digest : hash, size: Int64(data.count))
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: data + Data([1]))
            try pipe.fileHandleForWriting.close()
            try Freeze.publish(item, into: folder, from: pipe.fileHandleForReading.fileDescriptor, owner: getuid())
        }
        func refused(_ body: () throws -> Void) {
            do { try body(); fatalError("unexpected success") } catch {}
        }
        refused { try publish(name, Data("changed".utf8)) }
        precondition(!fm.fileExists(atPath: object.path))
        try publish(name, Data(contentsOf: source))
        try writer.write(contentsOf: Data("changed".utf8))
        let afterWrite = try Data(contentsOf: object)
        precondition(afterWrite == expected)
        let inode = try fm.attributesOfItem(atPath: object.path)[.systemFileNumber] as! NSNumber
        try publish(name, expected)
        let retried = try fm.attributesOfItem(atPath: object.path)[.systemFileNumber] as! NSNumber
        precondition(inode == retried)
        let changed = try Data(contentsOf: source)
        let other = SHA256.hash(data: changed).map { String(format: "%02x", $0) }.joined()
        refused { try publish(name, changed, other) }
        let afterConflict = try Data(contentsOf: object)
        precondition(afterConflict == expected)
        try publish(manifest, expected)
        try fm.removeItem(at: last)
        try fm.createSymbolicLink(at: last, withDestinationURL: source)
        refused { try publish(manifest, expected) }
        try fm.removeItem(at: last)
        try fm.linkItem(at: object, to: last)
        refused { try publish(name, expected) }
        try fm.removeItem(at: last)
        precondition(chmod(object.path, 0o644) == 0)
        refused { try publish(name, expected) }
        precondition(chmod(object.path, 0o444) == 0)
        let names = try fm.contentsOfDirectory(atPath: base.path)
        precondition(names.sorted() == [name, "source"])
        // Interrupt after a valid payload and before the last file. Reuse the first on retry.
        let batch = Freeze.Batch(path: base.path, items: [name, manifest].map {
            Freeze.Item(name: $0, sha256: digest, size: Int64(expected.count))
        })
        func receive(_ data: Data) throws {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: data)
            try pipe.fileHandleForWriting.close()
            try Freeze.receive(batch, folder: folder, source: pipe.fileHandleForReading.fileDescriptor,
                               owner: getuid(), validate: {})
        }
        let frame = expected + Data([1])
        refused { try receive(frame + expected) }
        precondition(!fm.fileExists(atPath: last.path))
        try receive(frame + frame)
        let committed = try Data(contentsOf: last)
        precondition(committed == expected)
        // Simulate a registered directory whose parent has moved. The other archive must still be visited.
        let hidden = base.appendingPathComponent("renamed")
        try fm.createDirectory(at: hidden, withIntermediateDirectories: false)
        try expected.write(to: hidden.appendingPathComponent("protected"))
        var key = stat()
        precondition(lstat(hidden.path, &key) == 0)
        let moved = FrozenRoot(path: "/offline/absent", uid: getuid(), device: key.st_dev,
                               inode: key.st_ino, parent: 0)
        // A matching spelling or foreign uid cannot enroll ordinary files through recovery.
        refused { try FrozenRoot.validateRecovery([], preserving: [moved]) }
        refused { try FrozenRoot.validateRecovery([moved, moved], preserving: []) }
        refused { try FrozenRoot.validateRecovery([moved], preserving: []) }
        refused { try FrozenRoot.validateRecovery([moved], preserving: [
            FrozenRoot(path: base.path, uid: getuid(), device: key.st_dev, inode: key.st_ino, parent: 0)
        ]) }
        try FrozenRoot.disjoint(["/vault/A"], ["/vault/a"], sensitive: true)
        refused { try FrozenRoot.disjoint(["/vault/A"], ["/vault/a"], sensitive: false) }
        refused { try FrozenRoot.disjoint(["/tmp/dir"], ["/private/tmp/dir/file"], sensitive: true) }
        let exclude = try FrozenRoot.guardLegacy([base.path], registered: [moved])
        var seen: [String] = [], skipped: [String] = []
        Tree.walk(base.path, excluding: exclude,
                  visit: { name, _, _ in seen.append((name as NSString).lastPathComponent) },
                  failed: { name, _ in skipped.append((name as NSString).lastPathComponent) })
        precondition(skipped == ["renamed"] && seen.contains("source") && !seen.contains("protected"))
        print("冻结提交、旧句柄、重试、冲突、链接和权限检查通过")
    }
}
