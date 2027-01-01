import SwiftUI

enum Page: String, CaseIterable {
    case live = "脚本与解释器", personal = "我的自动化", batch = "此前暂停", other = "其他启动项"
    case manual = "手动工具", all = "全部可见进程"
}

@MainActor final class Model: ObservableObject {
    @Published var disk = DiskStatus(title: "检测中", detail: "正在核实系统服务")
    @Published var overview: Overview?
    @Published var processes = Processes()
    @Published var updated = Date()
    @Published var page = Page.live
    @Published var query = ""
    @Published var filter: JobState?
    @Published var loading = false

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let resources = disk.displayed(at: Date()).reading
        let result = await Task.detached(priority: .utility) {
            (Overview.sample(resources: resources), Processes.sample())
        }.value
        overview = result.0
        processes = result.1
        updated = Date()
    }
}

struct OverviewPage: View {
    @ObservedObject var model: Model

    private func jobs(_ s: Overview, _ tab: Page) -> [Job] {
        switch tab {
        case .personal: s.personal
        case .batch: s.jobs.filter { $0.note?.pausedBatch == true }
        case .other: s.jobs.filter { $0.note == nil }
        case .manual: s.jobs.filter { $0.activity == .manual }
        default: []
        }
    }

    private func count(_ s: Overview, _ tab: Page) -> Int {
        switch tab {
        case .live: model.processes.rows.filter(\.interpreter).count
        case .all: model.processes.rows.count
        default: jobs(s, tab).count
        }
    }

    var body: some View {
        if let s = model.overview {
            DiskPanel(snapshot: s, status: model.disk)
            if !s.warnings.isEmpty { Text(Set(s.warnings).sorted().joined(separator: " · ")).foregroundStyle(.orange) }
            Picker("", selection: $model.page) {
                ForEach(Page.allCases, id: \.self) { tab in
                    Text("\(tab.rawValue)  \(count(s, tab))").tag(tab)
                }
            }.labelsHidden().pickerStyle(.segmented).onChange(of: model.page) {
                model.query = ""; model.filter = nil
            }
            if model.page == .live || model.page == .all { liveView(s) }
            else { jobView(jobs(s, model.page)) }
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let status = model.disk.displayed(at: context.date)
                Label("磁盘空间保护 · " + status.title + " · " + status.detail, systemImage: "shield")
                    .font(.headline)
            }
            ProgressView("正在读取本机状态").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func liveView(_ s: Overview) -> some View {
        let names = Dictionary(uniqueKeysWithValues: model.processes.rows.map { ($0.id, $0.name) })
        let rows = model.processes.rows.filter {
            (model.page == .all || $0.interpreter) && matches([$0.name, $0.script ?? "", String($0.id), names[$0.parent] ?? "", s.hint($0)])
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("当前快照 · \(rows.count) 个进程 · \(rows.filter { $0.script != nil }.count) 个有脚本文件名").font(.headline)
                Spacer()
                TextField("搜索进程、脚本或 PID", text: $model.query).frame(width: 220)
            }
            Table(rows) {
                TableColumn("进程") { p in Text(p.name) }.width(min: 130, ideal: 190)
                TableColumn("脚本文件") { p in
                    Text(p.script ?? (p.interpreter ? "未确认 · 可能为空闲解释器" : "—"))
                        .foregroundStyle(p.script == nil ? Color.secondary : .primary)
                }
                TableColumn("用途提示（按文件名匹配）") { p in
                    Text(s.hint(p)).lineLimit(2).help(s.hint(p))
                }
                TableColumn("PID") { p in Text(String(p.id)) }.width(75)
                TableColumn("父进程") { p in Text(names[p.parent] ?? "未知") }
            }
            Text("前台每 10 秒刷新 · \(model.processes.hidden) 个进程不可读或已退出" + (model.processes.partial ? " · 进程清单不完整" : ""))
                .foregroundStyle(.secondary)
            Text("按常见解释器识别，可能漏掉短时任务或应用内脚本。自动化页另列常驻服务、定时任务和用途。").font(.caption)
        }
    }

    private func matches(_ values: [String]) -> Bool {
        model.query.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(model.query) }
    }

    private func jobView(_ jobs: [Job]) -> some View {
        let rows = jobs.filter { (model.filter == nil || $0.activity == model.filter) && matches([$0.name, $0.purpose, $0.group, $0.id, $0.agent?.label ?? ""]) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("全部 \(jobs.count)") { model.filter = nil }.disabled(model.filter == nil)
                ForEach(JobState.allCases, id: \.self) { value in
                    let n = jobs.filter { $0.activity == value }.count
                    if n > 0 {
                        Button("\(value.rawValue) \(n)") { model.filter = value }.disabled(model.filter == value)
                    }
                }
                Spacer()
                TextField("搜索名称、用途或标签", text: $model.query).frame(width: 190)
            }.controlSize(.small)
            List(rows) { job in
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(job.name).font(.headline).textSelection(.enabled)
                        Text(job.group).font(.caption).foregroundStyle(.secondary)
                    }.frame(width: 175, alignment: .leading)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(job.purpose)
                        Text(job.detail).foregroundStyle(.secondary)
                        if let agent = job.agent { Text(job.note == nil ? job.id : agent.label).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    Spacer()
                    Text(job.activity.rawValue).fontWeight(.medium)
                        .foregroundStyle(job.activity == .running ? Color.green : job.activity == .waiting ? .blue : .secondary)
                }.padding(.vertical, 6)
            }.listStyle(.inset)
            Text("只读 · 用户与共享启动项及本机登记记录。上次退出 0 不能证明业务成功。").font(.caption).foregroundStyle(.secondary)
        }
    }
}
