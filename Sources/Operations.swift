import SwiftUI

struct Operations: Codable {
    struct Choice: Codable {
        enum Kind: String, Codable {
            case pause, restore, retire
            var title: String {
                switch self {
                case .pause: "停用"
                case .restore: "恢复"
                case .retire: "退役"
                }
            }
        }
        let action: Kind
        let token, detail: String
    }

    struct Row: Codable {
        var group, title, detail, state: String
        var bytes: Int64?
        var label, action, token: String?
        var purpose, trigger, result: String?
        var actions: [Choice]?

        var needsAttention: Bool {
            ["脚本缺失", "解释器失效", "上次退出异常", "链接断开", "无执行权限"].contains { state.contains($0) }
        }

        var disabled: Bool { state == "已禁用" || state.hasPrefix("已禁用 · ") }

        var schedule: String? {
            trigger?.components(separatedBy: "、").map { part in
                let fields = part.split(separator: " ")
                guard fields.count == 3, fields[0] == "每", fields[2] == "秒",
                      let seconds = Int(fields[1]), seconds > 0 else { return part }
                if seconds.isMultiple(of: 3600) { return "每 \(seconds / 3600) 小时" }
                if seconds.isMultiple(of: 60) { return "每 \(seconds / 60) 分钟" }
                return part
            }.joined(separator: "、")
        }

        func matches(_ search: String) -> Bool {
            let fields = [title, state, detail, purpose, trigger, schedule, result].compactMap { $0 }
            let commands = actions?.map { $0.action.title } ?? []
            return search.isEmpty || (fields + commands).contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }
    var rows: [Row]
    var warnings: [String]
    var version: Int?
    var changes: [String]?

    struct Category: Identifiable {
        let id: String
        let name: String
        let icon: String
        let count: Int?
    }

    static let history = "近 7 天变化"

    var shortcuts: [Category] {
        [.init(id: "", name: "全部记录", icon: "tray.full", count: rows.count),
         .init(id: "需要关注", name: "需要关注", icon: "exclamationmark.triangle", count: rows.filter(\.needsAttention).count),
         .init(id: "已禁用", name: "已禁用", icon: "pause.circle", count: rows.filter(\.disabled).count),
         .init(id: Self.history, name: Self.history, icon: "clock.arrow.circlepath", count: changes?.count)]
    }

    var sources: [Category] {
        let order = ["用户启动项", "AI Hooks", "个人命令", "手动工具", "脚本正本", "脚本说明"]
        let icons = ["用户启动项": "power", "AI Hooks": "bolt", "个人命令": "terminal",
                     "手动工具": "wrench", "脚本正本": "doc.text", "脚本说明": "book"]
        let grouped = Dictionary(grouping: rows, by: \.group)
        return (order + Set(grouped.keys).subtracting(order).sorted()).compactMap { key in
            guard let items = grouped[key] else { return nil }
            return Category(id: key, name: key, icon: icons[key] ?? "folder", count: items.count)
        }
    }

    func visible(group: String, search: String, differences: Bool) -> [Row] {
        rows.filter { row in
            let selected = group.isEmpty || row.group == group ||
                (group == "需要关注" && row.needsAttention) || (group == "已禁用" && row.disabled)
            return selected && (!differences || row.state != "一致") && row.matches(search)
        }
    }

    private func index() throws -> [[String]: Row] {
        guard version == 1, !rows.isEmpty, rows.count <= 20000 else { throw CocoaError(.fileReadCorruptFile) }
        var result: [[String]: Row] = [:]
        for row in rows {
            let key = [row.group, row.title]
            guard !row.title.isEmpty, !row.group.isEmpty, result[key] == nil,
                  row.actions == nil, row.action == nil, row.token == nil, row.label == nil,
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
    case automation = "脚本管理", development = "开发环境", migration = "换机核对"

    var code: String {
        switch self {
        case .automation: OperationsScript.lifecycle
        case .development: OperationsScript.development
        case .migration: OperationsScript.migration
        }
    }

    func run(_ args: [String] = []) -> SystemTool.Reply? {
        SystemTool.run(["/usr/bin/python3", "-I", "-B", "-c", code] + args, timeout: 45)
    }

    func load(baseline: URL? = nil, recordChanges: Bool = false) throws -> Operations {
        guard let reply = run(self == .automation ? [recordChanges ? "--recent" : "--inventory"] : []), reply.status == 0 else { throw CocoaError(.fileReadUnknown) }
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
        case .automation: "展开记录查看详情。仅已核实的个人启动项可管理，退出码不代表业务结果。"
        case .development: "本地快照 · 分配量可能重叠，不能相加。仅核对本用户的占用，不执行清理。"
        case .migration: "先在原机导出，再到新机选择清单对比。仅核对定义，数据、授权和业务结果需另行验证。"
        }
    }
}

private struct AutomationBrowser: View {
    let report: Operations
    @Binding var group: String
    @Binding var search: String
    let applying: Bool
    let select: (String, String, Operations.Choice) -> Void

    private func category(_ item: Operations.Category) -> some View {
        let selected = group == item.id
        return Button {
            group = item.id
            search = ""
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon).frame(width: 17)
                    .foregroundStyle(selected ? Color.white : Color.accentColor)
                Text(item.name)
                Spacer()
                Text(item.count.map(String.init) ?? "—").monospacedDigit()
                    .foregroundStyle(selected ? Color.white : item.id == "需要关注" && (item.count ?? 0) > 0 ? Color.orange : Color.secondary)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.shortcuts) { category($0) }
                    Divider().padding(.vertical, 7)
                    Text("按来源").font(.caption.bold()).foregroundStyle(.secondary).padding(.leading, 10)
                    ForEach(report.sources) { category($0) }
                }.padding(7)
            }
            .frame(width: 184)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            if group == Operations.history {
                history
            } else {
                inventory
            }
        }
    }

    @ViewBuilder private var history: some View {
        if let changes = report.changes {
            let events = changes.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
            if events.isEmpty {
                ContentUnavailableView(search.isEmpty ? "近 7 天未记录到入口变化" : "没有匹配的变化",
                                       systemImage: "clock.arrow.circlepath",
                                       description: Text("从首次完整检查开始记录新增、变更和消失的入口。"))
            } else {
                List(events.indices, id: \.self) { index in
                    Text(events[index]).textSelection(.enabled).padding(.vertical, 5)
                }.listStyle(.plain)
            }
        } else {
            ContentUnavailableView("变更记录不可用", systemImage: "clock.badge.exclamationmark")
        }
    }

    @ViewBuilder private var inventory: some View {
        let rows = report.visible(group: group, search: search, differences: false)
        if rows.isEmpty {
            let quiet = search.isEmpty && group == "需要关注" && report.warnings.isEmpty
            ContentUnavailableView(quiet ? "未发现需要关注的记录" : "没有匹配记录",
                                   systemImage: quiet ? "checkmark.circle" : "magnifyingglass")
        } else {
            List(rows.indices, id: \.self) { index in
                let row = rows[index]
                DisclosureGroup {
                    Text(row.detail).font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                    if let label = row.label, let choices = row.actions {
                        HStack {
                            ForEach(choices, id: \.action) { choice in
                                Button(choice.action.title + "…") { select(row.title, label, choice) }
                                    .buttonStyle(.bordered).disabled(applying)
                            }
                            Text("停用和恢复下次登录生效，当前会话不变").font(.caption).foregroundStyle(.secondary)
                        }.padding(.bottom, 6)
                    }
                } label: {
                    summary(row)
                }
                .id([row.group, row.title, row.label ?? "", row.detail])
            }.listStyle(.plain).id(group)
        }
    }

    private func summary(_ row: Operations.Row) -> some View {
        let purpose = row.purpose.map { $0.hasSuffix("。") ? String($0.dropLast()) : $0 }
        let subtitle = [purpose, row.schedule].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(row.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if group != row.group {
                        Text(row.group).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if !subtitle.isEmpty {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if let result = row.result, !result.hasSuffix("待核实") {
                    Text(result).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.state).font(.callout.weight(.medium))
                .foregroundStyle(row.needsAttention ? Color.orange : row.state == "运行中" ? Color.green : Color.secondary)
                .multilineTextAlignment(.trailing).frame(maxWidth: 134, alignment: .trailing)
        }.padding(.vertical, 5)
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
    private struct Pending {
        let title, label: String
        let choice: Operations.Choice
    }
    @State private var pending: Pending?
    @State private var applying = false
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
        if !automatic && area != .automation {
            report = nil
            group = ""
            search = ""
        }
        let source = area, file = baseline
        let result = await Task.detached(priority: .utility) { try? source.load(baseline: file, recordChanges: source == .automation) }.value
        guard !Task.isCancelled, latestLoad == request else { return }
        if area == .automation, let result, !group.isEmpty,
           !(result.sources + result.shortcuts).contains(where: { $0.id == group }) {
            group = ""
        }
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

    private func apply(_ request: Pending) {
        guard area == .automation, !applying else { return }
        applying = true
        let choice = request.choice
        busy = true
        Task {
            let reply = await Task.detached(priority: .utility) {
                OperationArea.automation.run([choice.action.rawValue, request.label, choice.token])
            }.value
            await refresh(automatic: true)
            applying = false
            let message = reply?.status == 0 ? request.title + " · " + choice.detail : "无法确认操作成功，请重新核对入口、正本和保留区。"
            notice = message + (notice.isEmpty ? "" : " · " + notice)
        }
    }

    private var commands: some View {
        HStack {
            if area == .automation {
                Text(group.isEmpty ? "全部记录" : group).font(.title2.bold())
                if let report {
                    let count = report.visible(group: group, search: search, differences: false).count
                    if group != Operations.history {
                        Text("\(count) 条").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            } else {
                Text(compared.map { "对比 · " + $0 } ?? area.rawValue).font(.title2.bold()).lineLimit(1)
            }
            Spacer()
            if area == .automation {
                TextField(group == Operations.history ? "搜索变化" : "搜索名称、用途、路径或状态", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 270)
            }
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
                .keyboardShortcut("r").disabled(busy)
        }.disabled((area != .automation && busy) || applying)
    }

    private func otherRows(_ report: Operations) -> some View {
        let rows = report.visible(group: group, search: search, differences: differences)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("分组", selection: $group) {
                    Text("全部分组").tag("")
                    ForEach(Set(report.rows.map(\.group)).sorted(), id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width: 185)
                if compared != nil { Toggle("隐藏一致项", isOn: $differences) }
                Text("\(rows.count) / \(report.rows.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                TextField("搜索名称、路径或状态", text: $search).textFieldStyle(.roundedBorder).frame(width: 290)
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
                        }
                    }.padding(.vertical, 6)
                }.listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            commands
            if area != .automation { Text(area.hint).foregroundStyle(.secondary) }
            if !notice.isEmpty { Text(notice).fontWeight(.medium).textSelection(.enabled) }
            if let report {
                if !report.warnings.isEmpty {
                    ScrollView { Text(report.warnings.joined(separator: " · ")).foregroundStyle(.orange) }
                        .frame(maxHeight: 48)
                }
                if area == .automation {
                    AutomationBrowser(report: report, group: $group, search: $search, applying: busy || applying) {
                        pending = Pending(title: $0, label: $1, choice: $2)
                    }
                    Text(area.hint).font(.caption).foregroundStyle(.secondary)
                } else {
                    otherRows(report)
                }
            }
            Spacer(minLength: 0)
        }.task(id: area == .automation && phase != .active ? -1 : revision) {
            guard area != .automation || phase == .active else { return }
            if !applying { await refresh(automatic: area == .automation && report != nil) }
            guard area == .automation else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                if !applying && pending == nil { await refresh(automatic: true) }
            }
        }
        .alert("确认修改启动入口？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { row in
            Button("确认", role: .destructive) { apply(row) }
            Button("取消", role: .cancel) {}
        } message: { row in Text(row.choice.action.title + "「" + row.title + "」\n" + row.label + "\n" + row.choice.detail) }
    }
}
