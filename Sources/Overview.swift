import Foundation

// Personal descriptions live outside the repository. They never supply commands.
struct Note: Decodable {
    let name: String
    let purpose: String
    let group: String?
    let pausedBatch: Bool?
    let historical: Bool?
    let manual: Bool?
    let script: String?
    let scriptOnly: Bool?

    static func decode(_ data: Data) throws -> [String: Note] {
        let notes = try JSONDecoder().decode([String: Note].self, from: data)
        guard notes.count <= 128, notes.allSatisfy({ key, note in
            Host.validLabel(key) && [note.name, note.purpose, note.group ?? "其他"].allSatisfy {
                !$0.isEmpty && $0.count <= 180 && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
        }) else { throw CocoaError(.fileReadCorruptFile) }
        return notes
    }

    static func load() throws -> [String: Note] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacHost/tasks.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size <= 131072 else { throw CocoaError(.fileReadCorruptFile) }
        return try decode(Data(contentsOf: url))
    }
}

enum JobState: String, CaseIterable {
    case running = "运行中", waiting = "等待触发", disabled = "已停用", history = "历史记录"
    case unloaded = "未加载", unknown = "待核实", manual = "手动工具"
}

struct Job: Identifiable {
    let id: String
    let note: Note?
    let agent: Agent?
    let activity: JobState
    var name: String { note?.name ?? agent?.label ?? id }
    var purpose: String { note?.purpose ?? "未登记用途" }
    var group: String { note?.group ?? agent?.source ?? "其他启动项" }

    init(id: String, note: Note?, agent: Agent?, missing: Bool = false, conflict: Bool = false) {
        self.id = id
        self.note = note
        self.agent = agent
        if conflict { activity = .unknown; return }
        switch agent?.state {
        case "运行中": activity = .running
        case "已加载 · 空闲", "等待启动", "等待中":
            activity = agent?.override == "已禁用" ? .disabled : .waiting
        case "未加载":
            if missing && note?.historical == true { activity = .history }
            else if missing { activity = .unknown }
            else { activity = agent?.override == "已禁用" ? .disabled : .unloaded }
        case nil where note?.manual == true: activity = .manual
        default: activity = .unknown
        }
    }

    var detail: String {
        guard let agent else { return activity == .manual ? "手动打开 · 未检查进程" : "未核实入口" }
        return [agent.source, agent.trigger, agent.override, agent.state, "上次退出 " + agent.lastExit].joined(separator: " · ")
    }
}

struct Overview {
    let host: Snapshot
    let jobs: [Job]
    let warnings: [String]
    let history: [SpacePoint]
    let hints: [String: String]
    func hint(_ process: LiveProcess) -> String {
        if let script = process.script { return hints[script] ?? "用途待核实" }
        if ["zsh", "bash", "sh", "fish"].contains(process.name) { return "命令行会话或内联命令" }
        return process.interpreter ? "解释器进程，具体用途未知" : "—"
    }
    var personal: [Job] { jobs.filter { $0.note != nil && $0.activity != .manual } }
    var summary: String {
        ([host.resources.description, host.heartbeat] + warnings + jobs.map {
            [$0.activity.rawValue, $0.name, $0.purpose, $0.detail].joined(separator: "  ")
        }).joined(separator: "\n")
    }

    static func sample(resources: Reading? = nil) -> Overview {
        let host = Host.sample(shared: true, resources: resources)
        var warnings = host.warnings
        let notes: [String: Note]
        do { notes = try Note.load() }
        catch { warnings.append("本机任务说明读取失败"); notes = [:] }
        let groups = Dictionary(grouping: host.agents, by: \.label)
        var jobs = host.agents.map { agent in
            let conflict = (groups[agent.label]?.count ?? 0) > 1
            if conflict { warnings.append("同名配置分别列出，无法归属的运行状态请核实") }
            return Job(id: agent.id, note: conflict ? nil : notes[agent.label], agent: agent, conflict: conflict)
        }
        let guardian = "local.machost.guardian"
        let deadline = ProcessInfo.processInfo.systemUptime + 0.6
        for key in notes.keys.sorted() where !host.agents.contains(where: { $0.label == key }) {
            let note = notes[key]
            if note?.scriptOnly == true { continue }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if note?.manual == true || remaining <= 0 {
                jobs.append(Job(id: key, note: note, agent: nil))
                continue
            }
            let system = key == guardian
            let domain = system ? "system" : "gui/\(getuid())"
            let (state, exit) = Host.status(Host.launchctl("print", domain + "/" + key, timeout: min(0.25, remaining)))
            let agent = Agent(id: key, label: key, override: system ? "系统服务" : "未见用户配置",
                              state: state, lastExit: exit, trigger: "触发未知", source: system ? "系统守护" : "历史标签")
            jobs.append(Job(id: key, note: note, agent: agent, missing: true))
        }
        let history = SpacePoint.sample()
        var hints = [String: String]()
        for note in notes.values {
            if let file = note.script {
                hints[file] = hints[file] == nil ? note.purpose : "同名脚本，用途待核实"
            }
        }
        return Overview(host: host, jobs: jobs.sorted {
            if $0.activity == $1.activity { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return JobState.allCases.firstIndex(of: $0.activity)! < JobState.allCases.firstIndex(of: $1.activity)!
        }, warnings: warnings, history: history, hints: hints)
    }
}
