import SwiftUI

struct LockedFolder: Identifiable {
    let path: String
    let report: Lock.Report
    var id: String { path }
}

@MainActor final class FileProtectionModel: ObservableObject {
    enum Section { case home, files, overview, resources, local, operations }
    @Published var section = Section.home
    var showingFiles: Bool { section == .files }
    @Published private(set) var protections = [String]()
    @Published private(set) var folders = [LockedFolder]()
    @Published private(set) var checkedAt: Date?

    var locked: Bool { !folders.isEmpty && folders.allSatisfy(\.report.complete) }
    var title: String {
        checkedAt == nil ? "归档 · 检查中…" : folders.isEmpty ? "归档 · 没有安装锁" : locked ? "归档 · 已锁好" : "归档 · 未全部锁好"
    }

    func refresh(list: String = Folders.installed, home: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        let result = await Task.detached(priority: .utility) {
            ((try? Folders.load(list)) ?? []).map { LockedFolder(path: $0, report: Lock.run([$0])) }
        }.value
        guard !Task.isCancelled else { return }
        let rows = await Task.detached(priority: .utility) { ProtectionRows.read(home: home) }.value
        guard !Task.isCancelled else { return }
        protections = rows
        folders = result
        checkedAt = Date()
    }
}

struct DashboardPicker: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        Picker("主窗口页面", selection: $model.section) {
            Text("首页").tag(FileProtectionModel.Section.home)
            Text("文件保护").tag(FileProtectionModel.Section.files)
            Text("本机概览").tag(FileProtectionModel.Section.overview)
            Text("本机文件").tag(FileProtectionModel.Section.local)
            Text("资源管理").tag(FileProtectionModel.Section.resources)
            Text("运维").tag(FileProtectionModel.Section.operations)
        }
        .labelsHidden().pickerStyle(.segmented).controlSize(.large).frame(width: 514)
    }
}

struct FileProtectionPage: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.title, systemImage: model.locked ? "lock.fill" : "lock.open")
                    .font(.title2.bold()).foregroundStyle(model.locked ? Color.green : .orange)
                Spacer()
                if let date = model.checkedAt { Text(date, style: .time).foregroundStyle(.secondary) }
                Button("刷新", systemImage: "arrow.clockwise") { Task { await model.refresh() } }.keyboardShortcut("r")
            }
            Text("归档锁只覆盖下列目录。新文件的内容保护以巡检结果为准。").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.protections, id: \.self) { row in
                        Text(row).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                    ForEach(model.folders) { folder in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.path).fontWeight(.medium)
                            Text(folder.report.summary).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

enum ProtectionRows {
    static func read(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let root = home.appending(path: ".local/share/agent-guard")
        let store = LocalStore()
        func text(_ file: URL) -> String {
            guard let bytes = try? store.read(file, limit: 512 * 1024, tail: true) else { return "" }
            return String(decoding: bytes, as: UTF8.self)
        }
        func recent(_ name: String, matching: String = " ") -> String {
            let lines = text(root.appending(path: name)).split(separator: "\n")
                .filter { $0.contains(matching) }.suffix(3)
            return lines.isEmpty ? "暂无可读记录" : lines.joined(separator: "\n")
        }
        let guardian = DiskStatus.sample()
        let events = Control.system.history.split(separator: "\n").filter {
            $0.contains("action=") && !$0.contains("action=allow")
        }.suffix(2).joined(separator: "\n")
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
        let wired = clients.filter { configuration($0.1).contains("agent-guard/guard.py") }
            .map { $0.0 }.joined(separator: "、")
        let fm = FileManager.default
        let hooks = ["guard.py", "desktop.py"].allSatisfy { fm.isReadableFile(atPath: root.appending(path: $0).path) }
        let isolated = fm.isExecutableFile(atPath: home.appending(path: ".local/bin/agent-isolated").path)
        return [
            "Guardian · \(guardian.title) · \(guardian.detail)\n磁盘、内存和受控任务 · " +
                (events.isEmpty ? "暂无可读限制记录，详细日志仅管理员可读" : events),
            "Agent Guard · \(hooks ? "脚本可读" : "脚本缺失") · 命令与电脑操作\n配置引用（不代表会话已加载） · \(wired.isEmpty ? "未发现" : wired)\n最近拒绝 · \(recent("denials.log"))",
            "Desktop Guard · \(state) · 新启动的桌面应用，\(rules.count) 条指纹\n确认终止 · \(recent("desktop.log", matching: " terminated=true "))",
            "agent-isolated · \(isolated ? "已安装" : "未安装或不完整") · 仅手动启动的命令及其子进程，无桌面连接，拒绝信息由调用进程接收",
            "ArchiveLock · 文件系统拒绝操作不逐次记载，最近巡检\n" +
                text(URL(fileURLWithPath: "/Library/ArchiveLock/lock.log")).split(separator: "\n").suffix(1).joined()
        ]
    }
}
