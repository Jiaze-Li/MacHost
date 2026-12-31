import SwiftUI

struct Operations: Codable {
    struct Row: Codable {
        var group, title, detail, state: String
        var bytes: Int64?
        var label, action, token: String?
    }
    var rows: [Row]
    var warnings: [String]
    var version: Int?

    func visible(group: String, search: String, differences: Bool) -> [Row] {
        rows.filter { row in
            (group.isEmpty || row.group == group) && (!differences || row.state != "一致") &&
            (search.isEmpty || [row.title, row.state, row.detail].contains { $0.localizedCaseInsensitiveContains(search) })
        }
    }

    private func index() throws -> [[String]: Row] {
        guard version == 1, !rows.isEmpty, rows.count <= 20000 else { throw CocoaError(.fileReadCorruptFile) }
        var result: [[String]: Row] = [:]
        for row in rows {
            let key = [row.group, row.title]
            guard !row.title.isEmpty, !row.group.isEmpty, result[key] == nil,
                  row.action == nil, row.token == nil, row.label == nil,
                  ["待核实", "已记录"].contains(row.state) else { throw CocoaError(.fileReadCorruptFile) }
            result[key] = row
        }
        return result
    }

    func compare(_ old: Operations) throws -> Operations {
        let before = try old.index(), after = try index()
        var diff = [Row]()
        for key in Set(before.keys).union(after.keys).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            guard var row = after[key] ?? before[key] else { continue }
            if let a = before[key], let b = after[key] {
                row.state = a.state != "已记录" || b.state != "已记录" ? "待核实" : a.detail == b.detail ? "一致" : "有变化"
                if a.detail != b.detail { row.detail = "原机  " + a.detail + "\n本机  " + b.detail }
            } else {
                row.state = before[key] == nil ? "本机新增" : "本机未见"
            }
            diff.append(row)
        }
        return Operations(rows: diff, warnings: old.warnings.map { "原机 · " + $0 } + warnings)
    }
}

enum OperationArea: String, CaseIterable {
    case automation = "脚本与任务", lifecycle = "停用与恢复", development = "开发环境", migration = "换机核对"

    var code: String {
        switch self {
        case .automation: OperationsScript.automation
        case .lifecycle: OperationsScript.lifecycle
        case .development: OperationsScript.development
        case .migration: OperationsScript.migration
        }
    }

    func run(_ args: [String] = []) -> SystemTool.Reply? {
        SystemTool.run(["/usr/bin/python3", "-I", "-B", "-c", code] + args, timeout: 45)
    }

    func load(baseline: URL? = nil) throws -> Operations {
        guard let reply = run(), reply.status == 0 else { throw CocoaError(.fileReadUnknown) }
        var result = try JSONDecoder().decode(Operations.self, from: reply.data)
        guard self == .migration else { return result }
        result.version = 1
        if let catalog = SkillCatalog.load(), catalog.status == 0,
           let report = try? JSONDecoder().decode(ResourceReport.self, from: catalog.data) {
            for key in report.records.keys.sorted() {
                let digest = report.records[key]?.sha256
                result.rows.append(.init(group: "技能与插件入口", title: key,
                                         detail: digest.map { "SHA-256  " + $0 } ?? "定义不可读",
                                         state: digest == nil ? "待核实" : "已记录"))
            }
        } else { result.warnings.append("技能清单不可用，需另行核对插件与技能") }
        if let baseline {
            let data = try LocalStore().read(baseline, limit: 4 << 20)
            return try result.compare(JSONDecoder().decode(Operations.self, from: data))
        }
        return result
    }
}

struct OperationsPage: View {
    @State private var area = OperationArea.automation
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("运维模块", selection: $area) {
                ForEach(OperationArea.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            OperationsList(area: area).id(area)
        }
    }
}

extension OperationArea {
    var hint: String {
        switch self {
        case .automation: "退出码和业务结果分开核对。脚本提及仅按文件名匹配，停用前请检查调用方。"
        case .lifecycle: "仅管理有唯一正本的五类个人任务。停用与恢复下次登录生效，当前会话不变。"
        case .development: "本地快照 · 分配量可能重叠，不能相加。仅核对本用户的占用，不执行清理。"
        case .migration: "先在原机导出，再到新机选择清单对比。仅核对定义，数据、授权和业务结果需另行验证。"
        }
    }
}

private struct OperationsList: View {
    @Environment(\.scenePhase) private var phase
    let area: OperationArea
    @State private var report: Operations?
    @State private var search = ""
    @State private var group = ""
    @State private var differences = false
    @State private var busy = false
    @State private var notice = ""
    @State private var pending: Operations.Row?
    @State private var compared: String?
    @State private var revision = 0
    @State private var latestLoad = UUID()
    @State private var baseline: URL?

    private func reload(_ file: URL? = nil) {
        baseline = file
        revision += 1
    }

    private func refresh(automatic: Bool = false) async {
        guard !Task.isCancelled else { return }
        // A detached load can outlive the view task that requested it.
        let request = UUID()
        latestLoad = request
        busy = true
        notice = ""
        if !automatic {
            report = nil
            group = ""
            search = ""
        }
        let source = area, file = baseline
        let result = await Task.detached(priority: .utility) { try? source.load(baseline: file) }.value
        guard !Task.isCancelled, latestLoad == request else { return }
        report = result
        compared = file?.lastPathComponent
        differences = file != nil
        if result == nil { notice = "未能完成核对，请检查访问权限、采集时间和清单格式。" }
        busy = false
    }

    private func save(_ report: Operations) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MacHost-原机清单.json"
        panel.message = "仅供个人使用，含软件名称、任务标签和摘要。请选择新文件。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try JSONEncoder().encode(report)
            guard data.count <= 4 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .withoutOverwriting)
            notice = "已导出 " + url.lastPathComponent
        } catch { notice = "保存失败，请选择可写的新文件名。" }
    }

    private func apply(_ row: Operations.Row) {
        guard area == .lifecycle, let action = row.action, let label = row.label, let token = row.token else { return }
        busy = true
        Task {
            let reply = await Task.detached(priority: .utility) {
                OperationArea.lifecycle.run([action, label, token])
            }.value
            await refresh()
            let message = reply?.status == 0 ? row.detail : "无法确认操作成功，请重新核对入口、正本和保留区。"
            notice = message + (notice.isEmpty ? "" : " · " + notice)
        }
    }

    private var commands: some View {
        HStack {
            Text(compared.map { "对比 · " + $0 } ?? area.rawValue).font(.title2.bold()).lineLimit(1)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if area == .migration {
                if let report, report.version == 1 {
                    Button("导出清单") { save(report) }
                }
                Button("对比原机清单") {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let file = panel.url { reload(file) }
                }
            }
            Button(compared == nil ? "刷新" : "返回本机清单", systemImage: "arrow.clockwise") { reload() }
                .keyboardShortcut("r")
        }.disabled(busy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            commands
            Text(area.hint).foregroundStyle(.secondary)
            if !notice.isEmpty { Text(notice).fontWeight(.medium).textSelection(.enabled) }
            if let report {
                if !report.warnings.isEmpty {
                    ScrollView { Text(report.warnings.joined(separator: " · ")).foregroundStyle(.orange) }
                        .frame(maxHeight: 48)
                }
                let rows = report.visible(group: group, search: search, differences: differences)
                HStack {
                    Picker("分组", selection: $group) {
                        Text("全部分组").tag("")
                        ForEach(Set(report.rows.map(\.group)).sorted(), id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(width: 185)
                    if compared != nil { Toggle("隐藏一致项", isOn: $differences) }
                    Text("\(rows.count) / \(report.rows.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    TextField("搜索名称、路径或状态", text: $search).textFieldStyle(.roundedBorder).frame(width: 245)
                }
                if rows.isEmpty {
                    ContentUnavailableView("没有匹配记录", systemImage: "tray")
                } else {
                    List(rows.indices, id: \.self) { i in
                        let row = rows[i]
                        HStack(alignment: .top, spacing: 16) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(row.group).font(.caption).foregroundStyle(.secondary)
                                Text(row.title).font(.headline)
                                Text(row.detail).font(.callout).foregroundStyle(.secondary)
                            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            VStack(alignment: .trailing, spacing: 6) {
                                if let bytes = row.bytes { Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).font(.headline) }
                                Text(row.state).foregroundStyle(["待核实", "本机未见", "有变化", "占用未知"].contains(row.state) ? Color.orange : Color.secondary)
                                if area == .lifecycle, let action = row.action {
                                    Button(action == "pause" ? "停用…" : action == "restore" ? "恢复…" : "退役…") {
                                        pending = row
                                    }.buttonStyle(.bordered).disabled(busy)
                                }
                            }
                        }.padding(.vertical, 6)
                    }.listStyle(.inset(alternatesRowBackgrounds: true))
                }
            }
            Spacer(minLength: 0)
        }.task(id: area == .automation && phase != .active ? -1 : revision) {
            guard area != .automation || phase == .active else { return }
            await refresh(automatic: area == .automation && report != nil)
            guard area == .automation else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await refresh(automatic: true)
            }
        }
        .alert("确认修改启动入口？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { row in
            Button("确认", role: .destructive) { apply(row) }
            Button("取消", role: .cancel) {}
        } message: { row in Text(row.title + "\n" + row.detail) }
    }
}
