import Foundation

// Only called with fixed system executables. No shell or caller-supplied environment.
enum SystemTool {
    struct Reply { let status: Int32; let data: Data }

    static func run(_ args: [String], timeout: Double, statusOnly: Bool = false,
                    onTimeout: () -> Void = {}, onLaunch: () -> Void = {}) -> Reply? {
        guard let path = args.first, path.hasPrefix("/"), timeout > 0 else { return nil }
        let pipe = Pipe()
        let input = pipe.fileHandleForReading
        let output = pipe.fileHandleForWriting
        let fd = input.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let stdoutAction = statusOnly
            ? posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
            : posix_spawn_file_actions_adddup2(&actions, output.fileDescriptor, 1)
        guard stdoutAction == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0
        else { return nil }
        var argv = args.map { strdup($0) } + [nil]
        var env = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var pid: pid_t = 0
        guard !argv.dropLast().contains(nil), env[0] != nil,
              posix_spawn(&pid, path, &actions, nil, &argv, &env) == 0, pid > 1 else { return nil }
        output.closeFile()
        onLaunch()
        var status: Int32 = 0
        var running = true
        defer {
            if running {
                // This is our own unreaped child. Never signal a caller-provided PID.
                kill(pid, SIGKILL)
                DispatchQueue.global().async { [pid] in
                    while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 32768)
        while ProcessInfo.processInfo.systemUptime < deadline {
            let n = statusOnly ? 0 : read(fd, &bytes, bytes.count)
            if n > 0 {
                guard data.count + n <= 4_194_304 else { return nil }
                data.append(contentsOf: bytes.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { return nil }
            if !running {
                // Another process may still own the pipe. EAGAIN is not EOF.
                if n < 0 { usleep(10_000); continue }
                guard status & 127 == 0 else { return nil }
                return Reply(status: status >> 8, data: data)
            }
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { running = false }
            else if result == 0 { usleep(10_000) }
            else if errno != EINTR { running = false; return nil }
        }
        onTimeout()
        return nil
    }
}
