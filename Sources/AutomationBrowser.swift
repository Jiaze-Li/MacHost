import SwiftUI

struct AutomationBrowser: View {
    let report: Operations
    @Binding var group: String
    @Binding var search: String
    let applying: Bool
    let select: (String, String, Operations.Choice) -> Void

    private func category(_ item: Operations.Category) -> some View {
        let selected = group == item.id
        return Button {
            group = item.id
            search = ""
        } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon).frame(width: 17)
                    .foregroundStyle(selected ? Color.white : Color.accentColor)
                Text(item.name)
                Spacer()
                Text(item.count.map(String.init) ?? "—").monospacedDigit()
                    .foregroundStyle(selected ? Color.white : item.id == "需要关注" && (item.count ?? 0) > 0 ? Color.orange : Color.secondary)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.shortcuts) { category($0) }
                    Divider().padding(.vertical, 7)
                    Text("按来源").font(.caption.bold()).foregroundStyle(.secondary).padding(.leading, 10)
                    ForEach(report.sources) { category($0) }
                }.padding(7)
            }
            .frame(width: 184)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            if group == Operations.history {
                history
            } else {
                inventory
            }
        }
    }

    @ViewBuilder private var history: some View {
        if let changes = report.changes {
            let events = changes.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
            if events.isEmpty {
                ContentUnavailableView(search.isEmpty ? "近 7 天未记录到入口变化" : "没有匹配的变化",
                                       systemImage: "clock.arrow.circlepath",
                                       description: Text("从首次完整检查开始记录新增、变更和消失的入口。"))
            } else {
                List(events.indices, id: \.self) { index in
                    Text(events[index]).textSelection(.enabled).padding(.vertical, 5)
                }.listStyle(.plain)
            }
        } else {
            ContentUnavailableView("变更记录不可用", systemImage: "clock.badge.exclamationmark")
        }
    }

    @ViewBuilder private var inventory: some View {
        let rows = report.visible(group: group, search: search, differences: false)
        if rows.isEmpty {
            let quiet = search.isEmpty && group == "需要关注" && report.warnings.isEmpty
            ContentUnavailableView(quiet ? "未发现需要关注的记录" : "没有匹配记录",
                                   systemImage: quiet ? "checkmark.circle" : "magnifyingglass")
        } else {
            List(rows.indices, id: \.self) { index in
                let row = rows[index]
                DisclosureGroup {
                    Text(row.detail).font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                    if let label = row.label, let choices = row.actions {
                        HStack {
                            ForEach(choices, id: \.action) { choice in
                                Button(choice.action.title + "…") { select(row.title, label, choice) }
                                    .buttonStyle(.bordered).disabled(applying)
                            }
                            Text("停用和恢复下次登录生效，当前会话不变").font(.caption).foregroundStyle(.secondary)
                        }.padding(.bottom, 6)
                    }
                } label: {
                    summary(row)
                }
                .id([row.group, row.title, row.label ?? "", row.detail])
            }.listStyle(.plain).id(group)
        }
    }

    private func summary(_ row: Operations.Row) -> some View {
        let purpose = row.purpose.map { $0.hasSuffix("。") ? String($0.dropLast()) : $0 }
        let subtitle = [purpose, row.schedule].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(row.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if group != row.group {
                        Text(row.group).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if !subtitle.isEmpty {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if let result = row.result, !result.hasSuffix("待核实") {
                    Text(result).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.state).font(.callout.weight(.medium))
                .foregroundStyle(row.needsAttention ? Color.orange : row.state == "运行中" ? Color.green : Color.secondary)
                .multilineTextAlignment(.trailing).frame(maxWidth: 134, alignment: .trailing)
        }.padding(.vertical, 5)
    }
}
