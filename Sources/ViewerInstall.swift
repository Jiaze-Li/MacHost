import AppKit
import Security

enum ViewerInstall {
    enum Failure: Error { case unsafeDestination, signing, running, publish, verify }
    static let id = "local.machost.viewer"
    static let files = ["Info.plist", "Resources/MacHost.icns", "MacOS/MacHost", "_CodeSignature/CodeResources"]

    static func signed(_ url: URL) -> Bool {
        SystemTool.run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=identifier \"\(id)\"", url.path],
                       timeout: 10)?.status == 0
    }

    static func identity(at path: URL) throws -> String {
        let raw: String
        do { raw = try String(contentsOf: path, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return "-" }
        let fingerprint = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard fingerprint.utf8.count == 40, fingerprint.allSatisfy({ $0.isHexDigit }) else {
            throw Failure.signing
        }
        return fingerprint
    }

    // Compare signed code directories, since CMS signing times can differ.
    struct Signature: Equatable {
        let hash: Data
        let adhoc: Bool

        init(_ url: URL) throws {
            var code: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let fields = info as? [String: Any],
                  let digest = fields[kSecCodeInfoUnique as String] as? Data,
                  let flags = fields[kSecCodeInfoFlags as String] as? UInt32 else { throw Failure.signing }
            hash = digest
            adhoc = flags & 0x2 != 0  // CS_ADHOC (mach-o code signing flags)
        }
    }

    static func matches(_ url: URL, identity: String) -> Bool {
        let requirement = "=identifier \"\(id)\" and certificate leaf = H\"\(identity)\""
        return SystemTool.run(["/usr/bin/codesign", "--verify", "--strict", "-R", requirement, url.path],
                              timeout: 10)?.status == 0
    }

    // Build and test use only .build/machost. Only this command publishes a bundle.
    static func publish(to app: URL, identity: String = "-", running: Bool? = nil, verify: (URL) -> Bool = signed) throws -> Bool {
        let fm = FileManager.default
        let parent = app.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appending(path: ".machost-\(UUID())")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        var dispose = true
        defer {
            if dispose && fm.fileExists(atPath: temp.path) {
                do { try fm.removeItem(at: temp) }
                catch { print("暂存清理失败", temp.path, error) }
            }
        }
        let contents = temp.appending(path: "Contents")
        for (source, name) in zip(["Sources/Info.plist", "Sources/MacHost.icns", ".build/machost"], files) {
            let target = contents.appending(path: name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard try fm.attributesOfItem(atPath: source)[.type] as? FileAttributeType == .typeRegular else {
                throw Failure.unsafeDestination
            }
            try fm.copyItem(atPath: source, toPath: target.path)
        }
        let exists = fm.fileExists(atPath: app.path)
        if exists {
            let expected = Set(["Contents", "Contents/MacOS", "Contents/Resources", "Contents/_CodeSignature"]
                + files.map { "Contents/" + $0 })
            guard app.resolvingSymlinksInPath().path == app.path, signed(app),
                  try files.allSatisfy({ try fm.attributesOfItem(atPath: app.appending(path: "Contents/" + $0).path)[.type] as? FileAttributeType == .typeRegular }),
                  try Set(fm.subpathsOfDirectory(atPath: app.path)) == expected else { throw Failure.unsafeDestination }
        }
        let previous = exists ? try Signature(app) : nil
        if previous?.adhoc == false && (identity == "-" || !matches(app, identity: identity)) {
            throw Failure.signing
        }
        guard SystemTool.run(["/usr/bin/codesign", "--force", "--timestamp=none", "--sign", identity, temp.path],
                             timeout: 60)?.status == 0, signed(temp),
              identity == "-" || matches(temp, identity: identity) else { throw Failure.signing }
        let candidate = try Signature(temp)
        if exists {
            if previous == candidate { return false }
            if running ?? !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
                throw Failure.running
            }
        }
        // Atomic swap leaves the old bundle at the hidden, extensionless path.
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(temp.path, app.path, flags) == 0 else { throw Failure.publish }
        guard verify(app), (try? Signature(app)) == candidate,
              identity == "-" || matches(app, identity: identity) else {
            dispose = exists ? renamex_np(temp.path, app.path, flags) == 0 : renamex_np(app.path, temp.path, flags) == 0
            if !dispose { print("请检查安装状态，保留暂存目录", temp.path) }
            throw Failure.verify
        }
        return true
    }
}
