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
            Dashboard().frame(minWidth: 900, minHeight: 600)
        }.defaultSize(width: 1100, height: 790)
    }
}

struct Dashboard: View {
    @State private var summary: HomeSummary?
    @State private var reload = 0
    @StateObject private var resources = ResourceModel()
    @StateObject private var model = Model()
    @StateObject private var files = FileProtectionModel()
    @Environment(\.scenePhase) var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                DashboardPicker(model: files)
                Spacer()
                if files.section == .home {
                    Button("刷新", systemImage: "arrow.clockwise") {
                        reload += 1
                        Task { await model.refresh() }
                    }.keyboardShortcut("r")
                } else if files.section == .operations {
                    Text("按需核对本机环境").foregroundStyle(.secondary)
                } else if files.section == .local {
                    Text("本机统计 · 每天 11:15").foregroundStyle(.secondary)
                } else if files.section == .resources {
                    Text("技能管理 · 只读预览").foregroundStyle(.secondary)
                } else if files.showingFiles {
                    Label("磁盘空间保护 · " + model.disk.displayed(at: Date()).title, systemImage: "shield")
                        .foregroundStyle(.secondary)
                } else {
                    Text(ProcessInfo.processInfo.operatingSystemVersionString).layoutPriority(-1).lineLimit(1)
                    Text("内存 \(ProcessInfo.processInfo.physicalMemory >> 30) GB")
                    Text("清单更新于 \(model.updated.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                    Button(model.loading ? "采集中…" : "刷新", systemImage: "arrow.clockwise") {
                        Task { await model.refresh() }
                    }.keyboardShortcut("r").disabled(model.loading)
                }
            }
            if files.section == .home {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let snapshot = model.overview {
                            DiskPanel(snapshot: snapshot, status: model.disk)
                            if !snapshot.warnings.isEmpty {
                                Text(Set(snapshot.warnings).sorted().joined(separator: " · ")).foregroundStyle(.orange)
                            }
                        } else {
                            Text("磁盘空间保护 · " + model.disk.displayed(at: Date()).title)
                        }
                        HomeDetails(files: files, resources: resources, summary: summary, jobs: model.overview?.jobs) {
                            model.query = ""
                            model.filter = nil
                            model.page = .other
                        }
                    }
                }.task(id: reload) { await resources.refresh() }
                .task(id: phase == .active ? reload : -1) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        summary = await Task.detached(priority: .utility) { HomeSummary() }.value
                        await files.refresh()
                        do { try await Task.sleep(for: .seconds(60)) } catch { break }
                    }
                }
            } else if files.section == .operations {
                OperationsPage()
            } else if files.section == .local {
                LocalFilesPage()
            } else if files.section == .resources {
                ResourcePage(model: resources)
            } else if files.showingFiles {
                FileProtectionPage(model: files).task(id: phase) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await files.refresh()
                        do { try await Task.sleep(for: .seconds(60)) } catch { break }
                    }
                }
            } else {
                OverviewPage(model: model)
            }
        }.padding(20)
        .onChange(of: files.section) {
            if files.section != .home && files.section != .resources { resources.stop() }
        }
        .onDisappear { resources.stop() }
        .task {
            for await status in DiskStatus.updates() {
                model.disk = status
            }
        }.task {
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { break }
                if phase == .active { await model.refresh() }
            }
        }.onChange(of: phase) {
            if phase == .active { Task { await model.refresh() } }
        }
    }
}
