import AppKit
import Charts
import SwiftUI

enum DesktopCardTarget {
    case home
    case protection
    case automation
    case storageLocations
    case storageGrowth
    case skillsIssues
}

final class DesktopCardWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct WindowDragLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragNSView { WindowDragNSView() }
    func updateNSView(_ nsView: WindowDragNSView, context: Context) {}

    final class WindowDragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

struct DesktopCardView: View {
    let status: DiskStatus
    let overview: Overview?
    let files: FileProtectionModel
    let resources: ResourceModel
    let summary: HomeSummary?
    let onDesktop: Bool
    let onRefresh: () -> Void
    let onOpen: (DesktopCardTarget) -> Void
    let onToggleLayer: () -> Void
    let onHide: () -> Void

    private var caution: Bool { !status.verified || status.caution }
    private var capacityText: String {
        status.free.map { String(format: "%.1f", Double($0) / 1e9) }
            ?? overview?.host.capacity.replacingOccurrences(of: " GB", with: "")
            ?? "—"
    }
    private var conflictCount: Int {
        guard !resources.recovering, let report = resources.report else { return 0 }
        return Set(report.skills.filter(\.conflict).map(\.name)).count
    }
    private var undocumentedCount: Int {
        overview?.jobs.filter { $0.note == nil }.count ?? 0
    }
    private var growthCount: Int {
        guard let report = summary?.report, report.start != report.time else { return 0 }
        return report.growth.count
    }
    private var lockCount: Int {
        files.folders.reduce(0) { $0 + $1.report.locked }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let current = status.displayed(at: context.date)
            let isCaution = !current.verified || current.caution
            let timeText = context.date.formatted(.dateTime.hour().minute())

            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color.white)
                WindowDragLayer()
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                VStack(alignment: .leading, spacing: 12) {
                    // Header
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color.primary)
                                .frame(width: 24, height: 24)
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        }
                        Text("MacHost")
                            .font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Text(timeText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button(action: onRefresh) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        Menu {
                            Button(onDesktop ? "取消放在桌面层" : "放在桌面层", action: onToggleLayer)
                            Divider()
                            Button("打开主窗口") { onOpen(.home) }
                            Button("隐藏小卡片", action: onHide)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .frame(width: 24)
                    }

                    // Guardian hero
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            StatusPill(
                                text: "磁盘空间保护 · \(current.title)",
                                tone: isCaution ? .caution : .healthy
                            )
                            Spacer()
                            Text(current.detail)
                                .font(.caption2)
                                .foregroundStyle(isCaution ? Tone.caution.foreground : .secondary)
                                .lineLimit(1)
                        }

                        HStack(alignment: .firstTextBaseline) {
                            Text(capacityText)
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(isCaution && current.verified ? Tone.caution.foreground : .primary)
                            Text("GB")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isCaution && current.verified ? Tone.caution.foreground.opacity(0.8) : .secondary)
                            Spacer()
                            Text(current.free == nil ? "Data 卷可用" : "保护判定可用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("近 24 小时 · APFS 容器剩余空间")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if isCaution && current.verified {
                                    Text("20 GB 停发 / 15 GB 关机")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Tone.caution.foreground)
                                }
                            }
                            if let history = overview?.history, history.count > 1, let date = overview?.host.date {
                                Chart {
                                    ForEach(history) { point in
                                        LineMark(
                                            x: .value("时间", point.id),
                                            y: .value("可用", point.gb),
                                            series: .value("连续采样", point.segment)
                                        )
                                        .foregroundStyle(isCaution ? Tone.caution.foreground : Tone.accentTeal)
                                        .lineStyle(StrokeStyle(lineWidth: 1.8))
                                    }
                                    if isCaution && current.verified {
                                        RuleMark(y: .value("停发线", 20))
                                            .foregroundStyle(Tone.caution.foreground.opacity(0.5))
                                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                                    }
                                }
                                .chartXScale(domain: date.addingTimeInterval(-86400)...date)
                                .chartYScale(domain: .automatic(includesZero: false))
                                .chartXAxis(.hidden)
                                .chartYAxis(.hidden)
                                .frame(height: 44)
                            } else {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.primary.opacity(0.03))
                                    .frame(height: 36)
                                    .overlay(
                                        Text("等待更多采样点")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    )
                            }
                        }
                    }

                    // ArchiveLock strip
                    Button { onOpen(.protection) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: files.locked ? "lock.fill" : "lock.open")
                                .font(.caption)
                                .foregroundStyle(files.locked ? Tone.healthy.foreground : Tone.caution.foreground)
                            Text(files.locked ? "归档已锁" : files.title)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(files.folders.isEmpty ? "未安装" : "已锁 \(lockCount) 项")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            (files.locked ? Color.primary.opacity(0.035) : Tone.caution.background),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                    }
                    .buttonStyle(.plain)

                    // Compact summary rows (non-zero issues highlighted)
                    VStack(spacing: 0) {
                        cardRow(
                            icon: "folder",
                            label: "文件位置提示",
                            value: summary?.locations ?? "待核实",
                            highlight: (summary?.report?.issues.count ?? 0) > 0,
                            destination: .storageLocations
                        )
                        Divider()
                        cardRow(
                            icon: "sparkles.rectangle.stack",
                            label: "技能同名冲突",
                            value: resources.loading ? "核对中" : resources.conflictSummary,
                            highlight: conflictCount > 0,
                            destination: .skillsIssues
                        )
                        Divider()
                        cardRow(
                            icon: "bolt.horizontal",
                            label: "未登记启动项",
                            value: overview.map { "\($0.jobs.filter { $0.note == nil }.count) 条" } ?? "待核实",
                            highlight: undocumentedCount > 0,
                            destination: .automation
                        )
                        Divider()
                        cardRow(
                            icon: "chart.line.uptrend.xyaxis",
                            label: "文件增长 · 上次整理",
                            value: summary.map { "\($0.growth) · \($0.tidy)" } ?? "待核实",
                            highlight: growthCount > 0 || (summary?.last?.errors.isEmpty == false),
                            destination: .storageGrowth
                        )
                    }

                    Divider()

                    // Footer
                    HStack {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(current.verified ? Tone.healthy.foreground : Tone.caution.foreground)
                                .frame(width: 6, height: 6)
                            Text(current.verified ? "心跳正常 · \(timeText)" : "最后采样 · \(timeText)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            onOpen(.home)
                        } label: {
                            Text(isCaution ? "立即核对 ↗" : "打开主窗口 ↗")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isCaution ? Tone.caution.foreground : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .frame(width: 356)
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Color.black.opacity(0.06), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.10), radius: 18, y: 8)
        }
    }

    private func cardRow(icon: String, label: String, value: String, highlight: Bool, destination: DesktopCardTarget) -> some View {
        Button { onOpen(destination) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(highlight ? Tone.caution.foreground : .secondary)
                    .frame(width: 16)
                Text(label)
                    .font(.callout)
                    .foregroundStyle(.primary)
                Spacer()
                if highlight {
                    Text(value)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(Tone.caution.foreground)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Tone.caution.background, in: Capsule())
                } else {
                    Text(value)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 7.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor final class DesktopCardController: NSObject, NSWindowDelegate {
    static let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    private var window: NSWindow?
    private var returnToDesktop: Task<Void, Never>?
    private(set) var onDesktop: Bool = UserDefaults.standard.object(forKey: "desktopCardOnDesktop") as? Bool ?? true

    var isVisible: Bool { window?.isVisible == true }

    func applyLayer() {
        returnToDesktop?.cancel()
        returnToDesktop = nil
        guard let window else { return }
        window.level = onDesktop ? Self.desktopLevel : .floating
        window.collectionBehavior = onDesktop ? [.canJoinAllSpaces, .stationary, .ignoresCycle] : [.moveToActiveSpace]
    }

    func toggleLayer() {
        onDesktop.toggle()
        UserDefaults.standard.set(onDesktop, forKey: "desktopCardOnDesktop")
        applyLayer()
        window?.orderFront(nil)
    }

    func prepareReveal() {
        guard let window, onDesktop else { return }
        window.level = .floating
        guard !window.isKeyWindow, returnToDesktop == nil else { return }
        returnToDesktop = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.finishReveal()
        }
    }

    func finishReveal() {
        guard window?.isKeyWindow == false else { return }
        applyLayer()
    }

    func reveal() {
        guard let window else { return }
        prepareReveal()
        window.orderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        returnToDesktop?.cancel()
        returnToDesktop = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        applyLayer()
    }

    func applicationDidResignActive() {
        if returnToDesktop == nil { applyLayer() }
    }

    private func resizeToFit(_ host: NSView, in panel: NSWindow) {
        let fitted = max(host.fittingSize.height, 360)
        guard abs(panel.frame.height - fitted) >= 1 else { return }
        var frame = panel.frame
        let top = frame.maxY
        frame.size.height = fitted
        frame.origin.y = top - fitted
        panel.setFrame(frame, display: true)
    }

    func show<Content: View>(reveal: Bool = false, @ViewBuilder content: () -> Content) {
        if let window {
            if let host = window.contentView as? NSHostingView<Content> {
                host.rootView = content()
                resizeToFit(host, in: window)
            }
            if reveal { self.reveal() } else { applyLayer(); window.orderFront(nil) }
            return
        }
        let host = NSHostingView(rootView: content())
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let size = host.fittingSize
        let panel = DesktopCardWindow(
            contentRect: NSRect(x: 0, y: 0, width: 356, height: max(size.height, 360)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.title = "MacHost 桌面小卡片"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .aqua)
        panel.delegate = self
        panel.contentView = host
        panel.center()
        panel.setFrameAutosaveName("MacHostDesktopCardPosition")
        window = panel
        if reveal { self.reveal() } else { applyLayer(); panel.orderFront(nil) }
    }

    func update<Content: View>(_ rootView: Content) {
        guard let window, let host = window.contentView as? NSHostingView<Content> else { return }
        host.rootView = rootView
        resizeToFit(host, in: window)
    }

    func hide() {
        returnToDesktop?.cancel()
        returnToDesktop = nil
        window?.orderOut(nil)
    }
}
