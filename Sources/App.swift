import SwiftUI
import Charts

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

struct Dashboard: View {
    @State private var summary: HomeSummary?
    @State private var reload = 0
    @StateObject private var resources = ResourceModel()
    @StateObject private var model = Model()
    @StateObject private var files = FileProtectionModel()
    @Environment(\.scenePhase) var phase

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
                } else if files.section == .local { Text("本机统计 · 每天 11:15").foregroundStyle(.secondary) } else if files.section == .resources { Text("技能管理 · 只读预览").foregroundStyle(.secondary) } else if files.showingFiles {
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
            } else if files.section == .local { LocalFilesPage() } else if files.section == .resources { ResourcePage(model: resources) } else if files.showingFiles {
                FileProtectionPage(model: files).task(id: phase) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await files.refresh()
                        do { try await Task.sleep(for: .seconds(60)) } catch { break }
                    }
                }
            } else if let s = model.overview {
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

struct DiskPanel: View {
    let snapshot: Overview
    let status: DiskStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 20) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let disk = status.displayed(at: context.date)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("磁盘空间保护 · " + disk.title,
                              systemImage: disk.verified ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                            .font(.title2.bold()).foregroundStyle(disk.caution ? Color.orange : .green)
                        Text(disk.detail).font(.callout)
                        HStack(alignment: .firstTextBaseline) {
                            Text(disk.free.map { String(format: "%.2f GB", Double($0) / 1e9) } ?? snapshot.host.capacity)
                                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                            Text(disk.free == nil ? "Data 卷可用" : "保护判定可用").foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider().frame(height: 88)
                VStack(alignment: .leading, spacing: 4) {
                    Text("近 24 小时 · APFS 容器剩余空间 (GB)").font(.headline)
                    if snapshot.history.count > 1 {
                        Chart(snapshot.history) { point in
                            LineMark(x: .value("时间", point.id), y: .value("可用", point.gb),
                                     series: .value("连续采样", point.segment))
                                .foregroundStyle(Color.accentColor).symbol(.circle).symbolSize(snapshot.history.count > 100 ? 1 : 9)
                        }
                        .chartXScale(domain: snapshot.host.date.addingTimeInterval(-86400)...snapshot.host.date)
                        .chartYScale(domain: .automatic(includesZero: false))
                        .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) {
                            AxisValueLabel(format: .dateTime.hour().minute())
                        } }
                        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
                        .frame(height: 64)
                    } else {
                        Text("有效采样不足，暂时无法绘图").foregroundStyle(.secondary).frame(height: 64)
                    }
                    Text(snapshot.host.heartbeat).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("≤ 30 GB 预警    ·    ≤ 20 GB 暂停派发    ·    ≤ 15 GB 且持续失控时请求关机").fontWeight(.medium)
            Text((status.displayed(at: Date()).reading ?? snapshot.host.resources).description).font(.caption).foregroundStyle(.secondary)
        }.padding(14).background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}
