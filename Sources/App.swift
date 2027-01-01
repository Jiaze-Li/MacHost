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
            Viewer.main()
        default:
            exit(64)
        }
    }
}

struct Viewer: App {
    var body: some Scene {
        Window("MacHost", id: "overview") {
            Dashboard().frame(minWidth: 960, minHeight: 640)
        }.defaultSize(width: 1120, height: 760)
    }
}

struct Dashboard: View {
    @State private var summary: HomeSummary?
    @State private var reload = 0
    @StateObject private var nav = AppNavigation()
    @StateObject private var resources = ResourceModel()
    @StateObject private var model = Model()
    @StateObject private var files = FileProtectionModel()
    @StateObject private var cardController = DesktopCardControllerBox()
    @Environment(\.scenePhase) var phase

    private func desktopCardView() -> DesktopCardView {
        DesktopCardView(
            status: model.disk.displayed(at: Date()),
            overview: model.overview,
            files: files,
            resources: resources,
            summary: summary,
            onDesktop: cardController.controller.onDesktop,
            onRefresh: {
                reload += 1
                Task { await model.refresh(); await files.refresh(); await resources.refresh() }
            },
            onOpen: { target in
                switch target {
                case .home:
                    nav.section = .home
                case .protection:
                    nav.section = .protection
                case .automation:
                    nav.automationTab = .inventory
                    nav.section = .automation
                case .storageLocations:
                    nav.storageTab = .locations
                    nav.section = .storage
                case .storageGrowth:
                    nav.storageTab = .growth
                    nav.section = .storage
                case .skillsIssues:
                    resources.query = ""
                    resources.clientFilter = .all
                    resources.filter = .issues
                    nav.section = .skills
                }
                NSApp.activate(ignoringOtherApps: true)
                if let main = NSApp.windows.first(where: { $0.title == "MacHost" }) {
                    if main.isMiniaturized { main.deminiaturize(nil) }
                    main.makeKeyAndOrderFront(nil)
                }
            },
            onToggleLayer: {
                cardController.controller.toggleLayer()
                cardController.controller.update(desktopCardView())
            },
            onHide: {
                nav.showDesktopCard = false
                cardController.controller.hide()
            }
        )
    }

    private func syncDesktopCard() {
        if nav.showDesktopCard {
            if cardController.controller.isVisible {
                cardController.controller.update(desktopCardView())
            } else {
                cardController.controller.show { desktopCardView() }
            }
        }
    }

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
            if nav.section != .home && nav.section != .skills { resources.stop() }
        }
        .onChange(of: nav.showDesktopCard) { _, show in
            if show { cardController.controller.show { desktopCardView() } }
            else { cardController.controller.hide() }
        }
        .onDisappear { resources.stop() }
        .task {
            for await status in DiskStatus.updates() {
                model.disk = status
                syncDesktopCard()
            }
        }
        .task {
            await model.refresh()
            syncDesktopCard()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
                if phase == .active {
                    await model.refresh()
                    syncDesktopCard()
                }
            }
        }
        .task(id: phase == .active || nav.showDesktopCard) {
            guard phase == .active || nav.showDesktopCard else { return }
            while !Task.isCancelled {
                summary = await Task.detached(priority: .utility) { HomeSummary() }.value
                await files.refresh()
                syncDesktopCard()
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
            }
        }
        .onChange(of: phase) {
            if phase == .active { Task { await model.refresh(); syncDesktopCard() } }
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
                let time = Date().formatted(.dateTime.hour().minute())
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
                        reload += 1
                        Task { await model.refresh(); await files.refresh(); syncDesktopCard() }
                    }.keyboardShortcut("r")
                }
                Button {
                    nav.showDesktopCard.toggle()
                } label: {
                    Label(nav.showDesktopCard ? "隐藏小卡片" : "桌面小卡片", systemImage: "rectangle.on.rectangle")
                }
                .controlSize(.regular)

                Menu {
                    Button("换机核对…") { nav.showMigration = true }
                    Divider()
                    Button(cardController.controller.onDesktop ? "小卡片取消置底桌面层" : "小卡片放在桌面层") {
                        cardController.controller.toggleLayer()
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
                HomePage(nav: nav, files: files, resources: resources, model: model, summary: summary)
                    .task(id: reload) { await resources.refresh(); syncDesktopCard() }
                    .task(id: phase == .active ? reload : -1) {
                        guard phase == .active else { return }
                        while !Task.isCancelled {
                            summary = await Task.detached(priority: .utility) { HomeSummary() }.value
                            await files.refresh()
                            syncDesktopCard()
                            do { try await Task.sleep(for: .seconds(60)) } catch { break }
                        }
                    }
            case .protection:
                FileProtectionPage(model: files, disk: model.disk, overview: model.overview)
                    .task(id: phase) {
                        guard phase == .active else { return }
                        while !Task.isCancelled {
                            await files.refresh()
                            syncDesktopCard()
                            do { try await Task.sleep(for: .seconds(60)) } catch { break }
                        }
                    }
            case .automation:
                AutomationPage(tab: $nav.automationTab, model: model)
            case .storage:
                LocalFilesPage(tab: $nav.storageTab)
            case .skills:
                ResourcePage(model: resources)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor private final class DesktopCardControllerBox: ObservableObject {
    let controller = DesktopCardController()
}
