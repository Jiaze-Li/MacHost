import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Reads every original again, keeps a dated copy of what was typed in by hand, and compares both with last time.
struct Compare {
    static let baseline = "基准.json", result = "结果.txt"
    let folders: Folders
    private var problems = [String](), notes = [String]()

    init(_ folders: Folders) { self.folders = folders }

    // MARK: originals

    private static func hash(_ fd: Int32) -> String? {
        var hasher = SHA256(), buffer = [UInt8](repeating: 0, count: 1 << 20)
        guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { return nil }
            if count == 0 { return hasher.finalize().map { String(format: "%02x", $0) }.joined() }
            hasher.update(data: buffer[0..<count])
        }
    }

    /// Path to SHA-256 of the bytes on disk now. Derived data (dst_) can be made again and is left out.
    private mutating func originals() -> (hashes: [String: String], unread: [String]) {
        var hashes = [String: String](), unread = [String]()
        for root in folders.archive + [folders.library + "/storage"] {
            var failures = [(String, String)]()
            Tree.walk(root, visit: { path, fd, info in
                guard info.st_mode & S_IFMT == S_IFREG, !path.hasSuffix("/.DS_Store"), !path.contains("/storage/dst_") else { return }
                if let hash = Self.hash(fd) { hashes[path] = hash } else { failures.append((path, String(cString: strerror(errno)))) }
            }, failed: { failures.append(($0, $1)) })
            for (path, reason) in failures {
                unread.append(path)
                problems.append("读不到，没有核对：\(path)（\(reason)）")
            }
        }
        return (hashes, unread)
    }

    private mutating func compare(_ old: [String: String], _ new: inout [String: String], unread: [String]) {
        let found = new
        let arrived = Dictionary(found.filter { old[$0.key] == nil }.map { ($1, $0) }, uniquingKeysWith: min)
        for (path, hash) in old.sorted(by: { $0.key < $1.key }) {
            if let now = found[path] {
                if now != hash { problems.append("内容变了：" + path) }
            } else if unread.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                new[path] = hash  // Not seen is not gone: keep the old value for next time.
            } else if let place = arrived[hash] {
                notes.append("换了位置：\(path) → \(place)")
            } else {
                problems.append("丢失：" + path)
            }
        }
        notes.append("新增原件 \(found.keys.filter { old[$0] == nil }.count) 个")
    }

    // MARK: records typed in by hand

    /// What the archive does not have. raw_plots can be drawn again; -wal and -shm are inside the SQLite copy.
    private static func isRecord(_ path: String) -> Bool {
        (path.hasPrefix("records/") || path.hasPrefix("storage/att_") || path.hasPrefix("_spinlab/"))
            && !path.hasPrefix("_spinlab/raw_plots/") && !path.hasSuffix("-wal") && !path.hasSuffix("-shm")
            && !path.hasSuffix("/.DS_Store")
    }

    private mutating func files(_ root: String) -> (found: Set<String>, unread: [String]) {
        var found = Set<String>(), unread = [String]()
        Tree.walk(root, visit: { path, _, info in
            let name = String(path.dropFirst(root.count + 1))
            if info.st_mode & S_IFMT == S_IFREG && Self.isRecord(name) { found.insert(name) }
        }, failed: { path, reason in
            if Self.isRecord(String(path.dropFirst(root.count + 1)) + "/") || path == root {
                unread.append(path == root ? "" : String(path.dropFirst(root.count + 1)))
                problems.append("读不到：\(path)（\(reason)）")
            }
        })
        return (found, unread)
    }

    private static func copy(_ source: String, _ target: String) throws {
        try write(Database.isDatabase(source) ? Database.copy(source) : Data(contentsOf: URL(fileURLWithPath: source)), target)
    }

    private static func write(_ data: Data, _ target: String) throws {
        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: target))
        guard try Data(contentsOf: URL(fileURLWithPath: target)) == data else { throw Failure("副本和原件不一致：" + target) }
    }

    /// One record is a JSON file or a database row. Its fields keep the names of the objects around them.
    private static func fields(_ value: Any, _ name: String = "", into result: inout [String: String]) {
        switch value {
        case let object as [String: Any]:
            for (key, item) in object { fields(item, name + "/" + key, into: &result) }
        case let list as [Any]:
            for (index, item) in list.enumerated() {
                let object = item as? [String: Any]
                let label = (object?["id"] ?? object?["key"]) as? String
                fields(item, name + "/" + (label ?? String(index)), into: &result)
            }
        case let text as String:
            if text.hasPrefix("{") || text.hasPrefix("["), let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                fields(inner, name, into: &result)
            } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result[name] = text
            }
        case is NSNull: break
        default: result[name] = "\(value)"
        }
    }

    private mutating func compare(record: String, _ old: Any, _ new: Any) {
        var before = [String: String](), after = [String: String]()
        Self.fields(old, into: &before)
        Self.fields(new, into: &after)
        guard before != after else { return }
        let gone = before.keys.filter { after[$0] == nil }.sorted()
        if gone.isEmpty {
            notes.append("修改：" + record)
        } else {
            problems.append("被清空：\(record)（\(gone.prefix(5).joined(separator: "、"))\(gone.count > 5 ? " 等 \(gone.count) 处" : "")）")
        }
    }

    private mutating func compare(records old: String, _ new: String, _ now: Set<String>) throws {
        for name in files(old).found.sorted() {
            let before = old + "/" + name, after = new + "/" + name
            guard now.contains(name) else { problems.append("记录消失：" + name); continue }
            if try Database.isDatabase(before) {
                let rows = try Database.rows(after)
                for (key, row) in try Database.rows(before).sorted(by: { $0.key < $1.key }) where !Database.derived(key) {
                    if let current = rows[key] { compare(record: "\(name) \(key)", row, current) }
                    else { problems.append("记录消失：\(name) \(key)") }
                }
                continue
            }
            guard let a = FileManager.default.contents(atPath: before), let b = FileManager.default.contents(atPath: after) else {
                throw Failure("副本读不出来：" + name)
            }
            if a == b { continue }
            if let a = try? JSONSerialization.jsonObject(with: a), let b = try? JSONSerialization.jsonObject(with: b) {
                compare(record: name, a, b)
            } else if b.allSatisfy({ [9, 10, 13, 32].contains($0) }) {
                problems.append("被清空：" + name)
            } else {
                notes.append("修改：" + name)
            }
        }
    }

    // MARK: one run

    /// The newest finished folder. The baseline is written last, so an interrupted run never counts.
    static func last(_ copies: String) -> (name: String, hashes: [String: String])? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: copies)) ?? []
        for name in names.sorted().reversed() {
            if let data = FileManager.default.contents(atPath: "\(copies)/\(name)/\(baseline)"),
               let hashes = try? JSONDecoder().decode([String: String].self, from: data) { return (name, hashes) }
        }
        return nil
    }

    static func stamp(_ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: Date())
    }

    /// Returns the number of problems and the folder with the full result.
    mutating func run() throws -> (problems: Int, folder: String) {
        // Reading an original that is only in the cloud downloads it.
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
        let previous = Self.last(folders.copies)
        let folder = folders.copies + "/" + Self.stamp("yyyy-MM-dd_HHmmss_SSS"), target = folder + "/Library"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)

        var (hashes, unread) = originals()
        if let previous { compare(previous.hashes, &hashes, unread: unread) }
        let archived = Set(hashes.filter { !$0.key.hasPrefix(folders.library + "/") }.values)
        let only = hashes.filter { $0.key.hasPrefix(folders.library + "/") && $0.key.hasSuffix("/payload.bin") && !archived.contains($0.value) }
        notes.append("Library 里有、归档里没有相同内容的原件 \(only.count) 个")

        var (names, failed) = files(folders.library)
        for name in names.sorted() {
            do { try Self.copy(folders.library + "/" + name, target + "/" + name) }
            catch {
                failed.append(name)
                names.remove(name)
                problems.append("没有复制成功：\(name)（\(error)）")
            }
        }
        if let previous {
            // What could not be read now keeps its last good copy, so next time is still compared with that.
            let old = "\(folders.copies)/\(previous.name)/Library"
            for name in files(old).found.subtracting(names) where failed.contains(where: { $0.isEmpty || name == $0 || name.hasPrefix($0 + "/") }) {
                try Self.write(Data(contentsOf: URL(fileURLWithPath: old + "/" + name)), target + "/" + name)
                names.insert(name)
            }
            try compare(records: old, target, names)
        }

        let text = ([previous.map { "和 \($0.name) 相比" } ?? "第一次比对，作为以后的基准",
                     "原件 \(hashes.count) 个，手填信息 \(names.count) 个文件", "", "问题 \(problems.count) 个"]
                    + problems + ["", "正常变化"] + notes).joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: URL(fileURLWithPath: folder + "/" + Self.result))
        try JSONEncoder().encode(hashes).write(to: URL(fileURLWithPath: folder + "/" + Self.baseline))
        return (problems.count, folder)
    }
}

enum Database {
    typealias Rows = [String: [String: Any]]

    static func isDatabase(_ path: String) throws -> Bool {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        return try file.read(upToCount: 16) == Data("SQLite format 3\0".utf8)
    }

    /// Tables SpinLab fills by itself. A table this list does not know is compared.
    static func derived(_ key: String) -> Bool {
        ["assets", "asset_dependencies", "asset_operations", "coordinator_followup", "standardization_outcome",
         "sqlite_sequence"].contains { key.hasPrefix($0 + " ") }
    }

    private static func open(_ path: String, _ flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw Failure("数据库打不开：" + path)
        }
        sqlite3_busy_timeout(db, 10_000)
        return db
    }

    private static func query(_ db: OpaquePointer, _ sql: String) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure(String(cString: sqlite3_errmsg(db))) }
        var result = [[String: Any]]()
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw Failure(String(cString: sqlite3_errmsg(db))) }
            var row = [String: Any]()
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_NULL: break
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    row[name] = sqlite3_column_blob(statement, index).map { Data(bytes: $0, count: count).base64EncodedString() } ?? ""
                default: row[name] = String(cString: sqlite3_column_text(statement, index))
                }
            }
            result.append(row)
        }
    }

    /// Every row of every table, named by its table and primary key.
    private static func rows(_ db: OpaquePointer) throws -> Rows {
        var result = Rows()
        let quote = { (name: String) in "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        for table in try query(db, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap({ $0["name"] as? String }) {
            let keys = try query(db, "PRAGMA table_info(\(quote(table)))")
                .filter { $0["pk"] as? String != "0" }.compactMap { $0["name"] as? String }
            for (index, row) in try query(db, "SELECT * FROM \(quote(table))").enumerated() {
                let name = keys.isEmpty ? String(index) : keys.map { row[$0] as? String ?? "" }.joined(separator: " ")
                result[table + " " + name] = row
            }
        }
        return result
    }

    static func rows(_ path: String) throws -> Rows {
        let db = try open(path, SQLITE_OPEN_READONLY)
        defer { sqlite3_close(db) }
        return try rows(db)
    }

    /// SQLite's own backup, taken and checked inside one read transaction so that a running SpinLab cannot tear it.
    static func copy(_ source: String) throws -> Data {
        // SQLite removes its journal when done, which a locked folder refuses: build it outside, then copy it in.
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let made = work.appendingPathComponent("copy.sqlite").path

        let from = try open(source, SQLITE_OPEN_READONLY)
        defer { sqlite3_close(from) }
        _ = try query(from, "BEGIN")
        let rows = try rows(from)
        let to = try open(made, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        do {
            defer { sqlite3_close(to) }
            let backup = sqlite3_backup_init(to, "main", from, "main")
            sqlite3_backup_step(backup, -1)
            guard sqlite3_backup_finish(backup) == SQLITE_OK else { throw Failure("数据库没有复制完整：" + source) }
            // Without this the copy could not be opened from a read-only folder.
            _ = try query(to, "PRAGMA journal_mode = DELETE")
            guard try query(to, "PRAGMA integrity_check").first?["integrity_check"] as? String == "ok" else {
                throw Failure("数据库副本已损坏：" + source)
            }
        }
        guard try NSDictionary(dictionary: Self.rows(made)).isEqual(to: rows) else { throw Failure("数据库副本和原件不一致：" + source) }
        return try Data(contentsOf: URL(fileURLWithPath: made))
    }
}
