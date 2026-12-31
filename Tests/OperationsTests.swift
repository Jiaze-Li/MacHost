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
    var bad = old
    bad.rows.append(entry("same"))
    expect((try? new.compare(bad)) == nil, "重复标识不可静默覆盖")
    bad = old
    bad.version = 2
    expect((try? new.compare(bad)) == nil, "拒绝不支持的换机清单")
}
