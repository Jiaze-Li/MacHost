import SwiftUI

struct HomeSummary {
    let report: FileReport?
    let last: TidyRun?
    init(store: LocalStore = LocalStore()) {
        report = try? store.report()
        last = try? store.history().first
    }
    var locations: String { report.map { "\($0.issues.count) 组" } ?? "待核实" }
    var growth: String { report.map { $0.start == $0.time ? "刚建立基线" : "\($0.growth.count) 组" } ?? "待核实" }
    var tidy: String {
        guard let last else { return "待核实" }
        return (last.applied ? "已执行" : "仅预览") + (last.errors.isEmpty ? "" : " · 有错误")
    }
}

extension ResourceModel {
    var conflictSummary: String {
        guard !recovering, let report else { return "待核实" }
        return "\(Set(report.skills.filter(\.conflict).map(\.name)).count) 组"
    }
}

struct HomeDetails: View {
    @ObservedObject var files: FileProtectionModel
    @ObservedObject var resources: ResourceModel
    let summary: HomeSummary?
    let jobs: [Job]?
    let showJobs: () -> Void

    var undocumented: String {
        jobs.map { "\($0.filter { $0.note == nil }.count) 条" } ?? "待核实"
    }

    func open(_ section: FileProtectionModel.Section) {
        if section == .overview { showJobs() }
        if section == .resources {
            resources.query = ""
            resources.filter = .issues
        }
        files.section = section
    }

    private func row(_ title: String, _ icon: String, _ value: String,
                     _ destination: FileProtectionModel.Section) -> some View {
        Button { open(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 20)
                Text(title)
                Spacer()
                Text(value).fontWeight(.medium).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }.padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func stamp(_ time: Double) -> String {
        Date(timeIntervalSince1970: time).formatted(.dateTime.month().day().hour().minute())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { open(.files) } label: {
                HStack(spacing: 10) {
                    Image(systemName: files.locked ? "lock.fill" : "lock.open")
                        .foregroundStyle(files.locked ? Color.green : .orange)
                    Text(files.title).font(.headline)
                    if !files.folders.isEmpty {
                        Text("已锁 \(files.folders.reduce(0) { $0 + $1.report.locked }) 项").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let date = files.checkedAt {
                        Text(date, style: .time).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.padding(14).background(.background, in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain)
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("核对清单").font(.title3.bold())
                    row("文件位置提示", "folder", summary?.locations ?? "读取中", .local)
                    Divider()
                    row("技能同名冲突", "square.stack", resources.loading ? "核对中" : resources.conflictSummary, .resources)
                    if !resources.warning.isEmpty { Text(resources.warning).font(.caption).foregroundStyle(.orange) }
                    Divider()
                    row("未登记用途", "terminal", undocumented, .overview)
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 8) {
                    Text("最近记录").font(.title3.bold())
                    row("文件增长", "chart.line.uptrend.xyaxis", summary?.growth ?? "读取中", .local)
                    if let report = summary?.report {
                        Text("\(stamp(report.time)) · 统计 \(report.count) 个文件").foregroundStyle(.secondary)
                        if Date().timeIntervalSince1970 - report.time > 90000 { Text("统计已过期").foregroundStyle(.orange) }
                        if report.skipped > 0 { Text("\(report.skipped) 处未能读取").foregroundStyle(.orange) }
                    }
                    Divider()
                    row("上次整理", "sparkles", summary?.tidy ?? "读取中", .local)
                    if let last = summary?.last {
                        Text(stamp(last.time)).foregroundStyle(.secondary)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}
