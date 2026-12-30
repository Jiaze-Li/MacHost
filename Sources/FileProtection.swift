import SwiftUI

enum FileSource: String, CaseIterable {
    case data = "数据 · data", config = "配置 · config", remove = "删除提醒 · remove", watch = "我的关注"
}

struct FileEntry: Identifiable {
    let path: String
    let source: FileSource
    var id: String { source.rawValue + path }
    var accessLabel = "未核验"

    func matches(_ query: String, _ filter: FileSource?) -> Bool {
        (filter == nil || source == filter) && (query.isEmpty || path.localizedCaseInsensitiveContains(query))
    }

    static func permission(_ path: String) -> String {
        var info = stat()
        guard stat(path, &info) == 0 else { return errno == ENOENT ? "路径不存在" : "无法核验" }
        if access(path, W_OK) == 0 { return "可写" }
        return [EACCES, EROFS, EPERM].contains(errno) ? "写入受限" : "无法核验"
    }
}

struct FilePolicy: Decodable {
    let data, config, remove: [String]

    func entries(home: String) throws -> [FileEntry] {
        var rows = [FileEntry]()
        for (source, paths) in [(FileSource.data, data), (.config, config), (.remove, remove)] {
            var seen = Set<String>()
            for path in paths {
                let absolute = path.hasPrefix("~/") ? home + path.dropFirst() : path
                guard absolute.hasPrefix("/"), !absolute.contains("\0") else { throw CocoaError(.fileReadCorruptFile) }
                if seen.insert(absolute).inserted { rows.append(FileEntry(path: absolute, source: source)) }
            }
        }
        return rows
    }

    static func load(home: String) throws -> [FileEntry] {
        let fd = open(home + "/dotfiles/data-guard/paths.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let bytes = try file.read(upToCount: 262145), bytes.count <= 262144 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Self.self, from: bytes).entries(home: home)
    }
}

enum ArchiveCheck {
    static func localDirectory(_ url: URL) -> Bool {
        guard url.isFileURL, url.path != "/",
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey, .isSymbolicLinkKey])
        else { return false }
        return values.isDirectory == true && values.volumeIsLocal == true && values.isSymbolicLink == false
    }

    static func run(_ source: URL, _ archive: URL) -> String {
        guard localDirectory(source), localDirectory(archive), source.path != archive.path else {
            return "未核验，请选择两个不同的本地目录。"
        }
        // Correlate replies with this invocation. The ID does not authenticate the interpreter.
        let request = UUID().uuidString
        var timedOut = false
        let script = "__name__ = '__machost__'\n" + BatchScript.code
        let reply = SystemTool.run(["/usr/bin/python3", "-I", "-B", "-c", script, request,
                                    source.path, archive.path], timeout: 120, onTimeout: { timedOut = true })
        return summary(reply, request: request, timedOut: timedOut)
    }

    private struct Report: Decodable {
        let request: String
        let flags: (locked: Bool, anchored: Bool)?

        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            request = try fields.decode(String.self)
            flags = fields.isAtEnd ? nil : try (fields.decode(Bool.self), fields.decode(Bool.self))
            guard fields.isAtEnd else {
                throw DecodingError.dataCorruptedError(in: fields, debugDescription: "Unexpected batch fields")
            }
        }
    }

    static func summary(_ reply: SystemTool.Reply?, request: String, timedOut: Bool = false) -> String {
        if timedOut { return "未核验，核验超时（120 秒）。" }
        guard let reply else { return "未核验，无法启动 Python 或核验进程异常中断。" }
        guard reply.status == 0 || reply.status == 3 else {
            return "未核验，Python 核验工具运行失败（退出码 \(reply.status)）。"
        }
        let invalid = "未核验，核验工具返回的结果格式或请求标识异常。"
        guard let report = try? JSONDecoder().decode(Report.self, from: reply.data),
              report.request == request else { return invalid }
        if reply.status == 3 {
            return report.flags == nil ? "未通过 · 读取失败或副本不符。请保留原件。" : invalid
        }
        guard let flags = report.flags else { return invalid }
        if flags.locked && flags.anchored {
            return "字节一致，副本和上层路径符合本次权限基线。请保留原件，另验独立备份。"
        }
        let seal = flags.locked ? "符合 root 只读基线" : "副本权限未达标"
        let risk = flags.anchored ? "" : "，上层路径未受保护"
        return "未通过 · 字节一致，" + seal + risk + "。请保留原件。"
    }
}

@MainActor final class FileProtectionModel: ObservableObject {
    @Published var showingFiles = true
    @Published var query = ""
    @Published var filter: FileSource?
    let batch = ArchiveModel()
    private let defaults: UserDefaults
    private let key = "watchedFilePaths"
    @Published private(set) var rules = [FileEntry]()
    @Published private(set) var watched: [FileEntry]
    @Published private(set) var issue: String?
    @Published private(set) var checking = false
    @Published private(set) var checkedAt: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        watched = (defaults.stringArray(forKey: key) ?? []).map { FileEntry(path: $0, source: .watch) }
    }

    func watch(_ paths: [String]) {
        guard !checking else { return }
        for path in paths where !watched.contains(where: { $0.path == path }) {
            watched.append(FileEntry(path: path, source: .watch))
        }
        defaults.set(watched.map(\.path), forKey: key)
    }

    func remove(_ path: String) {
        guard !checking else { return }
        watched.removeAll { $0.path == path }
        defaults.set(watched.map(\.path), forKey: key)
    }

    func refresh(home: String = NSHomeDirectory(), inspect: Bool = false) async {
        guard !checking else { return }
        checking = true
        checkedAt = nil
        let result = await Task.detached(priority: .utility) { [watched] in
            func read(_ rows: [FileEntry]) -> [FileEntry] {
                rows.map { FileEntry(path: $0.path, source: $0.source,
                                     accessLabel: inspect ? FileEntry.permission($0.path) : "未核验") }
            }
            return (try? read(FilePolicy.load(home: home)), read(watched))
        }.value
        issue = result.0 == nil ? "无法读取规则，请检查 ~/dotfiles/data-guard/paths.json 的格式与访问权限。" : nil
        rules = result.0 ?? []
        watched = result.1
        checkedAt = inspect ? Date() : nil
        checking = false
    }
}

struct DashboardPicker: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        Picker("主窗口页面", selection: $model.showingFiles) {
            Text("文件保护").tag(true)
            Text("本机概览").tag(false)
        }
        .labelsHidden().pickerStyle(.segmented).controlSize(.large).frame(width: 220)
    }
}

struct FileProtectionPage: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        let rows = (model.rules + model.watched).filter { $0.matches(model.query, model.filter) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("文件保护", systemImage: "lock.doc").font(.title2.bold())
                Text("规则 \(model.rules.count)  ·  关注 \(model.watched.count)").foregroundStyle(.secondary)
                Spacer()
                if let date = model.checkedAt {
                    Text(date, style: .time).foregroundStyle(.secondary)
                }
                Button(model.checking ? "正在检查…" : "刷新并检查写权限", systemImage: "arrow.clockwise") {
                    Task { await model.refresh(inspect: true) }
                }.keyboardShortcut("r")
                Button("添加关注", systemImage: "plus") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    panel.prompt = "添加关注"
                    if panel.runModal() == .OK {
                        model.watch(panel.urls.map(\.path))
                        model.query = ""
                        model.filter = .watch
                    }
                }.buttonStyle(.borderedProminent)
            }.disabled(model.checking)
            Text("data-guard 静态清单仅表示规则意图，删除提醒仅针对部分命令。关注只记录路径，不改变权限。")
            Text("写权限仅反映检查时 MacHost 的访问能力，不能证明其他客户端受限、无法删除或一定触发 Touch ID。")
                .foregroundStyle(.secondary)
            if let issue = model.issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            HStack {
                TextField("搜索名称或完整路径", text: $model.query).textFieldStyle(.roundedBorder)
                Picker("来源", selection: $model.filter) {
                    Text("全部").tag(FileSource?.none)
                    ForEach(FileSource.allCases, id: \.self) { source in
                        Text(source.rawValue).tag(Optional(source))
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        FileProtectionRow(entry: row) { model.remove(row.path) }
                            .disabled(model.checking)
                        Divider()
                    }
                }
            }.overlay {
                if rows.isEmpty {
                    Text(model.checking ? "正在读取…" : "没有匹配项，可切换来源、清空搜索或添加关注。").foregroundStyle(.secondary)
                }
            }
            ArchivePanel(model: model.batch)
        }
    }
}

struct FileProtectionRow: View {
    let entry: FileEntry
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(entry.source.rawValue).font(.callout).frame(width: 130, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text((entry.path as NSString).lastPathComponent).fontWeight(.medium).lineLimit(1)
                Text(entry.path).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .truncationMode(.middle).textSelection(.enabled).help(entry.path)
            }
            Spacer()
            Text(entry.accessLabel).foregroundStyle(entry.accessLabel == "可写" ? Color.orange : Color.secondary)
            Button("在 Finder 显示", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            }.labelStyle(.iconOnly).help("在 Finder 显示")
            if entry.source == .watch {
                Button("取消关注", action: remove)
            }
        }.padding(.vertical, 9)
    }
}

@MainActor final class ArchiveModel: ObservableObject {
    @Published var source: URL?
    @Published var archive: URL?
    @Published var running = false
    @Published var result = "未核验"
}

private struct ArchivePanel: View {
    @ObservedObject var model: ArchiveModel

    private func choose(_ title: String, _ selection: Binding<URL?>) -> some View {
        Button {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.prompt = title
            if panel.runModal() == .OK {
                selection.wrappedValue = panel.url
                model.result = "未核验"
            }
        } label: {
            Text(selection.wrappedValue.map { title + " · " + $0.path } ?? title)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity)
        }.help(selection.wrappedValue?.path ?? title)
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("封存副本核验", systemImage: "archivebox").font(.headline)
                Text("仅选静止、已下载的本地目录，避开云目录和活跃库。递归比对内容，检查副本和上层路径。")
                Text("仅查 root 所有权、模式位与当前用户写权限。未全面审计 ACL、已有写入句柄或整库恢复。").font(.callout).foregroundStyle(.secondary)
                HStack {
                    choose("选择原始目录", $model.source)
                    choose("选择封存副本", $model.archive)
                    Button(model.running ? "正在核验…" : "开始核验") {
                        guard let source = model.source, let archive = model.archive else { return }
                        model.running = true
                        model.result = "核验中，请保持两份目录静止。"
                        Task {
                            let summary = await Task.detached(priority: .utility) { ArchiveCheck.run(source, archive) }.value
                            model.result = Date().formatted(date: .abbreviated, time: .standard) + " · " + summary
                            model.running = false
                        }
                    }.disabled(model.source == nil || model.archive == nil || model.source == model.archive)
                }.disabled(model.running)
                Text(model.result).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(6)
        }
    }
}
