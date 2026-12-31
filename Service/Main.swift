import Foundation

@main enum Service {
    static func main() {
        let base = Control.system
        guard getuid() == 0, geteuid() == 0, getppid() == 1,
              CommandLine.arguments == ["/private/var/db/machost/guardian"],
              base.protectedDirectory, !base.session.isEmpty else { exit(77) }
        let guardPath = CommandLine.arguments[0]
        let fd = open(guardPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0, info.st_mode & 0o022 == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { exit(77) }
        defer { close(fd) }
        var latest: Reading?
        var monitor = Guardian(control: base, tools: .init(signal: ProcessIdentity.deliver)) {
            // Fixed command. No policy overrides, shell, project hooks or user-supplied arguments.
            return SystemTool.run(["/sbin/shutdown", "-h", "now"], timeout: 5, statusOnly: true) {
                // Never put file I/O in front of the shutdown command.
                if let latest { base.recordDispatch(latest) }
            }?.status == 0
        }
        monitor.serve(next: {
            latest = Reading.sample()
            return latest
        }, pause: { _ = sleep($0) })
    }
}
