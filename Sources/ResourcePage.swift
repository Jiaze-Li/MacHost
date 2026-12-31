import SwiftUI
import CoreServices

// The viewer and scheduled audit share one read-only inventory and restart cache.
enum SkillCatalog {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let policyPath = home.appendingPathComponent("dotfiles/machost/resources.json").path

    static func run(policy: String? = nil, home: String? = nil, _ arguments: [String], timeout: Double) -> SystemTool.Reply? {
        // Checks may point at a disposable home folder. The app itself never does.
        let folder = home ?? ProcessInfo.processInfo.environment["HOME"] ?? Self.home.path
        return SystemTool.run(["/usr/bin/env", "HOME=" + folder, "/usr/bin/python3", "-I", "-B", "-c", ResourceScript.code,
                               policy ?? policyPath] + arguments, timeout: timeout)
    }

    static func load(policy: String? = nil, home: String? = nil, codex: Bool = false, traces: Bool = false) -> SystemTool.Reply? {
        let cache = Self.home.appendingPathComponent("Library/Caches/MacHost/skill-catalog.json")
        let fm = FileManager.default
        var args = ["--catalog"]
        if codex { args.append("--codex") }
        if traces { args.append("--traces") }
        // Both attempts share one budget, just below the 38 seconds that the daily check waits.
        let end = Date().addingTimeInterval(36)
        var reply: SystemTool.Reply?
        if policy == nil && fm.fileExists(atPath: cache.path) {
            reply = run([cache.path] + args, timeout: end.timeIntervalSinceNow)
        }
        if reply == nil || (reply?.status != 0 && !codex) {
            reply = run(policy: policy, home: home, args, timeout: max(1, end.timeIntervalSinceNow))
        }
        if let reply, reply.status == 0, policy == nil {
            try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? reply.data.write(to: cache, options: .atomic)
        }
        return reply
    }
}

struct ResourceReport: Decodable {
    struct Skill: Decodable {
        let name, target, source, status, duplicate: String
        let entries, disabled: [String]
        let collision, conflict: Bool
        let package: String?
    }
    struct Entry: Decodable { let path: String; let lock_hint, sha256: String? }
    struct Reference: Decodable, Hashable { let name, path, text: String; let skill: String? }
    struct Retired: Decodable { let bodies, references: Int }
    let references: [Reference]?
    let places: [String: [String]]?
    let retired: [String: Retired]?
    let unreadable: [String]?
    let skills: [Skill]
    let records: [String: Entry]
    let definitions, copies, unchecked: Int
    let collisions: [String]?
    let enabled: Int?
    let alerts, watch: [String]
    let added, removed, changed: [String]?
}

private let inventoryChanged = Notification.Name("MacHost.inventoryChanged")

@MainActor final class ResourceModel: ObservableObject {
    enum Filter: String, CaseIterable {
        case all = "全部", issues = "冲突或断链", duplicates = "独立副本", shared = "共享引用", disabled = "已停用"
    }
    @Published var query = ""
    @Published var filter = Filter.all
    @Published var report: ResourceReport?
    @Published var warning = ""
    @Published var loading = false
    let policy, home: String?
    @Published var retiring: RetireModel?
    private var stream: FSEventStreamRef?
    private var observer: NSObjectProtocol?
    private var direct = [DispatchSourceFileSystemObject]()
    private var pending = false
    private var pendingProbe = false
    private var pendingTraces = false
    private(set) var recovering = false
    private var stopped = false
    init(policy: String? = nil, home: String? = nil) { (self.policy, self.home) = (policy, home) }

    /// The clients and projects that hold an entry, read from where the entries are now.
    func users(_ name: String) -> [String] {
        let base = (home ?? SkillCatalog.home.path) + "/"
        let known = [".claude/": "Claude", ".codex/": "Codex", ".codex-api/": "Codex API", ".agents/": "Codex 与 agy 共用",
                     ".gemini/": "Gemini 与 agy", ".config/opencode/": "OpenCode", ".openclaw/": "OpenClaw"]
        return Array(Set((report?.places?[name] ?? []).compactMap { path in
            guard path.hasPrefix(base) else { return nil }
            let rest = String(path.dropFirst(base.count))
            if let client = known.first(where: { rest.hasPrefix($0.key) }) { return client.value }
            // A project can keep its own copy for one client.
            return rest.range(of: "/.").map { "项目 " + URL(fileURLWithPath: String(rest[..<$0.lowerBound])).lastPathComponent }
        })).sorted()
    }
    func callers(_ name: String) -> [ResourceReport.Reference] { (report?.references ?? []).filter { $0.name == name } }
    func needs(_ name: String) -> [String] {
        Array(Set((report?.references ?? []).filter { $0.skill == name }.map(\.name))).sorted()
    }
    func retire(_ name: String) { retiring = RetireModel(name: name, policy: policy, home: home) }

    var rows: [ResourceReport.Skill] {
        (report?.skills ?? []).filter { row in
            switch filter {
            case .issues: if !row.conflict && !row.collision && !["variant", "unchecked"].contains(row.duplicate) && row.status != "dangling" { return false }
            case .duplicates: if row.duplicate != "copy" { return false }
            case .shared: if row.entries.count < 2 { return false }
            case .disabled: if row.status != "disabled" { return false }
            case .all: break
            }
            return query.isEmpty || ([row.name, row.source, row.target] + row.entries)
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    func refresh(codex: Bool = false, traces: Bool = false) async {
        stopped = false
        pendingTraces = pendingTraces || traces
        pendingProbe = pendingProbe || codex
        guard !loading else { pending = true; return }
        loading = true
        defer { loading = false }
        repeat {
            pending = false
            let request = pendingProbe
            pendingProbe = false
            let search = pendingTraces
            pendingTraces = false
            let reply = await Task.detached(priority: .utility) { [policy, home] in
                SkillCatalog.load(policy: policy, home: home, codex: request, traces: search)
            }.value
            if stopped { return }
            guard let reply, reply.status == 0,
                  let next = try? JSONDecoder().decode(ResourceReport.self, from: reply.data) else {
                // A policy can be atomically replaced. Retire old descriptors before
                // retrying, then recheck once to cover a write during the handoff.
                let firstFailure = !recovering
                if firstFailure || observer == nil {
                    recovering = true
                    watch(nil)
                }
                warning = "核对失败，已有清单可能过期。请检查资源配置和客户端后刷新。"
                if firstFailure && !request && observer != nil { pending = true }
                if pending { continue }
                return
            }
            let replace = recovering || stream == nil || report?.watch != next.watch
            recovering = false
            warning = ""
            if replace { watch(next.watch) }
            report = next
        } while pending
    }

    func stop() {
        stopped = true
        pendingProbe = false
        recovering = false
        cancelWatch()
    }

    private func cancelWatch() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        direct.forEach { $0.cancel() }
        direct.removeAll()
    }

    private func watch(_ paths: [String]?) {
        cancelWatch()
        let file = policy ?? SkillCatalog.policyPath
        let urls = paths.map { $0 + [file] } ?? [URL(fileURLWithPath: file).deletingLastPathComponent().path]
        if let events = FSEventStreamCreate(nil, { _, _, _, _, _, _ in
            NotificationCenter.default.post(name: inventoryChanged, object: nil)
        }, nil, urls as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)) {
            FSEventStreamSetDispatchQueue(events, .main)
            if FSEventStreamStart(events) {
                stream = events
            } else {
                FSEventStreamInvalidate(events)
                FSEventStreamRelease(events)
            }
        }
        // Restricted sessions can deny access to fseventsd. Watch top-level changes only.
        if stream == nil {
            for path in urls.prefix(64) {
                let fd = open(path, O_EVTONLY | O_CLOEXEC)
                guard fd >= 0 else { continue }
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                    eventMask: [.write, .delete, .rename, .revoke], queue: .main)
                source.setCancelHandler { close(fd) }
                source.setEventHandler { NotificationCenter.default.post(name: inventoryChanged, object: nil) }
                direct.append(source)
                source.resume()
            }
            warning = direct.count == urls.count ? "仅监听入口变化，子目录内容请手动刷新。" : "自动刷新受限，请手动刷新。"
        }
        guard stream != nil || !direct.isEmpty else {
            warning = "没有可监听的入口，请恢复配置后手动刷新。"
            return
        }
        observer = NotificationCenter.default.addObserver(forName: inventoryChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                await self.refresh()
            }
        }
    }
}

struct ResourcePage: View {
    @ObservedObject var model: ResourceModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("技能与来源").font(.title2.bold())
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise") { Task { await model.refresh(traces: true) } }
                Button("核对 Codex") { Task { await model.refresh(codex: true) } }.buttonStyle(.borderedProminent)
            }.disabled(model.loading)
            if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.orange) }
            if let report = model.report {
                HStack {
                    Text("入口文件 \(report.definitions)   ·   独立副本 \(report.copies) 组   ·   断链 \(report.skills.filter { $0.status == "dangling" }.count)")
                    Spacer()
                    Text("Codex 启用 " + (report.enabled.map(String.init) ?? "未核对") + "   ·   重复启用 " + (report.collisions.map { String($0.count) } ?? "未核对"))
                        .foregroundStyle(report.collisions?.isEmpty == false ? Color.red : Color.primary)
                }.monospacedDigit()
                if report.unchecked > 0 {
                    Text("有 \(report.unchecked) 个目录未完成比对，请查看提示。").foregroundStyle(.orange)
                }
                if let retired = report.retired, !retired.isEmpty {
                    HStack {
                        Text("退役名单").foregroundStyle(.secondary)
                        ForEach(retired.keys.sorted(), id: \.self) { name in
                            let left = retired[name]!
                            Button(name + (left.bodies + left.references == 0 ? (report.unreadable?.isEmpty == false ? " 0 处，未查全" : " 已退役") : " 又出现 \(left.bodies + left.references) 处")) {
                                model.retire(name)
                            }.foregroundStyle(left.bodies + left.references == 0 ? Color.secondary : Color.red)
                        }
                    }
                }
                if let missed = report.unreadable, !missed.isEmpty {
                    Text("有 \(missed.count) 个位置没有权限或未下载，没有查到。").foregroundStyle(.orange).help(missed.joined(separator: "\n"))
                }
                HStack {
                    Picker("筛选", selection: $model.filter) {
                        ForEach(ResourceModel.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    TextField("搜索技能、来源或路径", text: $model.query).textFieldStyle(.roundedBorder).frame(width: 215)
                }
                let rows = model.rows
                Text("显示 \(rows.count) / \(report.skills.count) 项（合并共享链接）").foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(rows.filter { $0.package == nil }, id: \.target) { row in
                            item(row, report)
                            Divider()
                        }
                        // Plugins and system bundles are managed whole.
                        let bundles = Dictionary(grouping: rows.filter { $0.package != nil }, by: { $0.package! })
                        ForEach(bundles.keys.sorted(), id: \.self) { name in
                            DisclosureGroup {
                                ForEach(bundles[name]!, id: \.target) { item($0, report) }
                            } label: {
                                Text("插件 " + name).fontWeight(.medium)
                                Text("\(bundles[name]!.count) 个技能").foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                    }.padding(10)
                }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                DisclosureGroup("上次对比与提示") {
                    ScrollView {
                        Text((report.alerts + (report.added ?? []).map { "+ " + $0 } +
                              (report.changed ?? []).map { "~ " + $0 } + (report.removed ?? []).map { "− " + $0 })
                             .joined(separator: "\n")).textSelection(.enabled)
                    }.frame(maxHeight: 90)
                }
            }
            Spacer(minLength: 0)
        }.task { await model.refresh(traces: true) }
        .sheet(isPresented: Binding(get: { model.retiring != nil }, set: { if !$0 { model.retiring = nil } })) {
            if let retiring = model.retiring {
                RetireSheet(model: retiring) {
                    model.retiring = nil
                    Task { await model.refresh(traces: true) }
                }
            }
        }
    }

    private func item(_ row: ResourceReport.Skill, _ report: ResourceReport) -> some View {
        let users = model.users(row.name), callers = model.callers(row.name), needs = model.needs(row.name)
        let installed = row.entries.contains { report.records[$0]?.lock_hint != nil }
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text("正本   " + row.target).textSelection(.enabled)
                ForEach(row.entries, id: \.self) { key in
                    if let entry = report.records[key] {
                        Text(key + (row.disabled.contains(key) ? " · 已停用" : "") + "   " + entry.path)
                        if let hint = entry.lock_hint { Text("安装记录 · " + hint) }
                    }
                }
                ForEach((report.places?[row.name] ?? []).filter { place in
                    row.package == nil && place + "/SKILL.md" != row.target
                        && !row.entries.contains { report.records[$0]?.path == place }
                }, id: \.self) { Text("另有一处   " + $0).textSelection(.enabled) }
                if row.package == nil {
                    if !needs.isEmpty { Text("它会调用   " + needs.joined(separator: "、")) }
                    ForEach(callers, id: \.self) { Text("被引用   " + $0.path + "\n" + $0.text).textSelection(.enabled) }
                }
                HStack {
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.target)])
                    }
                    if row.package == nil { Button("退役…") { model.retire(row.name) } }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(row.name).fontWeight(.medium)
                if row.conflict || row.duplicate == "variant" { Text("同名异版").foregroundStyle(.orange) }
                if row.package == nil {
                    Text(users.joined(separator: "、")).foregroundStyle(.secondary)
                    if !callers.isEmpty { Text("被引用 \(Set(callers.map(\.path)).count)").foregroundStyle(.secondary) }
                    if row.source != "personal" && !installed && row.status != "dangling" { Text("正本不在 skills 仓库").foregroundStyle(.orange) }
                }
                Spacer()
                if row.duplicate == "copy" { Text("独立副本").foregroundStyle(.orange) }
                if row.duplicate == "unchecked" { Text("未比对").foregroundStyle(.orange) }
                if row.collision { Text("重复启用").foregroundStyle(.red) }
                Text(["active":"Codex 启用","unknown":"未核实","disabled":"已停用","dangling":"断链","unmapped":"未登记启用"][row.status] ?? "未核实")
            }.padding(.vertical, 4)
        }
    }
}
