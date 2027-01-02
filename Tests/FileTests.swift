import SwiftUI

@MainActor func testFileProtection() async throws {
    let fm = FileManager.default
    let home = URL(fileURLWithPath: String(cString: realpath(fm.temporaryDirectory.path, nil))).appendingPathComponent(UUID().uuidString)
    let list = home.appendingPathComponent("folders.json")
    defer { try? fm.removeItem(at: home) }
    let archive = home.appendingPathComponent("Archive")
    let model = FileProtectionModel()
    await model.refresh(list: list.path)
    expect(!model.locked && model.title.contains("没有安装"), "没有清单不能显示已锁好")
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    try Data("sample".utf8).write(to: archive.appendingPathComponent("file"))
    try JSONEncoder().encode([archive.path, home.path + "/missing"]).write(to: list)
    await model.refresh(list: list.path)
    expect(!model.locked && model.folders.count == 2, "普通文件夹和不存在的文件夹都不能显示已锁好")
    expect(model.folders[0].report.waiting.count == 2 && model.folders[1].report.failed.count == 1, "分别说明原因")
    let evidence = home.appending(path: ".local/share/agent-guard")
    try fm.createDirectory(at: evidence, withIntermediateDirectories: true)
    try Data("2026-01-01T00:00:00Z observe pid=2\n".utf8).write(to: evidence.appending(path: "desktop.log"))
    try Data("2026-01-01T00:00:01Z claude\n".utf8).write(to: evidence.appending(path: "denials.log"))
    await model.refresh(list: list.path, home: home)
    for (link, destination) in [(".codex-api/hooks.json", ".codex/hooks.json"),
                                (".claude/settings.json", "dotfiles/claude/.claude/settings.json"),
                                (".gemini/settings.json", "other.json")] {
        let target = home.appending(path: destination)
        let config = home.appending(path: link)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"command":"agent-guard/guard.py"}"#.utf8).write(to: target)
        try fm.createSymbolicLink(at: config, withDestinationURL: target)
    }
    await model.refresh(list: list.path, home: home)
    let rows = model.protections
    expect(rows.contains { $0.contains("Codex、Codex API、Claude") && !$0.contains("Gemini") },
           "共享 Hook 和个人配置链接必须显示，未知链接不能当接入")
    expect(rows.contains { $0.contains("claude") && $0.contains("00:00:01") }, "显示拒绝记录")
    expect(!rows.contains { $0.contains("observe") }, "观察不等于拦截")
    expect(rows.contains { $0.contains("agent-isolated") && $0.contains("未安装") }, "缺少入口不能报已安装")
    if let snap = model.snapshot {
        expect(snap.agentGuard.wiredClients == ["Codex", "Codex API", "Claude"], "结构化快照记录已接入客户端")
        expect(!snap.agentGuard.recentDenials.isEmpty, "结构化快照记录最近拒绝")
        expect(!snap.isolatedToolInstalled, "结构化快照记录隔离工具状态")
    } else {
        expect(false, "刷新后应包含结构化快照")
    }
    try Data("2026-01-01T00:00:02Z codex\n".utf8).write(to: evidence.appending(path: "denials.log"))
    await model.refresh(list: list.path, home: home)
    expect(model.protections.contains { $0.contains("00:00:02Z codex") }, "停留在文件页刷新也更新记录")

    let nav = AppNavigation()
    expect(nav.section == .home, "默认打开首页")
    expect(StorageTab.allCases == [.overview, .development, .tidy], "空间与文件合并为空间与位置、开发占用、自动整理")
    expect(nav.storageTab == .overview, "空间与文件默认打开空间与位置")
    for target in AppSection.allCases {
        nav.section = target
        expect(nav.section == target, "导航可切换到 \(target.title)")
    }

    let localFilesHost = NSHostingView(rootView: LocalFilesPage(tab: .constant(.overview), active: true).frame(width: 860, height: 640).padding(20).background(Tone.canvas))
    localFilesHost.frame = CGRect(x: 0, y: 0, width: 900, height: 680)
    localFilesHost.layoutSubtreeIfNeeded()
    guard let localBitmap = localFilesHost.bitmapImageRepForCachingDisplay(in: localFilesHost.bounds) else {
        fatalError("空间与文件页离屏渲染失败")
    }
    localFilesHost.cacheDisplay(in: localFilesHost.bounds, to: localBitmap)
    guard let localBytes = localBitmap.cgImage?.dataProvider?.data else { fatalError("缺少空间与文件图像") }
    expect(Set(localBytes as Data).count > 32, "空间与文件页非空白")
    try localBitmap.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/local-files.png"))

    let sampleOps = Operations(rows: [
        .init(group: "后台任务", title: "桌面应用保护", detail: "local.desktop-guard", state: "正在运行", purpose: "检查新打开的桌面应用", trigger: "加载时、保活"),
        .init(group: "后台任务", title: "自动整理", detail: "local.workspace-tidy", state: "上次失败", purpose: "每天整理工作区", trigger: "每天 10:30"),
        .init(group: "AI Hooks", title: "命令护栏", detail: "~/.claude/settings.json", state: "已配置", purpose: "拦截危险命令", trigger: "工具调用前")
    ], warnings: [], changes: ["新增 · 命令护栏"])
    let browserHost = NSHostingView(rootView: AutomationBrowser(report: sampleOps, group: .constant(""), search: .constant(""), applying: false) { _, _, _ in }
        .frame(width: 860, height: 480).padding(20).background(Tone.canvas))
    browserHost.frame = CGRect(x: 0, y: 0, width: 900, height: 520)
    browserHost.layoutSubtreeIfNeeded()
    guard let browserBitmap = browserHost.bitmapImageRepForCachingDisplay(in: browserHost.bounds) else {
        fatalError("自动化浏览页离屏渲染失败")
    }
    browserHost.cacheDisplay(in: browserHost.bounds, to: browserBitmap)
    guard let browserBytes = browserBitmap.cgImage?.dataProvider?.data else { fatalError("缺少自动化浏览图像") }
    expect(Set(browserBytes as Data).count > 32, "自动化浏览页非空白")
    try browserBitmap.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/automation-browser.png"))

    let view = FileProtectionPage(model: model).frame(width: 860, height: 640).padding(20).background(Tone.canvas)
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(x: 0, y: 0, width: 900, height: 680)
    host.layoutSubtreeIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        fatalError("文件保护页离屏渲染失败")
    }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    guard let bytes = bitmap.cgImage?.dataProvider?.data else { fatalError("缺少图像") }
    expect(Set(bytes as Data).count > 32, "文件保护页非空白")
    try bitmap.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/file-protection.png"))

    let dragWindow = DesktopCardWindow(
        contentRect: NSRect(x: 0, y: 0, width: 356, height: 360),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    expect(dragWindow.canBecomeKey && dragWindow.canBecomeMain, "桌面小卡片窗口应可成为 Key 窗口以支持拖动")
    expect(DesktopCardController.desktopLevel == NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1),
           "桌面小卡片应默认位于桌面图标之上、普通窗口之下")

    let card = DesktopCardView(
        status: DiskStatus(title: "已启用", detail: "允许受控任务启动", free: 142_800_000_000, verified: true, caution: false),
        overview: nil,
        failedJobs: ["本机文件统计"],
        files: model,
        resources: ResourceModel(policy: home.appending(path: "skills.json").path, home: home.path),
        summary: HomeSummary(store: LocalStore(root: home)),
        onDesktop: true,
        onRefresh: {},
        onOpen: { _ in },
        onToggleLayer: {},
        onHide: {}
    ).padding(20).background(Color(white: 0.90))
    let cardHost = NSHostingView(rootView: card)
    let cardSize = cardHost.fittingSize
    cardHost.frame = CGRect(origin: .zero, size: CGSize(width: max(cardSize.width, 396), height: max(cardSize.height, 400)))
    cardHost.layoutSubtreeIfNeeded()
    guard let cardBitmap = cardHost.bitmapImageRepForCachingDisplay(in: cardHost.bounds) else {
        fatalError("桌面小卡片离屏渲染失败")
    }
    cardHost.cacheDisplay(in: cardHost.bounds, to: cardBitmap)
    guard let cardBytes = cardBitmap.cgImage?.dataProvider?.data else { fatalError("缺少小卡片图像") }
    expect(Set(cardBytes as Data).count > 32, "桌面小卡片非空白")
    try cardBitmap.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/desktop-card.png"))

    let ops = NSHostingView(rootView: OperationsPage().frame(width: 860, height: 520))
    ops.frame = CGRect(x: 0, y: 0, width: 860, height: 520)
    ops.layoutSubtreeIfNeeded()
    func picker(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl, control.segmentCount >= 3 { return control }
        for child in view.subviews {
            if let control = picker(in: child) { return control }
        }
        return nil
    }
    let tabs = picker(in: ops)
    expect(tabs?.segmentCount == 3 && (0..<3).compactMap { tabs?.label(forSegment: $0) } == ["脚本管理", "开发环境", "换机核对"],
           "运维页提供脚本管理、开发环境和换机核对三个入口")
    let store = LocalStore(root: home)
    try fm.createDirectory(at: store.tidy, withIntermediateDirectories: true)
    expect(try! store.switches().isEmpty, "旧安装默认沿用现有规则")
    for (key, _) in LocalStore.rules { _ = try store.set(key, false) }
    expect(try! store.switches().values.filter { !$0 }.count == 9, "开关相互独立并落盘")
    try Data("null".utf8).write(to: store.settings)
    expect((try? store.set("sessions", true)) == nil, "损坏的设置不可覆盖")
    let log = store.tidy.appending(path: "log.jsonl")
    let record = #"{"time":1,"applied":false,"freed":2,"removed":["sample"],"errors":[]}"#
    try Data((record + "\n").utf8).write(to: log)
    expect(try! store.history().first?.applied == false, "历史预览不算已清理")
    let missing = HomeSummary(store: store)
    expect(missing.locations == "待核实" && missing.growth == "待核实", "没有文件统计时不能显示零")
    let stats = home.appending(path: "MacHost/files.json")
    try fm.createDirectory(at: stats.deletingLastPathComponent(), withIntermediateDirectories: true)
    let sample = #"{"time":2,"start":1,"count":20,"threshold":10,"skipped":1,"issues":["a","b"],"growth":[]}"#
    try Data(sample.utf8).write(to: stats)
    let summary = HomeSummary(store: store)
    expect(summary.locations == "2 组" && summary.growth == "0 组", "首页区分文件位置提示与增长记录")
    expect(summary.tidy == "仅预览", "首页不得把预览写成已清理")
    try Data(record.replacingOccurrences(of: "false", with: "true").utf8).write(to: log)
    expect(HomeSummary(store: store).tidy == "已执行", "首页标明实际执行")
    let mixed = FileReport(time: 1, start: 1, count: 1, threshold: 10, skipped: 0,
                           issues: ["~/.zprofile  →  ~/dotfiles", "~/.local/bin/demo  →  ~/dotfiles",
                                    "~/Library/LaunchAgents/demo.plist  →  ~/dotfiles",
                                    "~/Desktop/demo 下 2 项  →  ~/Downloads/scripts", "~/Downloads/a.py  →  ~/Downloads/scripts"], growth: [], free: nil, best: nil, unattributed: nil)
    let partial = FileReport(time: 2, start: 1, count: 1, threshold: 10, skipped: 1,
                             issues: [], growth: [], free: 145, best: 127, unattributed: nil)
    expect(partial.spaceSummary?.contains("统计时可用") == true && partial.spaceSummary?.contains("当前可用") == false,
           "部分读取时的空间摘要应标注为统计时可用")
    expect(partial.spaceSummary?.contains("读取范围与起点不同") == true, "部分读取时不显示虚假空间差额")
    let full = FileReport(time: 2, start: 1, count: 1, threshold: 10, skipped: 0,
                          issues: [], growth: [], free: 120_000_000_000, best: 130_000_000_000, unattributed: 1_000_000_000)
    expect(full.spaceSummary?.contains("统计时可用") == true && full.spaceSummary?.contains("当前可用") == false,
           "完整读取时的空间摘要应标注为统计时可用")
    expect(mixed.spaceSummary == nil, "兼容没有空间信息的旧统计")
    let baselineSample = #"{"time":5,"start":5,"count":20,"threshold":10,"skipped":0,"issues":[],"growth":[]}"#
    try Data(baselineSample.utf8).write(to: stats)
    expect(HomeSummary(store: store).growth == "基线起点", "起点与统计时间相同时显示基线起点")
    store.recordScanError("统计超时", at: 10)
    expect(HomeSummary(store: store).activeScanError?.reason == "统计超时", "晚于上次统计的失败原因应显示")
    let newerSample = #"{"time":12,"start":5,"count":20,"threshold":10,"skipped":0,"issues":[],"growth":[]}"#
    try Data(newerSample.utf8).write(to: stats)
    expect(HomeSummary(store: store).activeScanError == nil, "有更新的成功统计后不再显示旧失败")
    store.recordScanError(nil)
    expect(!fm.fileExists(atPath: store.scanErrorURL.path), "成功后应清除失败记录文件")
    expect(mixed.locationHints.map { String($0.prefix(2)) } == ["配置", "命令", "启动", "整组", "源码"],
           "位置提示按来源区分，混合目录不直接建议整体迁走")
    let inventory = home.appending(path: "skills.json")
    let skillRoot = home.appending(path: "Skills")
    let skillDir = skillRoot.appending(path: "sample")
    try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
    try Data("test".utf8).write(to: skillDir.appending(path: "SKILL.md"))
    let resources = ResourceModel(policy: inventory.path, home: home.path)
    await resources.refresh()
    expect(resources.conflictSummary == "待核实", "技能不可读不显示零冲突")
    expect(!resources.warning.isEmpty && resources.report == nil, "配置缺失不能显示成功")
    try JSONSerialization.data(withJSONObject: ["roots": ["client": skillRoot.path]])
        .write(to: inventory)
    for _ in 0..<50 {
        if resources.report != nil { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    expect(resources.report != nil, "配置恢复后从父目录事件重新加载")
    expect(resources.rows.count == 1 && resources.report?.enabled == nil, "预览不推断启用数")
    resources.filter = .duplicates
    expect(resources.rows.isEmpty, "单个入口无独立副本")
    resources.filter = .all
    resources.query = "CLIENT"
    expect(resources.rows.first?.name == "sample", "按入口搜索正本")
    try fm.createSymbolicLink(at: skillRoot.appending(path: "broken"), withDestinationURL: home.appending(path: "gone"))
    for _ in 0..<50 {
        if resources.rows.count == 2 { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    resources.filter = .issues
    expect(resources.rows.first?.status == "dangling", "新断链触发页面更新")
    resources.filter = .all
    let page = NSHostingView(rootView: ResourcePage(model: resources).frame(width: 860, height: 510).background(Color.white))
    page.frame = CGRect(x: 0, y: 0, width: 860, height: 510)
    page.layoutSubtreeIfNeeded()
    let rendered = page.bitmapImageRepForCachingDisplay(in: page.bounds)!
    page.cacheDisplay(in: page.bounds, to: rendered)
    try rendered.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/resources.png"))
    expect(resources.conflictSummary == "0 组", "断链单独统计，不计入同名冲突")
    let second = home.appending(path: "Other/sample")
    try fm.createDirectory(at: second, withIntermediateDirectories: true)
    try Data("different".utf8).write(to: second.appending(path: "SKILL.md"))
    try JSONSerialization.data(withJSONObject: ["roots": ["client": skillRoot.path, "other": second.deletingLastPathComponent().path]])
        .write(to: inventory, options: .atomic)
    await resources.refresh()
    // A file event may already be refreshing the old policy. Wait for both roots.
    for _ in 0..<50 {
        if resources.report?.skills.count == 3 { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    resources.query = "missing"
    expect(resources.conflictSummary == "1 组", "同名异版按名称计一组，不受搜索框影响")
    let homeNav = AppNavigation()
    let homeModel = Model()
    let homeView = HomePage(nav: homeNav, files: model, resources: resources, model: homeModel, summary: summary)
    let preview = NSHostingView(rootView: homeView.frame(width: 860, height: 600).padding(20).background(Tone.canvas))
    preview.frame = CGRect(x: 0, y: 0, width: 900, height: 640)
    preview.layoutSubtreeIfNeeded()
    let bitmapHome = preview.bitmapImageRepForCachingDisplay(in: preview.bounds)!
    preview.cacheDisplay(in: preview.bounds, to: bitmapHome)
    try bitmapHome.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/home.png"))
    resources.query = ""
    resources.filter = .issues
    resources.clientFilter = .all
    expect(resources.rows.filter { $0.name == "sample" }.count == 2, "详情能看到冲突的两份技能")
    expect(resources.count(for: .all) == resources.report?.skills.count, "多客户端筛选全部计数一致")
    expect(ResourceModel.ClientFilter.allCases.map(\.rawValue) == ["全部", "Claude", "Codex", "agy", "Gemini", "OpenCode"],
           "AI 技能页支持全部五个客户端筛选")
    resources.stop()
    try Data("{".utf8).write(to: inventory, options: .atomic)
    await resources.refresh()
    for _ in 0..<50 {
        if !resources.loading { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    expect(resources.report != nil && !resources.warning.isEmpty && resources.conflictSummary == "待核实",
           "详情可保留旧清单，首页不得显示过期冲突数")
    resources.stop()
    try await testRetirePage(home: home.appending(path: "Person"))
    try Data("{".utf8).write(to: inventory, options: .atomic)
    let repaired = ResourceModel(policy: inventory.path)
    await repaired.refresh()
    expect(!repaired.warning.isEmpty && repaired.report == nil, "拒绝损坏的初始配置")
    try JSONSerialization.data(withJSONObject: ["roots": ["client": skillRoot.path]])
        .write(to: inventory, options: .atomic)
    for _ in 0..<50 {
        if repaired.report != nil { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    expect(repaired.rows.count == 2, "原子替换损坏配置后恢复，无需旧监听器")
    repaired.stop()
}

/// Plain files in a disposable home folder: list, wording, confirmation, zero, and a later return.
@MainActor func testRetirePage(home: URL) async throws {
    let fm = FileManager.default
    func write(_ name: String, _ text: String) throws {
        let file = home.appending(path: name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    try write(".codex/skills/handoff/SKILL.md", "body")
    try write(".claude/skills/planner/SKILL.md", "First run `handoff`.\nKeep.\n")
    let policy = home.appending(path: "machost/resources.json")
    try write("machost/resources.json", "{\"roots\":{\"codex\":\"\(home.path)/.codex/skills\"}}")
    let page = ResourceModel(policy: policy.path, home: home.path)
    await page.refresh(traces: true)
    expect(page.users("handoff") == ["Codex"] && page.needs("planner") == ["handoff"], "现查谁在用和技能依赖")
    expect(page.callers("handoff").map(\.skill) == ["planner"], "退役前能看到引用它的技能")
    page.stop()
    let model = RetireModel(name: "handoff", policy: policy.path, home: home.path)
    await model.trace()
    expect(model.plan?.bodies.count == 1 && model.lines == ["First run `handoff`."], "列出本体和要改写的引用")
    expect(!model.ready, "引用没有改写时不能确认")
    model.edits["First run `handoff`."] = ""
    expect(model.ready, "改写后可以确认")
    let sheet = NSHostingView(rootView: RetireSheet(model: model, close: {}).background(Color.white))
    sheet.frame = CGRect(x: 0, y: 0, width: 780, height: 600)
    sheet.layoutSubtreeIfNeeded()
    let image = sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds)!
    sheet.cacheDisplay(in: sheet.bounds, to: image)
    try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/retire.png"))
    await model.confirm()
    expect(model.plan?.state == "retired" && model.plan?.clean == true, "一次确认后本体和引用都是 0：" + model.warning)
    try write(".codex/skills/handoff/SKILL.md", "back")
    await page.refresh(traces: true)
    expect(page.report?.retired?["handoff"]?.bodies == 1, "再次出现时能报出来")
    page.stop()
}

func testViewerInstall() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let app = home.appending(path: "MacHost.app")
    let config = home.appending(path: "signer")
    expect(try! ViewerInstall.identity(at: config) == "-", "未配置证书时兼容临时签名")
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    try Data("invalid".utf8).write(to: config)
    do { _ = try ViewerInstall.identity(at: config); fatalError("配置损坏不能静默降级") }
    catch ViewerInstall.Failure.signing {}
    let fingerprint = String(repeating: "0", count: 40)
    try Data((fingerprint + "\n").utf8).write(to: config)
    expect(try! ViewerInstall.identity(at: config) == fingerprint, "读取完整证书指纹")
    try fm.removeItem(at: config)
    func install(_ running: Bool = false) throws -> Bool {
        try ViewerInstall.publish(to: app, running: running)
    }
    let first = try install()
    expect(try! ViewerInstall.Signature(app).adhoc, "识别旧版临时签名")
    do { _ = try ViewerInstall.publish(to: app, identity: fingerprint, running: false); fatalError("找不到签名不能覆盖") }
    catch ViewerInstall.Failure.signing {}
    let again = try install(true)
    expect(first && !again, "首次安装后相同版本无需替换")
    let info = app.appending(path: "Contents/Info.plist")
    try (Data(contentsOf: info) + Data("\n".utf8)).write(to: info)
    expect(SystemTool.run(["/usr/bin/codesign", "--force", "--sign", "-", app.path], timeout: 10)?.status == 0, "合成旧版签名")
    let old = try Data(contentsOf: info)
    do { _ = try install(true); fatalError("不应替换运行中的应用") }
    catch ViewerInstall.Failure.running {}
    do { _ = try ViewerInstall.publish(to: app, running: false, verify: { _ in false }); fatalError("复核失败") }
    catch ViewerInstall.Failure.verify {}
    expect(try! Data(contentsOf: info) == old, "复核失败恢复旧版")
    expect(try! install(), "更新旧版")
    expect(try! fm.contentsOfDirectory(atPath: home.path) == ["MacHost.app"], "只留一个应用")
    if let signer = ProcessInfo.processInfo.environment["MACHOST_TEST_SIGNER"] {
        try Data(signer.utf8).write(to: config)
        let identity = try ViewerInstall.identity(at: config)
        func migrate() throws -> Bool {
            try ViewerInstall.publish(to: app, identity: identity, running: false)
        }
        expect(try! migrate(), "从临时签名迁移")
        expect(try! !ViewerInstall.Signature(app).adhoc, "证书签名")
        do { _ = try install(); fatalError("不可降回临时签名") }
        catch ViewerInstall.Failure.signing {}
        try old.write(to: info)
        expect(SystemTool.run(["/usr/bin/codesign", "--force", "--sign", identity, app.path],
                              timeout: 10)?.status == 0, "同证书签署不同版本")
        expect(try! migrate(), "沿用证书更新")
        expect(try! !migrate(), "证书签名相同版本不重复安装")
    }
    let extra = app.appending(path: "notes")
    try Data("keep".utf8).write(to: extra)
    do { _ = try install(); fatalError("不应覆盖陌生内容") }
    catch ViewerInstall.Failure.unsafeDestination {}
    expect(fm.fileExists(atPath: extra.path), "保留额外文件")
}
