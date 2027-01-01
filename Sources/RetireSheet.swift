import SwiftUI

struct RetirePlan: Decodable {
    struct Item: Decodable, Hashable {
        let path: String
        let action, reason, text, target, skill: String?
        let auto: Bool?
    }
    struct Marker: Decodable { let marker: String; let files: [String] }
    struct Plugin: Decodable { let plugin: String?; let path: String }
    struct Records: Decodable { let logs, copies, documents: Int }
    let name: String
    let listed, confirmed: Bool
    let bodies, references, unclear: [Item]
    let markers: [Marker]
    let plugins: [Plugin]
    let needed_by, unreadable: [String]
    let records: Records?
    let state: String?
    let notes, new, supplied: [String]?
    var clean: Bool { listed && bodies.isEmpty && references.isEmpty && plugins.isEmpty }
    var summary: String {
        guard clean else { return "本体 \(bodies.count + plugins.count) · 引用 \(references.count)" }
        return unreadable.isEmpty ? "已退役" : "能查到的都是 0，有 \(unreadable.count) 处没查到"
    }
}

@MainActor final class RetireModel: ObservableObject {
    let name: String
    private let policy: String?
    private let home: String?
    @Published var plan: RetirePlan?
    @Published var edits = [String: String]()
    @Published var warning = ""
    @Published var working = false
    init(name: String, policy: String? = nil, home: String? = nil) {
        (self.name, self.policy, self.home) = (name, policy, home)
    }

    /// Lines that need new wording. The same line in several copies is edited once.
    var lines: [String] {
        Array(Set((plan?.references ?? []).filter { $0.auto != true && $0.action != "held" }.compactMap(\.text))).sorted()
    }
    var ready: Bool { !working && plan != nil && lines.allSatisfy { edits[$0] != nil && edits[$0] != $0 } }

    func trace() async { await run(["--trace", name], timeout: 90) }
    func resume() async { await run(["--retire", name], timeout: 300) }

    func confirm() async {
        guard let plan, ready else { return }
        // Null for unsaved work means that no wording was given. When it can be changed later,
        // the script answers "changed" and the line appears here to be filled in.
        let references = plan.references.map { item -> [String: Any] in
            let edit = item.auto == true ? nil : edits[item.text ?? ""]
            return ["path": item.path, "text": item.text ?? "", "new": edit as Any? ?? NSNull()]
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "machost-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try JSONSerialization.data(withJSONObject: ["bodies": plan.bodies.map(\.path), "references": references])
                .write(to: file)
        } catch {
            warning = "无法保存确认内容"
            return
        }
        await run(["--retire", name, "--confirm", file.path], timeout: 300)
    }

    private func run(_ arguments: [String], timeout: Double) async {
        guard !working else { return }
        working = true
        defer { working = false }
        let reply = await Task.detached(priority: .userInitiated) { [policy, home] in
            SkillCatalog.run(policy: policy, home: home, arguments, timeout: timeout)
        }.value
        if let reply, let next = try? JSONDecoder().decode(RetirePlan.self, from: reply.data) {
            plan = next
            warning = next.state == "changed" ? "确认之后又出现了新的内容，请重新查看并确认。" : ""
        } else {
            struct Failure: Decodable { let errors: [String] }
            let reason = reply.flatMap { try? JSONDecoder().decode(Failure.self, from: $0.data) }?.errors.first
            warning = "没有完成：" + (reason ?? "超时或无法运行，请重新查看")
        }
    }
}

struct RetireSheet: View {
    @ObservedObject var model: RetireModel
    let close: () -> Void

    private static let actions = ["pr": "开 PR", "commit": "在该分支提交", "move": "移到恢复文件夹", "unlink": "删除链接",
                                  "edit": "直接修改", "held": "不动"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("退役 " + model.name).font(.title2.bold())
                Spacer()
                if model.working { ProgressView().controlSize(.small) }
                if let plan = model.plan {
                    Text(plan.summary).foregroundStyle(plan.clean && plan.unreadable.isEmpty ? .green : .orange).monospacedDigit()
                }
            }
            if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.red) }
            ScrollView {
                if let plan = model.plan {
                    VStack(alignment: .leading, spacing: 12) { details(plan) }.frame(maxWidth: .infinity, alignment: .leading)
                } else if model.working {
                    Text("正在查找本体、引用和记录，约需半分钟。").foregroundStyle(.secondary)
                }
            }
            Text("先改引用，引用为 0 后才删本体，最后再查一遍。删掉的内容留在“资源库/Application Support/MacHost/retired”。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("重新查找") { Task { await model.trace() } }.disabled(model.working)
                Spacer()
                Button("关闭", action: close)
                if let plan = model.plan, plan.confirmed, !plan.clean, plan.state != "changed" {
                    Button("继续") { Task { await model.resume() } }.disabled(model.working)
                }
                Button("确认退役") { Task { await model.confirm() } }.buttonStyle(.borderedProminent).disabled(!model.ready)
            }
        }.padding(18).frame(width: 780, height: 600).task { if model.plan == nil { await model.trace() } }
    }

    @ViewBuilder private func details(_ plan: RetirePlan) -> some View {
        if let notes = plan.notes, !notes.isEmpty { section("进行中", notes) }
        if let new = plan.new, !new.isEmpty { section("新出现", new) }
        if !plan.needed_by.isEmpty {
            Text("这些技能会调用它：" + plan.needed_by.joined(separator: "、")).foregroundStyle(.orange)
        }
        items("本体", plan.bodies)
        items("引用", plan.references)
        if !model.lines.isEmpty {
            Text("改写引用（清空表示删掉整行）").font(.headline)
            ForEach(model.lines, id: \.self) { line in
                HStack(alignment: .top) {
                    TextField("删掉整行", text: Binding(get: { model.edits[line] ?? line }, set: { model.edits[line] = $0 }),
                              axis: .vertical).textFieldStyle(.roundedBorder)
                    Button("删掉整行") { model.edits[line] = "" }
                }
            }
        }
        if !plan.markers.isEmpty {
            section("仍在工作的同名标记，不会删", plan.markers.map { "\($0.marker) · \($0.files.count) 个文件" })
        }
        if !plan.plugins.isEmpty {
            section("插件自带，请按整个插件管理", plan.plugins.map { ($0.plugin ?? "") + "   " + $0.path })
        }
        if let supplied = plan.supplied, !supplied.isEmpty { section("插件文件里提到它，改了也会被更新覆盖，不影响退役", supplied) }
        if !plan.unclear.isEmpty {
            DisclosureGroup("只是同一个词，没有算作引用 · \(plan.unclear.count)") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.unclear, id: \.self) {
                        Text($0.path + "\n" + ($0.text ?? ""))
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if let records = plan.records {
            Text("记录：对话和日志 \(records.logs) · 备份和临时检出 \(records.copies) · 仓库文档 \(records.documents)（不影响退役）")
                .foregroundStyle(.secondary)
        }
        if !plan.unreadable.isEmpty { section("没有查到的位置", plan.unreadable) }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            ForEach(lines, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
        }
    }

    private func items(_ title: String, _ rows: [RetirePlan.Item]) -> some View {
        section("\(title) \(rows.count)", rows.map {
            let reason = ($0.reason ?? "").isEmpty ? "" : "（" + $0.reason! + "）"
            return (Self.actions[$0.action ?? ""] ?? "") + reason + "   " + $0.path
        })
    }
}
