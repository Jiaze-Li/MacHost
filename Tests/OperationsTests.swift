import Foundation

// A matching definition alone cannot prove a backup or a functioning service.
func testOperations() throws {
    func entry(_ title: String, _ version: String = "1", _ state: String = "已记录") -> Operations.Row {
        .init(group: "应用", title: title, detail: version, state: state)
    }
    let old = Operations(rows: [entry("same"), entry("changed"), entry("missing"), entry("unknown", "?", "待核实")],
                         warnings: ["来源未覆盖"], version: 1)
    let new = Operations(rows: [entry("changed", "2"), entry("new"), entry("same"), entry("unknown", "?", "待核实")],
                         warnings: [], version: 1)
    let decoded = try JSONDecoder().decode(Operations.self, from: JSONEncoder().encode(old))
    let result = try new.compare(decoded)
    let states = Dictionary(uniqueKeysWithValues: result.rows.map { ($0.title, $0.state) })
    expect(states == ["same":"一致", "changed":"有变化", "missing":"本机未见", "new":"本机新增", "unknown":"待核实"],
           "换机对比区分缺项、变化、新增、一致和未核实")
    expect(!result.warnings.isEmpty, "对比保留来源采集限制")
    expect(result.visible(group: "", search: "", differences: true).count == 4, "仅隐藏已一致记录，保留未核实")
    expect(result.visible(group: "应用", search: "CHANGED", differences: true).map(\.title) == ["changed"], "筛选结果保留目标应用")
    expect(result.visible(group: "配置", search: "", differences: false).isEmpty, "按来源筛选")
    let fixture = #"{"rows":[{"group":"用户启动项","title":"维护","state":"已停用","detail":"路径","purpose":"释放空间","trigger":"每天 10:30","result":"仅预览","actions":[{"action":"restore","token":"sample","detail":"下次登录生效"}]}],"warnings":[]}"#
    let scripts = try JSONDecoder().decode(Operations.self, from: Data(fixture.utf8))
    for term in ["释放空间", "每天", "已停用", "仅预览", "恢复"] {
        expect(scripts.visible(group: "", search: term, differences: false).count == 1, "脚本管理可筛选 " + term)
    }
    expect(scripts.visible(group: "", search: "sample", differences: false).isEmpty, "操作令牌不参与搜索")
    let check = Operations(rows: [entry("停用", "", "已禁用"), entry("同步", "", "已加载 · 脚本缺失"),
                                  entry("清理", "", "上次退出异常"), entry("备份", "", "链接断开")], warnings: [])
    expect(check.visible(group: "需要关注", search: "", differences: false).map(\.title) == ["同步", "清理", "备份"],
           "脚本异常可筛选，明确禁用本身不算错误")
    var filters = check
    filters.rows.append(entry("仍在运行", "", "已禁用 · 运行中"))
    filters.rows.append(entry("说明", "已禁用", "已配置"))
    expect(filters.visible(group: "已禁用", search: "", differences: false).map(\.title) == ["停用", "仍在运行"],
           "已禁用按状态筛选，包含仍在运行的禁用项，排除仅在说明中提到的项目")
    expect(filters.visible(group: "已禁用", search: "运行", differences: false).count == 1, "搜索只筛选当前分类")
    var inventory = scripts
    inventory.rows += [.init(group: "AI Hooks", title: "命令保护", detail: "", state: "已配置"),
                       .init(group: "其他来源", title: "示例", detail: "", state: "已禁用")]
    inventory.changes = ["新增 · 维护", "消失 · 旧入口"]
    expect(inventory.sources.map(\.name) == ["用户启动项", "AI Hooks", "其他来源"], "分组顺序稳定，保留新来源")
    expect(inventory.sources.map(\.count) == [1, 1, 1], "来源合计等于清单记录数")
    expect(inventory.shortcuts.map(\.count) == [3, 0, 1, 2], "概览包含零异常，历史变化不计入清单")
    inventory.changes = nil
    expect(inventory.shortcuts.last?.count == nil, "变更记录不可用时不显示为零")
    var timed = entry("维护")
    timed.trigger = "加载时、每 3600 秒"
    let schedule = Operations(rows: [timed], warnings: [])
    expect(schedule.visible(group: "", search: "每 1 小时", differences: false).count == 1, "可搜索易读的运行间隔")
    expect(schedule.visible(group: "", search: "3600 秒", differences: false).count == 1, "保留原始秒数搜索")
    var bad = old
    bad.rows.append(entry("same"))
    expect((try? new.compare(bad)) == nil, "重复标识不可静默覆盖")
    bad = old
    bad.version = 2
    expect((try? new.compare(bad)) == nil, "拒绝不支持的换机清单")
}
