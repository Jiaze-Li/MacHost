import Foundation

struct AgentGuardSnapshot {
    let scriptsReadable: Bool
    let wiredClients: [String]
    let recentDenials: [String]
}

struct DesktopGuardSnapshot {
    let state: String
    let ruleCount: Int
    let recentTerminations: [String]
}

struct ProtectionSnapshot {
    let guardian: DiskStatus
    let guardianEvents: [String]
    let agentGuard: AgentGuardSnapshot
    let desktopGuard: DesktopGuardSnapshot
    let isolatedToolInstalled: Bool
    let archiveLockLastLog: String

    var summaryLines: [String] {
        let events = guardianEvents.joined(separator: "\n")
        let wired = agentGuard.wiredClients.joined(separator: "、")
        let denials = agentGuard.recentDenials.isEmpty ? "暂无可读记录" : agentGuard.recentDenials.joined(separator: "\n")
        let terminations = desktopGuard.recentTerminations.isEmpty ? "暂无可读记录" : desktopGuard.recentTerminations.joined(separator: "\n")
        return [
            "Guardian · \(guardian.title) · \(guardian.detail)\n磁盘、内存和受控任务 · " +
                (events.isEmpty ? "暂无可读限制记录，详细日志仅管理员可读" : events),
            "Agent Guard · \(agentGuard.scriptsReadable ? "脚本可读" : "脚本缺失") · 命令与电脑操作\n配置引用（不代表会话已加载） · \(wired.isEmpty ? "未发现" : wired)\n最近拒绝 · \(denials)",
            "Desktop Guard · \(desktopGuard.state) · 新启动的桌面应用，\(desktopGuard.ruleCount) 条指纹\n确认终止 · \(terminations)",
            "agent-isolated · \(isolatedToolInstalled ? "已安装" : "未安装或不完整") · 仅手动启动的命令及其子进程，无桌面连接，拒绝信息由调用进程接收",
            "ArchiveLock · 文件系统拒绝操作不逐次记载，最近巡检\n" + archiveLockLastLog
        ]
    }

    static func read(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ProtectionSnapshot {
        let root = home.appending(path: ".local/share/agent-guard")
        func text(_ file: URL) -> String {
            guard let bytes = try? SafeFile.read(file, limit: 512 * 1024, tail: true) else { return "" }
            return String(decoding: bytes, as: UTF8.self)
        }
        func recent(_ name: String, matching: String = " ") -> [String] {
            text(root.appending(path: name)).split(separator: "\n")
                .filter { $0.contains(matching) }.suffix(3).map(String.init)
        }
        let guardian = DiskStatus.sample()
        let events = Control.system.history.split(separator: "\n").filter {
            $0.contains("action=") && !$0.contains("action=allow")
        }.suffix(2).map(String.init)
        let job = Host.launchctl("print", "gui/\(getuid())/local.desktop-guard")
        let binary = root.appending(path: "DesktopGuard").path
        let known = job?.text.split(separator: "\n").contains("\tprogram = \(binary)") == true
        let state = known ? Host.status(job).0 : "未确认运行"
        let rules = text(root.appending(path: "blocked.sha256")).split(whereSeparator: \.isWhitespace)
            .filter { $0.count == 64 && $0.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
        let clients = [("Codex", ".codex/hooks.json"), ("Codex API", ".codex-api/hooks.json"),
                       ("Claude", ".claude/settings.json"), ("Gemini", ".gemini/settings.json"),
                       ("agy", ".gemini/config/hooks.json"), ("OpenCode", ".config/opencode/plugins/agent-guard/index.js")]
        // Only read the two shared configurations we know. Keep O_NOFOLLOW
        // on the final file and never open a path supplied by an arbitrary link.
        let shared = [".codex-api/hooks.json": ".codex/hooks.json",
                      ".claude/settings.json": "dotfiles/claude/.claude/settings.json"]
        func configuration(_ path: String) -> String {
            let file = home.appending(path: path)
            if let other = shared[path],
               let link = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) {
                let target = home.appending(path: other)
                guard link == target.path || link == "../" + other else { return "" }
                return text(target)
            }
            return text(file)
        }
        let wired = clients.filter { configuration($0.1).contains("agent-guard/guard.py") }.map(\.0)
        let fm = FileManager.default
        let hooks = ["guard.py", "desktop.py"].allSatisfy { fm.isReadableFile(atPath: root.appending(path: $0).path) }
        let isolated = fm.isExecutableFile(atPath: home.appending(path: ".local/bin/agent-isolated").path)
        let lastLockLog = text(URL(fileURLWithPath: "/Library/ArchiveLock/lock.log"))
            .split(separator: "\n").suffix(1).joined()
        return ProtectionSnapshot(
            guardian: guardian,
            guardianEvents: events,
            agentGuard: AgentGuardSnapshot(scriptsReadable: hooks, wiredClients: wired, recentDenials: recent("denials.log")),
            desktopGuard: DesktopGuardSnapshot(state: state, ruleCount: rules.count,
                                               recentTerminations: recent("desktop.log", matching: " terminated=true ")),
            isolatedToolInstalled: isolated,
            archiveLockLastLog: lastLockLog
        )
    }
}
