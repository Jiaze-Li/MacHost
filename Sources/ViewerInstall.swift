import AppKit

enum ViewerInstall {
    enum Failure: Error { case unsafeDestination, signing, running, publish, verify }
    static let id = "local.machost.viewer"
    static let files = ["Info.plist", "Resources/MacHost.icns", "MacOS/MacHost", "_CodeSignature/CodeResources"]

    static func signed(_ url: URL) -> Bool {
        SystemTool.run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=identifier \"\(id)\"", url.path],
                       timeout: 10)?.status == 0
    }

    // Build and test use only .build/machost. Only this command publishes a bundle.
    static func publish(to app: URL, running: Bool? = nil, verify: (URL) -> Bool = signed) throws -> Bool {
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
        guard SystemTool.run(["/usr/bin/codesign", "--force", "--sign", "-", temp.path], timeout: 10)?.status == 0,
              signed(temp) else { throw Failure.signing }
        let exists = fm.fileExists(atPath: app.path)
        if exists {
            let expected = Set(["Contents", "Contents/MacOS", "Contents/Resources", "Contents/_CodeSignature"]
                + files.map { "Contents/" + $0 })
            guard app.resolvingSymlinksInPath().path == app.path, signed(app),
                  try files.allSatisfy({ try fm.attributesOfItem(atPath: app.appending(path: "Contents/" + $0).path)[.type] as? FileAttributeType == .typeRegular }),
                  try Set(fm.subpathsOfDirectory(atPath: app.path)) == expected else { throw Failure.unsafeDestination }
            if fm.contentsEqual(atPath: temp.path, andPath: app.path) { return false }
            if running ?? !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
                throw Failure.running
            }
        }
        // Atomic swap leaves the old bundle at the hidden, extensionless path.
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(temp.path, app.path, flags) == 0 else { throw Failure.publish }
        guard verify(app) else {
            dispose = exists ? renamex_np(temp.path, app.path, flags) == 0 : renamex_np(app.path, temp.path, flags) == 0
            if !dispose { print("请检查安装状态，保留暂存目录", temp.path) }
            throw Failure.verify
        }
        return true
    }
}
