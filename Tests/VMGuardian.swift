import Foundation

@main enum VMGuardian {
    static func main() {
        var model = [CChar](repeating: 0, count: 128)
        var size = model.count
        guard CommandLine.arguments.count == 1, getuid() == 0, geteuid() == 0,
              sysctlbyname("hw.model", &model, &size, nil, 0) == 0,
              String(cString: model).hasPrefix("VirtualMac"),
              Control.system.protectedDirectory, !Control.system.session.isEmpty else { exit(77) }
        let state = Control.system
        let base = state.directory
        guard CommandLine.arguments[0] == base.appendingPathComponent("guardian").path else { exit(77) }
        let drill = base.appendingPathComponent("drill")
        func armed() -> Bool {
            var info = stat()
            return lstat(drill.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                info.st_uid == 0 && info.st_mode & 0o022 == 0
        }
        var guardian = Guardian(control: state) {
            guard armed() else { return false }
            _ = IncidentLock(url: base.appendingPathComponent("ordered")).persist()
            return SystemTool.run(["/sbin/shutdown", "-h", "now"], timeout: 5)?.status == 0
        }
        var measured = false
        for _ in 0..<10 {
            let sample = Reading.sample()
            if sample.complete {
                // Check the actual collector separately. Never mix the baseline into the drill.
                measured = true
                try? (sample.description + "\n").write(to: base.appendingPathComponent("measured"),
                                                         atomically: true, encoding: .utf8)
                break
            }
            sleep(1)
        }
        for _ in 0..<30 {
            if armed() { break }
            sleep(1)
        }
        guard armed(), measured,
              FileManager.default.fileExists(atPath: base.appendingPathComponent("measured").path)
        else { exit(78) }
        // Inject capacity only inside the disposable VM. No disk-filling workload.
        for gb in [20, 19, 18, 15, 15, 15] {
            sleep(2)
            let tick = Int(ProcessInfo.processInfo.systemUptime)
            if gb == 15 && !state.incident.active { exit(78) }
            guardian.receive(tick, free: Int64(gb) * 1_000_000_000)
        }
        sleep(30)
    }
}
