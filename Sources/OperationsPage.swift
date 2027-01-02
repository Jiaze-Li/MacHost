import SwiftUI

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

struct OperationsList: View {
    let area: OperationArea
    var active: Bool
    @State private var report: Operations?
    @State private var search = ""
    @State private var group: String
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

    init(area: OperationArea, active: Bool = true) {
        self.area = area
        self.active = active
        _group = State(initialValue: area == .automation ? Operations.own : "")
    }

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
        if area == .automation, let result,
           !(result.sources + result.shortcuts).contains(where: { $0.id == group }) {
            group = Operations.own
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
                Text(group).font(.headline)
                if let report {
                    let count = report.visible(group: group, search: search, differences: false).count
                    if group != Operations.history {
                        Text("\(count) 条").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            } else {
                Text(compared.map { "对比 · " + $0 } ?? area.rawValue).font(.headline).lineLimit(1)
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
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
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
                            Text(row.state).foregroundStyle(["待核实", "本机未见", "有变化", "占用未知"].contains(row.state) ? Tone.caution.foreground : Color.secondary)
                        }
                    }.padding(.vertical, 6)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12))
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
        }.task(id: area == .automation && !active ? -1 : revision) {
            guard area != .automation || active else { return }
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
