import Charts
import SwiftUI

struct HomeSummary {
    let report: FileReport?
    let last: TidyRun?
    let scanError: FileScanError?
    init(store: LocalStore = LocalStore()) {
        report = try? store.report()
        last = try? store.history().first
        scanError = store.scanError()
    }
    var activeScanError: FileScanError? {
        guard let scanError, scanError.time > (report?.time ?? 0) else { return nil }
        return scanError
    }
    var locations: String { report.map { "\($0.issues.count) 组" } ?? "待核实" }
    var growth: String { report.map { $0.start == $0.time ? "基线起点" : "\($0.growth.count) 组" } ?? "待核实" }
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

struct HomePage: View {
    @ObservedObject var nav: AppNavigation
    @ObservedObject var files: FileProtectionModel
    @ObservedObject var resources: ResourceModel
    @ObservedObject var model: Model
    let summary: HomeSummary?

    private var conflictCount: Int {
        guard !resources.recovering, let report = resources.report else { return 0 }
        return Set(report.skills.filter(\.conflict).map(\.name)).count
    }
    private var locationCount: Int { summary?.report?.issues.count ?? 0 }
    private var undocumentedCount: Int { model.overview?.jobs.filter { $0.note == nil }.count ?? 0 }
    private var tidyErrors: Int { summary?.last?.errors.count ?? 0 }

    private var attentionItems: [(title: String, value: String, icon: String, action: () -> Void)] {
        var items: [(String, String, String, () -> Void)] = []
        if !files.locked && files.checkedAt != nil {
            items.append(("归档锁未全部锁好", files.title, "lock.open", { nav.section = .protection }))
        }
        if conflictCount > 0 {
            items.append(("技能同名冲突", "\(conflictCount) 组", "sparkles.rectangle.stack", {
                resources.query = ""
                resources.clientFilter = .all
                resources.filter = .issues
                nav.section = .skills
            }))
        }
        if locationCount > 0 {
            items.append(("文件位置待核实", "\(locationCount) 组", "folder", {
                nav.storageTab = .overview
                nav.section = .storage
            }))
        }
        if let failed = model.failedJobs, !failed.isEmpty {
            items.append(("后台任务失败", failed.joined(separator: "、"), "exclamationmark.triangle", {
                nav.automationTab = .inventory
                nav.section = .automation
            }))
        }
        if undocumentedCount > 0 {
            items.append(("未登记用途的启动项", "\(undocumentedCount) 条", "bolt.horizontal", {
                nav.automationTab = .inventory
                nav.section = .automation
            }))
        }
        if tidyErrors > 0 {
            items.append(("上次自动整理有错误", "\(tidyErrors) 项", "exclamationmark.triangle", {
                nav.storageTab = .tidy
                nav.section = .storage
            }))
        }
        if summary?.activeScanError != nil {
            items.append(("文件增长统计失败", "点击查看", "exclamationmark.triangle", {
                nav.storageTab = .overview
                nav.section = .storage
            }))
        }
        return items
    }

    private func stamp(_ time: Double) -> String {
        Date(timeIntervalSince1970: time).formatted(.dateTime.month().day().hour().minute())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Compact Guardian summary -> jumps to 安全护栏
                Button { nav.section = .protection } label: {
                    SurfaceCard {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let disk = model.disk.displayed(at: context.date)
                            let caution = !disk.verified || disk.caution
                            HStack(spacing: 24) {
                                VStack(alignment: .leading, spacing: 8) {
                                    StatusPill(
                                        text: "磁盘空间保护 · \(disk.title)",
                                        tone: caution ? .caution : .healthy
                                    )
                                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                                        Text(disk.free.map { String(format: "%.1f", Double($0) / 1e9) }
                                            ?? model.overview?.host.capacity.replacingOccurrences(of: " GB", with: "")
                                            ?? "—")
                                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                        Text("GB")
                                            .font(.headline)
                                            .foregroundStyle(.secondary)
                                        Text(disk.free == nil ? "Data 卷可用" : "保护判定可用")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(disk.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: 240, alignment: .leading)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("近 24 小时 · APFS 容器剩余空间")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let history = model.overview?.history, history.count > 1, let date = model.overview?.host.date {
                                        Chart(history) { point in
                                            LineMark(
                                                x: .value("时间", point.id),
                                                y: .value("可用", point.gb),
                                                series: .value("连续采样", point.segment)
                                            )
                                            .foregroundStyle(caution ? Tone.caution.foreground : Tone.accentTeal)
                                            .lineStyle(StrokeStyle(lineWidth: 2))
                                        }
                                        .chartXScale(domain: date.addingTimeInterval(-86400)...date)
                                        .chartYScale(domain: .automatic(includesZero: false))
                                        .chartXAxis {
                                            AxisMarks(values: .stride(by: .hour, count: 6)) {
                                                AxisValueLabel(format: .dateTime.hour().minute())
                                            }
                                        }
                                        .chartYAxis {
                                            AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
                                        }
                                        .frame(height: 62)
                                    } else {
                                        Text("有效采样不足，暂时无法绘图")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(height: 62)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)

                // Guardrail quick status strip
                HStack(spacing: 12) {
                    quickPill(
                        title: files.title,
                        detail: files.folders.isEmpty ? "查看配置" : "已锁 \(files.totalLocked) 项",
                        icon: files.locked ? "lock.fill" : "lock.open",
                        tone: files.locked ? .healthy : .caution
                    ) { nav.section = .protection }

                    let wiredCount = files.snapshot?.agentGuard.wiredClients.count ?? 0
                    quickPill(
                        title: "AI 与桌面护栏",
                        detail: wiredCount > 0 ? "Agent Guard 已接入 \(wiredCount) 端" : "查看保护详情",
                        icon: "checkmark.shield",
                        tone: wiredCount > 0 ? .healthy : .neutral
                    ) { nav.section = .protection }
                }

                // Bottom 2-column summary: 需要关注 (only non-zero) + 最近动态
                HStack(alignment: .top, spacing: 14) {
                    SurfaceCard {
                        HStack {
                            Text("需要关注").font(.headline)
                            Spacer()
                            if !attentionItems.isEmpty {
                                StatusPill(text: "\(attentionItems.count) 项", tone: .caution)
                            }
                        }
                        if attentionItems.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Tone.healthy.foreground)
                                Text("当前一切正常，无需处理")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(attentionItems.enumerated()), id: \.offset) { idx, item in
                                    Button(action: item.action) {
                                        HStack(spacing: 10) {
                                            Image(systemName: item.icon)
                                                .foregroundStyle(Tone.caution.foreground)
                                                .frame(width: 18)
                                            Text(item.title)
                                                .font(.callout)
                                            Spacer()
                                            Text(item.value)
                                                .font(.caption.weight(.medium).monospacedDigit())
                                                .foregroundStyle(Tone.caution.foreground)
                                            Image(systemName: "chevron.right")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if idx < attentionItems.count - 1 { Divider() }
                                }
                            }
                        }
                        if !resources.warning.isEmpty {
                            Text(resources.warning).font(.caption).foregroundStyle(Tone.caution.foreground)
                        }
                    }

                    SurfaceCard {
                        Text("最近动态").font(.headline)
                        VStack(spacing: 0) {
                            Button {
                                nav.storageTab = .overview
                                nav.section = .storage
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "chart.line.uptrend.xyaxis")
                                        .foregroundStyle(Tone.accentTeal)
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("文件增长统计").font(.callout)
                                        if let report = summary?.report {
                                            Text("\(stamp(report.time)) · \(report.count) 个文件")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text(summary?.growth ?? "读取中")
                                        .font(.caption.weight(.medium).monospacedDigit())
                                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                            Button {
                                nav.storageTab = .tidy
                                nav.section = .storage
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "sparkles")
                                        .foregroundStyle(Tone.accentTeal)
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("上次自动整理").font(.callout)
                                        if let last = summary?.last {
                                            Text(stamp(last.time))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text(summary?.tidy ?? "读取中")
                                        .font(.caption.weight(.medium).monospacedDigit())
                                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(2)
        }
    }

    private func quickPill(title: String, detail: String, icon: String, tone: Tone, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(tone.foreground)
                Text(title).font(.callout.weight(.medium))
                Spacer()
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
