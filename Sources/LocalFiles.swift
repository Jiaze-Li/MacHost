import SwiftUI

struct FileScanError: Codable, Equatable {
    let time: Double
    let reason: String
}

enum FileScan {
    static func run(reset: Bool, store: LocalStore = LocalStore(), timeout: Double = 1800) -> Bool {
        var timedOut = false
        let reply = SystemTool.run(["/usr/bin/nice", "-n", "10", "/usr/bin/python3", "-I", "-B",
                                    "-c", FileScript.code, reset ? "reset" : "scan"],
                                   timeout: timeout, onTimeout: { timedOut = true })
        if reply?.status == 0 {
            store.recordScanError(nil)
            return true
        }
        let reason: String
        if timedOut {
            reason = "统计超时（超过 \(Int(timeout / 60)) 分钟），当前仍显示上次结果"
        } else {
            reason = "统计未完成（退出码 \(reply?.status ?? -1)），请核对文件约定和目录访问权限"
        }
        store.recordScanError(reason)
        return false
    }
}

struct FileReport: Decodable {
    let time, start: Double
    let count, threshold, skipped: Int
    let issues, growth: [String]
    // Keep existing statistics readable without resetting the user's baseline.
    var locationHints: [String] {
        issues.map { item in
            let fields = item.components(separatedBy: "  →  ")
            guard fields.count == 2 else { return item }
            let path = fields[0]
            if path.hasPrefix("~/Library/LaunchAgents/") { return "启动项 · 核实安装来源  " + path }
            if path.hasPrefix("~/.local/bin/") || path.hasPrefix("~/bin/") { return "命令 · 核实正本及调用方  " + path }
            if path.hasPrefix("~/.") { return "配置 · 核实本机入口  " + path }
            if path.hasSuffix(" 项") && path.contains(" 下 ") { return "整组核实 · 保留相对路径  " + path }
            if fields[1].hasSuffix("/scripts") { return "源码线索 · 核实归属  " + path }
            return "核实位置 · " + item
        }
    }
    let free, best, unattributed: Int64?

    var spaceSummary: String? {
        guard let free, let best, best >= 0, free >= 0 else { return nil }
        func gb(_ value: Int64) -> String { String(format: "%.2f GB", Double(value) / 1e9) }
        guard let unattributed else {
            return "统计时可用 \(gb(free))    读取范围与起点不同，暂不计算未归因空间"
        }
        guard best >= free else { return nil }
        return "最佳可用 \(gb(best))    统计时可用 \(gb(free))    多占用 \(gb(best - free))    未归因 \(gb(unattributed))"
    }
}

struct TidyRun: Decodable {
    let time: Double
    let applied: Bool
    let removed, errors: [String]
    let kept: [String]?
    let freed: Int64
}

struct LocalStore {
    var root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
    var tidy: URL { root.appending(path: "workspace-tidy") }
    static let rules = [
        ("sessions", "临时会话 · 48 小时"), ("merged", "已合并工作树 · 24 小时"),
        ("pushed", "已推送且无 PR · 7 天"), ("tests", "SpinLab 测试残留 · 24 小时"),
        ("checkouts", "闲置验证检出 · 24 小时"), ("tempBackups", "临时目录备份 · 7 天"),
        ("backups", "AI 记录的备份 · 7 天"), ("retention", "到期留底 · 30 天"),
        ("archive", "归档 AI 产出 · 30 天")
    ]

    func read(_ path: URL, limit: Int, tail: Bool = false) throws -> Data {
        try SafeFile.read(path, limit: limit, tail: tail)
    }

    func report() throws -> FileReport {
        try JSONDecoder().decode(FileReport.self, from: read(root.appending(path: "MacHost/files.json"), limit: 2 << 20))
    }

    var scanErrorURL: URL { root.appending(path: "MacHost/files-error.json") }

    func scanError() -> FileScanError? {
        guard let data = try? read(scanErrorURL, limit: 16384) else { return nil }
        return try? JSONDecoder().decode(FileScanError.self, from: data)
    }

    func recordScanError(_ reason: String?, at time: Double = Date().timeIntervalSince1970) {
        guard let reason else {
            try? FileManager.default.removeItem(at: scanErrorURL)
            return
        }
        let dir = scanErrorURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(FileScanError(time: time, reason: reason)) {
            try? data.write(to: scanErrorURL, options: .atomic)
        }
    }

    func history() throws -> [TidyRun] {
        let data = try read(tidy.appending(path: "log.jsonl"), limit: 2 << 20, tail: true)
        return try data.split(separator: 10).suffix(30).reversed().map {
            try JSONDecoder().decode(TidyRun.self, from: $0)
        }
    }

    var settings: URL { tidy.appending(path: "rules.json") }

    func switches() throws -> [String: Bool] {
        let data: Data
        do { data = try read(settings, limit: 16384) }
        catch POSIXError.ENOENT { return [:] }
        let values = try JSONDecoder().decode([String: Bool].self, from: data)
        guard Set(values.keys).isSubset(of: Self.rules.map(\.0)),
              data.filter({ $0 == 58 }).count == values.count else { throw POSIXError(.EINVAL) }
        return values
    }

    func set(_ key: String, _ enabled: Bool) throws -> [String: Bool] {
        guard Self.rules.contains(where: { $0.0 == key }) else { throw POSIXError(.EINVAL) }
        var values = try switches()
        values[key] = enabled
        try JSONEncoder().encode(values).write(to: settings, options: .atomic)
        return values
    }
}

struct LocalFilesPage: View {
    @Binding var tab: StorageTab
    private let store = LocalStore()
    @State private var report: FileReport?
    @State private var history: [TidyRun] = []
    @State private var index = 0
    @State private var rules: [String: Bool]?
    @State private var enabled = false
    @State private var scanning = false
    @State private var failure = false
    @State private var scanError: FileScanError?
    @State private var confirm = false
    @State private var expanded = false
    var active: Bool = true

    init(tab: Binding<StorageTab> = .constant(.overview), active: Bool = true) {
        _tab = tab
        self.active = active
    }

    private func stamp(_ time: Double) -> String {
        Date(timeIntervalSince1970: time).formatted(.dateTime.month().day().hour().minute())
    }

    private var activeScanError: FileScanError? {
        guard let scanError, scanError.time > (report?.time ?? 0) else { return nil }
        return scanError
    }

    private func reload() {
        report = try? store.report()
        scanError = store.scanError()
        rules = try? store.switches()
        enabled = FileManager.default.fileExists(atPath: store.tidy.appending(path: "enabled").path)
        let records = (try? store.history()) ?? []
        if history.first?.time != records.first?.time || index >= records.count { index = 0 }
        history = records
    }

    private func scan(reset: Bool) {
        scanning = true
        failure = false
        Task {
            let success = await Task.detached(priority: .background) { FileScan.run(reset: reset) }.value
            failure = !success
            scanning = false
            reload()
        }
    }

    @ViewBuilder private func findings(_ rows: [String], _ empty: String) -> some View {
        if rows.isEmpty {
            Label(empty, systemImage: "checkmark.circle.fill")
                .foregroundStyle(Tone.healthy.foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows.indices.prefix(5), id: \.self) {
                    Text(rows[$0])
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if rows.count > 5 {
                    DisclosureGroup("另有 \(rows.count - 5) 项") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(rows.indices.dropFirst(5), id: \.self) {
                                Text(rows[$0])
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.top, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var scanHeader: some View {
        SurfaceCard(padding: 12) {
            HStack {
                if let r = report {
                    Text("统计于 \(stamp(r.time))   ·   \(r.count) 个文件").foregroundStyle(.secondary)
                    if r.skipped > 0 { StatusPill(text: "\(r.skipped) 处未能读取", tone: .caution) }
                    if Date().timeIntervalSince1970 - r.time > 90000 {
                        StatusPill(text: "统计已过期", tone: .caution)
                    }
                } else {
                    StatusPill(text: "暂无可用统计", tone: .caution)
                }
                Spacer()
                if scanning { ProgressView().controlSize(.small) }
                Button(scanning ? "统计中…" : "重新统计") { scan(reset: false) }.disabled(scanning)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("空间与文件", selection: $tab) {
                    ForEach(StorageTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                switch tab {
                case .overview:
                    Text("每天 11:15 自动统计").font(.caption).foregroundStyle(.secondary)
                case .development:
                    Text("本地快照 · 不执行清理").font(.caption).foregroundStyle(.secondary)
                case .tidy:
                    Text("每天 10:30 · " + (enabled ? "自动清理开启" : "仅预览")).font(.caption).foregroundStyle(.secondary)
                }
            }

            if tab == .development {
                OperationsList(area: .development, active: active)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if tab == .overview {
                            scanHeader
                            if let err = activeScanError {
                                Label("\(stamp(err.time)) 统计失败：\(err.reason)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.callout)
                                    .foregroundStyle(Tone.caution.foreground)
                            } else if failure {
                                Text("统计未完成，请核对文件约定和目录访问权限。").foregroundStyle(Tone.caution.foreground)
                            }
                        }
                        switch tab {
                        case .overview:
                            SurfaceCard {
                                HStack {
                                    Label("最近多了什么", systemImage: "chart.line.uptrend.xyaxis").font(.headline)
                                    if let r = report {
                                        let isBaseline = r.start == r.time
                                        StatusPill(
                                            text: isBaseline ? "基线起点 · 尚无对比" : (r.growth.isEmpty ? "无明显增长" : "\(r.growth.count) 组"),
                                            tone: isBaseline ? .neutral : (r.growth.isEmpty ? .healthy : .caution)
                                        )
                                    }
                                    Spacer()
                                    if let r = report {
                                        Text("起点 \(stamp(r.start))").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Button("设为新起点") { confirm = true }.disabled(scanning)
                                }
                                if let r = report {
                                    if let summary = r.spaceSummary {
                                        Text(summary).monospacedDigit()
                                        Text("未归因 = 卷可用空间减少量 − 扫描范围内的净增长，可为负。下方按新增占用列出前 100 项。")
                                            .font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Text("下次统计将建立空间基线").foregroundStyle(.secondary)
                                    }
                                    Text("基线保存在本机 Application Support，不会随重装丢失；可用空间创新高或恢复完整读取时自动更新。")
                                        .font(.caption).foregroundStyle(.secondary)
                                    DisclosureGroup("统计范围与排除项") {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("只统计主目录内同卷的本地普通文件，按分配块估算。跳过云盘和占位文件、钥匙串、邮件、信息、废纸篓、.ssh、.gnupg、.aws、LaunchServices 模板和 MacHost 状态目录。不跟随符号链接。")
                                            Text("未能读取只统计尝试读取时跳过的位置。主目录外的文件、快照和共享块也会影响卷可用空间。")
                                        }
                                        .padding(.top, 4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    findings(r.growth, "没有明显增长")
                                } else {
                                    Text("等待统计").foregroundStyle(.secondary)
                                }
                            }
                            SurfaceCard {
                                HStack {
                                    Label("位置与来源待核实", systemImage: "folder.badge.questionmark").font(.headline)
                                    if let r = report {
                                        StatusPill(
                                            text: r.locationHints.isEmpty ? "符合约定" : "\(r.locationHints.count) 项",
                                            tone: r.locationHints.isEmpty ? .healthy : .caution
                                        )
                                    }
                                    Spacer()
                                }
                                if let r = report { findings(r.locationHints, "已检查的位置符合约定") }
                                else { Text("等待统计").foregroundStyle(.secondary) }
                            }
                        case .tidy:
                            SurfaceCard {
                                HStack {
                                    Label("workspace-tidy 整理记录", systemImage: "sparkles").font(.headline)
                                    StatusPill(text: enabled ? "自动清理开启" : "仅预览", tone: enabled ? .healthy : .neutral)
                                    Spacer()
                                    if !history.isEmpty {
                                        Picker("记录", selection: $index) {
                                            ForEach(history.indices, id: \.self) { i in Text(stamp(history[i].time)).tag(i) }
                                        }.labelsHidden().fixedSize()
                                    }
                                }
                                if let latest = history.first, history.indices.contains(index) {
                                    if Date().timeIntervalSince1970 - latest.time > 90000 {
                                        Label("最近一天没有运行记录", systemImage: "clock.badge.exclamationmark").foregroundStyle(Tone.caution.foreground)
                                    }
                                    let run = history[index]
                                    let changes = run.removed + (run.kept ?? [])
                                    HStack {
                                        Text(run.applied ? "清理及归档 \(changes.count) 项记录" : "预览 · 未执行")
                                        if run.applied { Text(ByteCountFormatter.string(fromByteCount: run.freed, countStyle: .file)).monospacedDigit() }
                                        if run.errors.isEmpty { StatusPill(text: "无报错", tone: .healthy) }
                                    }
                                    ForEach(run.errors.indices, id: \.self) { Text(run.errors[$0]).foregroundStyle(Tone.caution.foreground) }
                                    if !changes.isEmpty { findings(changes, "") }
                                } else {
                                    Text("暂无可读的整理记录").foregroundStyle(.secondary)
                                }
                                Divider()
                                if let rules {
                                    DisclosureGroup("清理规则   ·   已开 \(LocalStore.rules.filter { rules[$0.0] != false }.count) / \(LocalStore.rules.count)", isExpanded: $expanded) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 12) {
                                                ForEach(LocalStore.rules, id: \.0) { key, title in
                                                    Toggle(title, isOn: Binding(get: { rules[key] ?? true }, set: { value in
                                                        self.rules = try? store.set(key, value)
                                                    })).toggleStyle(.switch).controlSize(.small).frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                            }.padding(.vertical, 8)
                                            Text("更改从下次整理起生效").font(.caption).foregroundStyle(.secondary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    Text("规则设置无法读取或保存，请检查后重新打开。").foregroundStyle(Tone.caution.foreground)
                                }
                            }
                        case .development:
                            EmptyView()
                        }
                    }
                    .padding(2)
                }
            }
        }
        .task(id: active) {
            guard active else { return }
            while !Task.isCancelled {
                reload()
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
        }
        .alert("重新统计并替换起点？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("设为新起点") { scan(reset: true) }
        } message: { Text("将从本次可用空间重新计算最佳值。仅保留上一版起点备份。") }
    }
}
