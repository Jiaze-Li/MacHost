import AppKit
import CryptoKit

let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/agent-guard")
let args = CommandLine.arguments
if args.count != 1 && (!(3...4).contains(args.count) || args[1] != "--check") { exit(64) }
let rules = args.count == 4 ? URL(fileURLWithPath: args[3]) : root.appendingPathComponent("blocked.sha256")
let report = root.appendingPathComponent("desktop.log")
let scan = DispatchQueue(label:"local.rhythm.desktop-inspection",qos:.utility)
func record(_ text:String) {
    let bytes = Data("\(ISO8601DateFormatter().string(from:Date())) \(text)\n".utf8)
    if let file = try? FileHandle(forWritingTo:report) {
        defer {try? file.close()}
        if let n = try? file.seekToEnd(),n<256*1024 {
            try? file.write(contentsOf:bytes)
            return
        }
    }
    try? bytes.write(to:report,options:.atomic)
}
func verdict(_ url:URL) -> (String,Bool)? {
    guard let size = try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size>0, size<128*1024*1024,
          let data = try? Data(contentsOf:url) else {return nil}
    let digest = SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
    let list = (try? String(contentsOf:rules,encoding:.utf8)) ?? ""
    if list.split(whereSeparator: { $0.isWhitespace }).contains(Substring(digest)) {return (digest,true)}
    func contains(_ s:String)->Bool { data.range(of:Data(s.utf8)) != nil }
    if (contains("activateIgnoringOtherApps:") && (contains("makeKeyWindow") || contains("makeKeyAndOrderFront:"))) || contains("_CGEventTapCreate") || contains("_CGCaptureAllDisplays") {return (digest,false)}
    return nil
}
if args.count > 1 {
    if let (digest,deny)=verdict(URL(fileURLWithPath:CommandLine.arguments[2])) {
        print(deny ? "blocked" : "observe",digest)
    } else { print("no match") }
    exit(0)
}
let workspace=NSWorkspace.shared
var live=Set(workspace.runningApplications.map{$0.processIdentifier})
func refresh(){
    let apps=workspace.runningApplications
    let next=Set(apps.map{$0.processIdentifier})
    let added=next.subtracting(live)
    live=next
    for app in apps where added.contains(app.processIdentifier) {
        let pid=app.processIdentifier
        guard pid>1, let url=app.executableURL, !url.path.hasPrefix("/System/"), !url.path.hasPrefix("/usr/"),
            !url.path.hasPrefix("/Library/Apple/") else {continue}
        let start=ProcessInfo.processInfo.systemUptime
        scan.async {
            // Avoid loading large installed applications. Check copies of the known
            // build even if someone moved them to /Applications or renamed them.
            if url.path.hasPrefix("/Applications/"), app.bundleIdentifier != "local.rhythm.daily",
               (try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize) != 464960 { return }
            guard let (digest,deny)=verdict(url) else {return}
            DispatchQueue.main.async {
                guard !app.isTerminated, app == NSRunningApplication(processIdentifier:pid),app.executableURL==url else {return}
                guard deny else {
                    record("observe pid=\(pid) sha256=\(digest)")
                    return
                }
                let age=ProcessInfo.processInfo.systemUptime-start
                guard age < 5 else {record("late-match pid=\(pid)");return}
                let ok=app.forceTerminate()
                record("terminate-request=\(ok) pid=\(pid) sha256=\(digest) elapsed=\(age)")
                DispatchQueue.main.asyncAfter(deadline:.now()+1) {
                    record("terminated=\(app.isTerminated) pid=\(pid)")
                }
            }
        }
    }
}
let observer=workspace.observe(\.runningApplications, options:[.new]) { _,_ in
    DispatchQueue.main.async { refresh() }
}
let fallback = Timer.scheduledTimer(withTimeInterval:2,repeats:true) { _ in refresh() }
record("started")
withExtendedLifetime(observer) { RunLoop.main.run() }
