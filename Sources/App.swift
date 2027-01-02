import AppKit
import SwiftUI

@main
enum Main {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        switch args.first {
        case "automation", "development", "migration", "migration-check":
            let compare = args[0] == "migration-check"
            guard compare ? args.count == 2 && args[1].hasPrefix("/") : args.count == 1 else { exit(64) }
            let area: OperationArea = args[0] == "automation" ? .automation : args[0] == "development" ? .development : .migration
            do {
                var result = try area.load(baseline: compare ? URL(fileURLWithPath: args[1]) : nil)
                if area == .automation {
                    for index in result.rows.indices { result.rows[index].actions = nil }
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                FileHandle.standardOutput.write(try encoder.encode(result))
            } catch {
                FileHandle.standardError.write(Data("读取失败，请检查采集范围或清单格式。\n".utf8))
                exit(2)
            }
        case "skill-links" where getuid() != 0 && (args.count == 1 || (args.count == 2 && args[1].hasPrefix("/"))):
            guard let reply = SkillCatalog.run(policy: args.dropFirst().first, ["--apply-links"], timeout: 16) else { exit(2) }
            FileHandle.standardOutput.write(reply.data)
            exit(reply.status)
        case "skill-catalog" where args.count == 1 || (args.count == 2 && args[1].hasPrefix("/")):
            guard let reply = SkillCatalog.load(policy: args.dropFirst().first, traces: true) else { exit(2) }
            FileHandle.standardOutput.write(reply.data)
            exit(reply.status)
        // Read-only list of everything that one retirement would touch.
        case "skill-trace" where args.count == 2:
            guard let reply = SkillCatalog.run(["--trace", args[1]], timeout: 90) else { exit(2) }
            FileHandle.standardOutput.write(reply.data)
            exit(reply.status)
        case "install-viewer" where args.count == 1 && getuid() != 0:
            guard Bundle.main.executableURL?.standardizedFileURL.path ==
                    URL(fileURLWithPath: ".build/machost").standardizedFileURL.path else { exit(64) }
            let home = FileManager.default.homeDirectoryForCurrentUser
            do {
                let app = home.appending(path: "Applications/MacHost.app")
                let config = home.appending(path: "Library/Application Support/MacHost/viewer-signing.sha1")
                let identity = try ViewerInstall.identity(at: config)
                let changed = try ViewerInstall.publish(to: app, identity: identity)
                print(changed ? "已安装" : "版本一致，无需更新", app.path)
            } catch {
                print("安装失败", error)
                exit(1)
            }
        case "run" where args.count >= 6 && args[1] == "light" && args[4] == "--":
            guard let mb = Int64(args[2]), (1...(Int64.max / 1_000_000)).contains(mb),
                  let duration = Int(args[3]), (1...3600).contains(duration),
                  args[5].hasPrefix("/") else { exit(64) }
            exit(Command.run(Array(args.dropFirst(5)), bytes: mb * 1_000_000, seconds: duration))
        case "run" where args.dropFirst().first == "heavy":
            exit(75)
        case "gate" where args == ["gate", "heavy"]:
            print(Admission.Result.isolationRequired.rawValue)
            exit(75)
        case "gate" where args.count == 3 && args[1] == "light":
            guard let mb = Int64(args[2]), (1...(Int64.max / 1_000_000)).contains(mb) else { exit(64) }
            let result = Command.gate(bytes: mb * 1_000_000)
            print(result.rawValue)
            exit(result == .allow ? 0 : 75)
        case "catalog" where args.count == 1:
            let data = FileHandle.standardInput.readData(ofLength: 262145)
            guard let rows = try? Catalog.rows(data) else { exit(64) }
            print("正本 | 用途 | 触发入口 | 输出 | 停用影响")
            rows.forEach { print($0) }
        case "replay":
            guard let lines = try? Command.replay(Array(args.dropFirst())) else { exit(64) }
            print("SIMULATION")
            lines.forEach { print($0) }
        case "clearance" where args.count == 1:
            var samples: [Reading] = []
            for index in 0..<3 {
                let sample = Reading.sample()
                print(sample.description)
                guard sample.complete, (sample.free ?? 0) > 30_000_000_000, sample.pressure == 1,
                      !Control.system.session.isEmpty else { exit(75) }
                samples.append(sample)
                if index < 2 { Thread.sleep(forTimeInterval: 15) }
            }
            exit(Command.clearance(samples) ? 0 : 75)
        case "file-scan" where args.count == 1 && getuid() != 0:
            exit(FileScan.run(reset: false) ? 0 : 75)
        case "space-alerts" where args.count == 1 && getuid() != 0:
            // Independent of the space feed: a broken feed must not hide failed jobs.
            do { try JobAlerts.check() }
            catch { NSLog("MacHost: 任务失败提醒未送达 %@", String(describing: error)) }
            do { try AlertAgent.check() }
            catch { NSLog("MacHost: 后台提醒失败 %@", String(describing: error)); exit(75) }
        case "protection" where args.count == 1:
            print(Control.system.summary(at: Int(ProcessInfo.processInfo.systemUptime)))
        case "processes" where args.count == 1:
            let snapshot = Processes.sample()
            print("可见", snapshot.rows.count, "不可读或已退出", snapshot.hidden, "不完整", snapshot.partial)
            for row in snapshot.rows where row.interpreter { print(row.id, row.name, row.script ?? "未确认脚本") }
        case "overview" where args.count == 1:
            let disk = DiskStatus.sample()
            print("磁盘空间保护 · " + disk.title + " · " + disk.detail)
            fflush(stdout)
            print(Overview.sample(resources: disk.reading).summary)
        case "--status", "status":
            print(Host.sample().summary)
        case nil:
            let app = NSApplication.shared
            let delegate = MacHostAppDelegate()
            app.delegate = delegate
            app.run()
        default:
            exit(64)
        }
    }
}

@MainActor final class MacHostStore: ObservableObject {
    let nav = AppNavigation()
    let model = Model()
    let files = FileProtectionModel()
    let resources = ResourceModel()
    @Published var summary: HomeSummary?
    @Published var onDesktop = UserDefaults.standard.object(forKey: "desktopCardOnDesktop") as? Bool ?? true
    private var started = false
    private var heartbeatTask: Task<Void, Never>?
    private var modelTask: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?
    var isMainWindowVisible: () -> Bool = { false }

    func start() {
        guard !started else { return }
        started = true
        heartbeatTask = Task {
            for await status in DiskStatus.updates() {
                model.disk = status
            }
        }
        modelTask = Task {
            await model.refresh()
            while !Task.isCancelled {
                let interval = isMainWindowVisible() ? 10 : 60
                do { try await Task.sleep(for: .seconds(interval)) } catch { break }
                await model.refresh()
            }
        }
        summaryTask = Task {
            await resources.refresh()
            while !Task.isCancelled {
                summary = await Task.detached(priority: .utility) { HomeSummary() }.value
                await files.refresh()
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
        }
    }

    func refreshNow() {
        Task {
            await model.refresh()
            await files.refresh()
            await resources.refresh(traces: nav.section == .skills)
            summary = await Task.detached(priority: .utility) { HomeSummary() }.value
        }
    }
}

private struct LiveDesktopCardView: View {
    @ObservedObject var store: MacHostStore
    @ObservedObject var model: Model
    @ObservedObject var files: FileProtectionModel
    @ObservedObject var resources: ResourceModel
    let onOpen: (DesktopCardTarget) -> Void
    let onToggleLayer: () -> Void
    let onHide: () -> Void

    var body: some View {
        DesktopCardView(
            status: model.disk,
            overview: model.overview,
            failedJobs: model.failedJobs,
            files: files,
            resources: resources,
            summary: store.summary,
            onDesktop: store.onDesktop,
            onRefresh: { store.refreshNow() },
            onOpen: onOpen,
            onToggleLayer: onToggleLayer,
            onHide: onHide
        )
    }
}

@MainActor final class MacHostAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let store = MacHostStore()
    private let cardController = DesktopCardController()
    private var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        installStatusItem()
        store.isMainWindowVisible = { [weak self] in self?.mainWindow?.isVisible == true }
        store.start()
        store.nav.showDesktopCard = true
        showDesktopCard(reveal: true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        cardController.applicationDidResignActive()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindow?.isVisible == true {
            openMainWindow(target: nil)
        } else {
            store.nav.showDesktopCard = true
            showDesktopCard(reveal: true)
        }
        return false
    }

    private func installMainMenu() {
        let menuBar = NSMenu()
        let appMenu = NSMenu(title: "MacHost")
        let appItem = NSMenuItem(title: "MacHost", action: nil, keyEquivalent: "")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "打开主窗口", action: #selector(menuOpenMain), keyEquivalent: "o")
        appMenu.addItem(withTitle: "刷新状态", action: #selector(menuRefresh), keyEquivalent: "r")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "退出 MacHost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menuBar.addItem(appItem)

        let editMenu = NSMenu(title: "编辑")
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menuBar.addItem(editItem)

        NSApp.mainMenu = menuBar
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "MacHost")
            button.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let cardVisible = cardController.isVisible
        menu.addItem(withTitle: cardVisible ? "隐藏桌面小卡片" : "显示桌面小卡片",
                     action: #selector(menuToggleCard), keyEquivalent: "")
        let layerItem = menu.addItem(withTitle: "放在桌面层",
                                     action: #selector(menuToggleLayer), keyEquivalent: "")
        layerItem.state = cardController.onDesktop ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开主窗口", action: #selector(menuOpenMain), keyEquivalent: "")
        menu.addItem(withTitle: "刷新状态", action: #selector(menuRefresh), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 MacHost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != nil && item.action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
    }

    private func showDesktopCard(reveal: Bool) {
        cardController.show(reveal: reveal) {
            LiveDesktopCardView(
                store: store,
                model: store.model,
                files: store.files,
                resources: store.resources,
                onOpen: { [weak self] target in self?.openMainWindow(target: target) },
                onToggleLayer: { [weak self] in self?.toggleCardLayer() },
                onHide: { [weak self] in self?.hideDesktopCard() }
            )
        }
    }

    private func hideDesktopCard() {
        store.nav.showDesktopCard = false
        cardController.hide()
    }

    private func toggleCardLayer() {
        cardController.toggleLayer()
        store.onDesktop = cardController.onDesktop
    }

    private func openMainWindow(target: DesktopCardTarget?) {
        if let target {
            switch target {
            case .home:
                store.nav.section = .home
            case .protection:
                store.nav.section = .protection
            case .automation:
                store.nav.automationTab = .inventory
                store.nav.section = .automation
            case .storageLocations, .storageGrowth:
                store.nav.storageTab = .overview
                store.nav.section = .storage
            case .skillsIssues:
                store.resources.query = ""
                store.resources.clientFilter = .all
                store.resources.filter = .issues
                store.nav.section = .skills
            }
        }
        NSApp.setActivationPolicy(.regular)
        if mainWindow == nil {
            let root = Dashboard(
                store: store,
                nav: store.nav,
                model: store.model,
                files: store.files,
                resources: store.resources,
                onShowCard: { [weak self] in self?.showDesktopCard(reveal: true) },
                onHideCard: { [weak self] in self?.hideDesktopCard() },
                onToggleLayer: { [weak self] in self?.toggleCardLayer() }
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1120, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "MacHost"
            window.contentMinSize = NSSize(width: 960, height: 640)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: root)
            window.center()
            window.setFrameAutosaveName("MacHostMainWindowFrame")
            mainWindow = window
        }
        if let window = mainWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            store.nav.mainWindowVisible = true
        }
        Task { await store.resources.refresh(traces: store.nav.section == .skills) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow {
            store.nav.mainWindowVisible = false
            if !cardController.isVisible {
                store.resources.stop()
            }
            NSApp.setActivationPolicy(.accessory)
        }
    }

    @objc private func menuToggleCard() {
        if cardController.isVisible {
            hideDesktopCard()
        } else {
            store.nav.showDesktopCard = true
            showDesktopCard(reveal: true)
        }
    }

    @objc private func menuToggleLayer() {
        toggleCardLayer()
    }

    @objc private func menuOpenMain() {
        openMainWindow(target: nil)
    }

    @objc private func menuRefresh() {
        store.refreshNow()
    }
}

struct Dashboard: View {
    @ObservedObject var store: MacHostStore
    @ObservedObject var nav: AppNavigation
    @ObservedObject var model: Model
    @ObservedObject var files: FileProtectionModel
    @ObservedObject var resources: ResourceModel
    let onShowCard: () -> Void
    let onHideCard: () -> Void
    let onToggleLayer: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            mainPane
        }
        .background(Tone.canvas)
        .sheet(isPresented: $nav.showMigration) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("换机核对").font(.title2.bold())
                    Spacer()
                    Button("完成") { nav.showMigration = false }
                }
                OperationsList(area: .migration)
            }
            .padding(20)
            .frame(minWidth: 780, minHeight: 540)
        }
        .onChange(of: nav.section) {
            if nav.section == .home || nav.section == .skills {
                Task { await resources.refresh(traces: nav.section == .skills) }
            } else if !nav.showDesktopCard {
                resources.stop()
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Tone.healthy.background)
                        .frame(width: 30, height: 30)
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Tone.healthy.foreground)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("MacHost").font(.system(size: 15, weight: .semibold))
                    Text("macOS Utility").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 16)
            .padding(.bottom, 12)

            ForEach(AppSection.allCases) { item in
                let selected = nav.section == item
                Button {
                    nav.section = item
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.icon)
                            .font(.system(size: 14, weight: selected ? .semibold : .regular))
                            .frame(width: 18)
                        Text(item.title)
                            .font(.callout.weight(selected ? .semibold : .regular))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(selected ? Tone.healthy.foreground : .primary)
                    .background(selected ? Tone.healthy.background : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let disk = model.disk.displayed(at: context.date)
                let ok = disk.verified && !disk.caution
                let time = context.date.formatted(.dateTime.hour().minute())
                StatusPill(
                    text: ok ? "心跳正常 · \(time)" : "\(disk.title) · \(time)",
                    tone: ok ? .healthy : .caution
                )
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 8)
        .frame(width: 212)
        .background(Color.primary.opacity(0.025))
    }

    private var mainPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nav.section.title).font(.title2.bold())
                    Text(nav.section.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if nav.section == .home || nav.section == .protection {
                    Button("刷新", systemImage: "arrow.clockwise") {
                        store.refreshNow()
                    }.keyboardShortcut("r")
                }
                Button {
                    if nav.showDesktopCard { onHideCard() }
                    else { nav.showDesktopCard = true; onShowCard() }
                } label: {
                    Label(nav.showDesktopCard ? "隐藏小卡片" : "桌面小卡片", systemImage: "rectangle.on.rectangle")
                }
                .controlSize(.regular)

                Menu {
                    Button("换机核对…") { nav.showMigration = true }
                    Divider()
                    Button(store.onDesktop ? "小卡片取消置底桌面层" : "小卡片放在桌面层") {
                        onToggleLayer()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26)
            }

            switch nav.section {
            case .home:
                HomePage(nav: nav, files: files, resources: resources, model: model, summary: store.summary)
            case .protection:
                FileProtectionPage(model: files, disk: model.disk, overview: model.overview)
            case .automation:
                AutomationPage(tab: $nav.automationTab, model: model, active: nav.mainWindowVisible)
            case .storage:
                LocalFilesPage(tab: $nav.storageTab, active: nav.mainWindowVisible)
            case .skills:
                ResourcePage(model: resources)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
