import Charts
import SwiftUI

struct LockedFolder: Identifiable {
    let path: String
    let report: Lock.Report
    var id: String { path }
}

@MainActor final class FileProtectionModel: ObservableObject {
    @Published private(set) var snapshot: ProtectionSnapshot?
    @Published private(set) var protections = [String]()
    @Published private(set) var folders = [LockedFolder]()
    @Published private(set) var checkedAt: Date?

    var locked: Bool { !folders.isEmpty && folders.allSatisfy(\.report.complete) }
    var title: String {
        checkedAt == nil ? "归档 · 检查中…" : folders.isEmpty ? "归档 · 没有安装锁" : locked ? "归档 · 已锁好" : "归档 · 未全部锁好"
    }
    var totalLocked: Int { folders.reduce(0) { $0 + $1.report.locked } }

    func refresh(list: String = Folders.installed, home: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        let result = await Task.detached(priority: .utility) {
            ((try? Folders.load(list)) ?? []).map { LockedFolder(path: $0, report: Lock.run([$0])) }
        }.value
        guard !Task.isCancelled else { return }
        let snap = await Task.detached(priority: .utility) { ProtectionSnapshot.read(home: home) }.value
        guard !Task.isCancelled else { return }
        snapshot = snap
        protections = snap.summaryLines
        folders = result
        checkedAt = Date()
    }
}

struct FileProtectionPage: View {
    @ObservedObject var model: FileProtectionModel
    var disk: DiskStatus? = nil
    var overview: Overview? = nil

    private var activeDisk: DiskStatus {
        disk ?? model.snapshot?.guardian ?? DiskStatus(title: "检测中", detail: "正在核实系统服务")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                guardianCard
                guardsCard
                archiveCard
            }
            .padding(2)
        }
    }

    private var guardianCard: some View {
        SurfaceCard {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let current = activeDisk.displayed(at: context.date)
                let caution = !current.verified || current.caution
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("系统资源护栏 (Guardian)", systemImage: "shield")
                            .font(.headline)
                        Spacer()
                        StatusPill(
                            text: "\(current.title) · \(current.detail)",
                            tone: caution ? .caution : .healthy
                        )
                    }
                    HStack(alignment: .center, spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(current.free.map { String(format: "%.1f", Double($0) / 1e9) }
                                    ?? overview?.host.capacity.replacingOccurrences(of: " GB", with: "")
                                    ?? "—")
                                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                Text("GB")
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            Text(current.free == nil ? "Data 卷可用" : "保护判定可用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 170, alignment: .leading)

                        VStack(alignment: .leading, spacing: 4) {
                            if let history = overview?.history, history.count > 1, let date = overview?.host.date {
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
                                .frame(height: 68)
                            } else {
                                Text("有效采样不足，暂时无法绘制近 24 小时曲线")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(height: 68, alignment: .center)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    HStack {
                        Text("≤ 30 GB 预警  ·  ≤ 20 GB 暂停派发  ·  ≤ 15 GB 且持续失控时请求关机")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("APFS 容器余量")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if let events = model.snapshot?.guardianEvents, !events.isEmpty {
                        DisclosureGroup("最近限制记录（\(events.count)）") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(events, id: \.self) { line in
                                    Text(line).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            .padding(.top, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var guardsCard: some View {
        let snap = model.snapshot
        return SurfaceCard {
            Text("AI 与桌面护栏").font(.headline)
            HStack(alignment: .top, spacing: 12) {
                // Agent Guard
                subCard {
                    HStack {
                        Text("Agent Guard").font(.subheadline.weight(.semibold))
                        Spacer()
                        let count = snap?.agentGuard.wiredClients.count ?? 0
                        let readable = snap?.agentGuard.scriptsReadable ?? false
                        StatusPill(
                            text: readable ? (count > 0 ? "已接入 \(count) 端" : "未发现引用") : "脚本缺失",
                            tone: readable && count > 0 ? .healthy : .caution
                        )
                    }
                    if let clients = snap?.agentGuard.wiredClients, !clients.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                ForEach(clients, id: \.self) { ClientBadge(name: $0) }
                            }
                        }
                    } else {
                        Text("配置引用不代表当前会话已加载")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    let denials = snap?.agentGuard.recentDenials ?? []
                    if denials.isEmpty {
                        Text("最近拒绝：暂无可读记录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("最近拒绝：\(denials.count) 条") {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(denials, id: \.self) {
                                    Text($0).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }

                // Desktop Guard
                subCard {
                    HStack {
                        Text("Desktop Guard").font(.subheadline.weight(.semibold))
                        Spacer()
                        let state = snap?.desktopGuard.state ?? "检查中"
                        StatusPill(text: state, tone: state == "运行中" ? .healthy : .caution)
                    }
                    Text("\(snap?.desktopGuard.ruleCount ?? 0) 条 SHA-256 指纹")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.primary)
                    Divider()
                    let terminations = snap?.desktopGuard.recentTerminations ?? []
                    if terminations.isEmpty {
                        Text("最近拦截：暂无可读记录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("最近拦截：\(terminations.count) 条") {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(terminations, id: \.self) {
                                    Text($0).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }

                // agent-isolated
                subCard {
                    HStack {
                        Text("agent-isolated").font(.subheadline.weight(.semibold))
                        Spacer()
                        let installed = snap?.isolatedToolInstalled ?? false
                        StatusPill(text: installed ? "已安装" : "未安装", tone: installed ? .healthy : .neutral)
                    }
                    Text("手动隔离命令入口，无桌面连接")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    Text("拒绝信息由调用进程接收")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var archiveCard: some View {
        SurfaceCard {
            HStack {
                Label("归档保险箱 (ArchiveLock)", systemImage: model.locked ? "lock.fill" : "lock.open")
                    .font(.headline)
                Spacer()
                StatusPill(
                    text: model.folders.isEmpty ? model.title : "\(model.locked ? "已锁好" : "未全部锁好") · \(model.totalLocked) 项",
                    tone: model.locked ? .healthy : .caution
                )
            }
            if model.folders.isEmpty {
                Text("当前未安装归档锁。归档锁只覆盖已登记目录。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.folders.enumerated()), id: \.element.id) { index, folder in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 12) {
                                Text(folder.path)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer()
                                Text("已锁 \(folder.report.locked) 项")
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(folder.report.summary)
                                .font(.caption)
                                .foregroundStyle(folder.report.complete ? Color.secondary : Tone.caution.foreground)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 8)
                        if index < model.folders.count - 1 { Divider() }
                    }
                }
            }
            if let log = model.snapshot?.archiveLockLastLog, !log.isEmpty {
                DisclosureGroup("查看最近巡检日志") {
                    Text(log)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func subCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

enum ProtectionRows {
    static func read(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        ProtectionSnapshot.read(home: home).summaryLines
    }
}
