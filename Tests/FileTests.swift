import SwiftUI

@MainActor func testFileProtection() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let policy = home.appendingPathComponent("Library/Application Support/MacHost/file-protection.json")
    try fm.createDirectory(at: policy.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let source = home.appendingPathComponent("Source A")
    let archive = home.appendingPathComponent("Archive")
    for dir in [source, archive] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data("sample".utf8).write(to: dir.appendingPathComponent("file"))
    }
    let model = FileProtectionModel(defaults: defaults)
    let json = #"{"primary":["~/Source A"],"recovery":["~/missing"],"rules":["~/Archive"]}"#
    try Data(json.utf8).write(to: policy)
    model.watch([source.path, source.path])
    expect(FileProtectionModel(defaults: defaults).watched.count == 1, "关注去重并保留")
    await model.refresh(home: home.path)
    expect(model.rules.map(\.source) == [.primary, .recovery, .rules], "三种静态规则来源")
    expect(model.rules.allSatisfy { $0.accessLabel == "未核验" }, "加载清单不探测目标")
    expect(model.rules[0].matches("source", .primary) && !model.rules[0].matches("", .watch), "路径搜索和来源筛选")
    await model.refresh(home: home.path, inspect: true)
    expect(model.rules.map(\.accessLabel) == ["可写", "路径不存在", "可写"], "仅检查当前进程权限")
    expect(model.watched.first?.accessLabel == "可写", "关注也检查")
    expect(!FileCoverage(model.rules).enabled && FileCoverage(model.rules).total == 3, "缺失路径仍计入分母")
    expect(!FileCoverage([]).enabled && !FileCoverage(model.watched).enabled, "空清单和关注不能启用")
    var sample = model.rules[0]
    expect(sample.seal != .verified, "用户目录不能证明系统封存")
    sample.seal = .verified
    expect(FileCoverage([sample]).enabled, "全部通过才启用")
    expect(!FileCoverage([sample, model.rules[1]]).enabled, "缺失目标不能启用")
    expect(NativeSeal.inspect("/private/tmp/../tmp") == .unknown, "拒绝相对路径分量")
    expect(NativeSeal.inspect("/private/tmp") != .verified, "公共目录不是封存目录")
    let view = VStack(alignment: .leading, spacing: 13) {
        DashboardPicker(model: model)
        FileProtectionPage(model: model)
    }.frame(width: 860, height: 560).padding(20).background(Color.white)
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
    host.layoutSubtreeIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
        fatalError("文件保护页离屏渲染失败")
    }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    guard let bytes = bitmap.cgImage?.dataProvider?.data else { fatalError("缺少图像") }
    expect(Set(bytes as Data).count > 32, "文件保护页非空白")
    try bitmap.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: ".build/file-protection.png"))
    func picker(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl, control.segmentCount == 3 { return control }
        for child in view.subviews {
            if let control = picker(in: child) { return control }
        }
        return nil
    }
    guard let navigation = picker(in: host) else { fatalError("缺少包含资源管理的三段导航") }
    expect(model.showingFiles && navigation.selectedSegment == 0, "默认打开文件保护")
    for index in [1, 2, 0] {
        navigation.selectedSegment = index
        expect(navigation.sendAction(navigation.action, to: navigation.target), "分段操作已发送")
        expect(model.section == [.files, .overview, .resources][index], "页面选择与资源管理切换")
    }
    let inventory = home.appending(path: "skills.json")
    let skillRoot = home.appending(path: "Skills")
    let skillDir = skillRoot.appending(path: "sample")
    try fm.createDirectory(at: skillDir, withIntermediateDirectories: true)
    try Data("test".utf8).write(to: skillDir.appending(path: "SKILL.md"))
    let resources = ResourceModel(policy: inventory.path)
    await resources.refresh()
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
    resources.stop()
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
    model.remove(source.path)
    expect(FileProtectionModel(defaults: defaults).watched.isEmpty && model.rules.count == 3, "取消关注保留规则")
    try Data("{}".utf8).write(to: policy)
    await model.refresh(home: home.path)
    expect(model.rules.isEmpty && model.issue != nil, "无效规则不能保留过期状态")
    expect(ArchiveCheck.run(source, source).contains("未核验"), "拒绝相同目录")
    let ok = #"["current",true,true]"#
    func report(_ code: Int32, _ text: String) -> String {
        ArchiveCheck.summary(.init(status: code, data: Data(text.utf8)), request: "current")
    }
    expect(report(0, ok).contains("符合本次权限基线"), "仅报告本次核验范围")
    expect(report(0, #"["current",true,false]"#).contains("上层路径未受保护"), "路径风险独立显示")
    expect(report(0, #"["current",false,true]"#).contains("副本权限未达标"), "副本权限独立显示")
    expect(report(1, ok).contains("退出码 1"), "解释器失败")
    expect(ArchiveCheck.summary(nil, request: "current").contains("启动"), "工具不可用")
    expect(ArchiveCheck.summary(nil, request: "current", timedOut: true).contains("超时"), "超时")
    for text in [ok + ok, "SpinLab｜封存副本 字节一致，符合 root 只读基线｜整库 未核验。",
                 #"["old",true,true]"#, #"["current",1,true]"#, #"["current"]"#,
                 #"["current",true]"#, #"["current",true,true,false]"#] {
        expect(report(0, text).hasPrefix("未核验"), "拒绝错误请求、类型或字段数量")
    }
    expect(report(3, ok).hasPrefix("未核验"), "失败状态不能携带成功报告")
    let equal = ArchiveCheck.run(source, archive)
    expect(equal.hasPrefix("未通过") && equal.contains("字节一致"), "内容相同但未保护不能报通过")
    try Data("changed".utf8).write(to: archive.appendingPathComponent("file"))
    expect(ArchiveCheck.run(source, archive).contains("读取失败或副本不符"), "内容不一致")
}

func testViewerInstall() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let app = home.appending(path: "MacHost.app")
    func install(_ running: Bool = false) throws -> Bool {
        try ViewerInstall.publish(to: app, running: running)
    }
    let first = try install()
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
    let extra = app.appending(path: "notes")
    try Data("keep".utf8).write(to: extra)
    do { _ = try install(); fatalError("不应覆盖陌生内容") }
    catch ViewerInstall.Failure.unsafeDestination {}
    expect(fm.fileExists(atPath: extra.path), "保留额外文件")
}
