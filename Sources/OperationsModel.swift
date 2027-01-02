import Foundation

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
            ["脚本缺失", "解释器失效", "上次失败", "链接断开", "无执行权限"].contains { state.contains($0) }
        }

        var disabled: Bool { state == "已停用" || state.hasPrefix("已停用 · ") }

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
    static let own = "后台任务"
    static let thirdParty = "第三方软件"

    var shortcuts: [Category] {
        [.init(id: Self.own, name: Self.own, icon: "power", count: rows.filter { $0.group == Self.own }.count),
         .init(id: "需要关注", name: "需要关注", icon: "exclamationmark.triangle", count: rows.filter(\.needsAttention).count),
         .init(id: "已停用", name: "已停用", icon: "pause.circle", count: rows.filter(\.disabled).count),
         .init(id: Self.thirdParty, name: Self.thirdParty, icon: "shippingbox", count: rows.filter { $0.group == Self.thirdParty }.count),
         .init(id: Self.history, name: Self.history, icon: "clock.arrow.circlepath", count: changes?.count)]
    }

    var sources: [Category] {
        let order = ["AI Hooks", "个人命令", "手动工具", "脚本正本"]
        let icons = ["AI Hooks": "bolt", "个人命令": "terminal", "手动工具": "wrench", "脚本正本": "doc.text"]
        let grouped = Dictionary(grouping: rows.filter { $0.group != Self.own && $0.group != Self.thirdParty }, by: \.group)
        return (order + Set(grouped.keys).subtracting(order).sorted()).compactMap { key in
            guard let items = grouped[key] else { return nil }
            return Category(id: key, name: key, icon: icons[key] ?? "folder", count: items.count)
        }
    }

    func visible(group: String, search: String, differences: Bool) -> [Row] {
        let matched = rows.filter { row in
            let selected = group.isEmpty || row.group == group ||
                (group == "需要关注" && row.needsAttention) || (group == "已停用" && row.disabled)
            return selected && (!differences || row.state != "一致") && row.matches(search)
        }
        // Failures first; the original order is otherwise kept.
        return matched.filter(\.needsAttention) + matched.filter { !$0.needsAttention }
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
            let data = try SafeFile.read(baseline, limit: 4 << 20)
            return try result.compare(JSONDecoder().decode(Operations.self, from: data))
        }
        return result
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
