import SwiftUI

@MainActor final class Model: ObservableObject {
    @Published var disk = DiskStatus(title: "检测中", detail: "正在核实系统服务")
    @Published var overview: Overview?
    @Published var processes = Processes()
    @Published var failedJobs: [String]?
    private var jobsChecked = Date.distantPast
    @Published var updated = Date()
    @Published var query = ""
    @Published var showAllProcesses = false
    @Published var loading = false

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let resources = disk.displayed(at: Date()).reading
        let checkJobs = Date().timeIntervalSince(jobsChecked) >= 60
        let result = await Task.detached(priority: .utility) {
            (Overview.sample(resources: resources), Processes.sample(), checkJobs ? JobAlerts.failing() : nil)
        }.value
        if checkJobs {
            failedJobs = result.2
            jobsChecked = Date()
        }
        overview = result.0
        processes = result.1
        updated = Date()
    }
}

struct LiveProcessesView: View {
    @ObservedObject var model: Model

    private func matches(_ values: [String]) -> Bool {
        model.query.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(model.query) }
    }

    var body: some View {
        let names = Dictionary(uniqueKeysWithValues: model.processes.rows.map { ($0.id, $0.name) })
        let rows = model.processes.rows.filter {
            (model.showAllProcesses || $0.interpreter) &&
                matches([$0.name, $0.script ?? "", String($0.id), names[$0.parent] ?? "", model.overview?.hint($0) ?? ""])
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("显示全部可见进程（\(model.processes.rows.count)）", isOn: $model.showAllProcesses)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Text("当前 \(rows.count) 个 · \(rows.filter { $0.script != nil }.count) 个已识别脚本")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                TextField("搜索进程、脚本或 PID", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
            }
            Table(rows) {
                TableColumn("进程") { p in Text(p.name) }.width(min: 130, ideal: 190)
                TableColumn("脚本文件") { p in
                    Text(p.script ?? (p.interpreter ? "未确认 · 可能为空闲解释器" : "—"))
                        .foregroundStyle(p.script == nil ? Color.secondary : .primary)
                }
                TableColumn("用途提示（按文件名匹配）") { p in
                    let hint = model.overview?.hint(p) ?? "—"
                    Text(hint).lineLimit(2).help(hint)
                }
                TableColumn("PID") { p in Text(String(p.id)).monospacedDigit() }.width(75)
                TableColumn("父进程") { p in Text(names[p.parent] ?? "未知") }
            }
            Text("\(model.processes.hidden) 个进程不可读或已退出" + (model.processes.partial ? " · 进程清单不完整" : "") + " · 仅按常见解释器识别，可能漏掉短时任务。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
