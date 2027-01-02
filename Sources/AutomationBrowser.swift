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
                    .foregroundStyle(selected ? Tone.healthy.foreground : Tone.accentTeal)
                Text(item.name)
                    .font(.callout.weight(selected ? .semibold : .regular))
                Spacer()
                Text(item.count.map(String.init) ?? "—").monospacedDigit()
                    .font(.caption.weight(.medium))
                    .foregroundStyle(selected ? Tone.healthy.foreground : item.id == "需要关注" && (item.count ?? 0) > 0 ? Tone.caution.foreground : Color.secondary)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .foregroundStyle(selected ? Tone.healthy.foreground : Color.primary)
            .background(selected ? Tone.healthy.background : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.shortcuts) { category($0) }
                    Divider().padding(.vertical, 7)
                    Text("脚本清单").font(.caption.bold()).foregroundStyle(.secondary).padding(.leading, 10)
                    ForEach(report.sources) { category($0) }
                }.padding(8)
            }
            .frame(width: 184)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
            Group {
                if group == Operations.history {
                    history
                } else {
                    inventory
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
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
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(events.indices, id: \.self) { index in
                            Text(events[index])
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(.vertical, 8)
                            if index < events.count - 1 { Divider() }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows.indices, id: \.self) { index in
                        let row = rows[index]
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(row.detail).font(.callout).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let label = row.label, let choices = row.actions {
                                    HStack(spacing: 8) {
                                        ForEach(choices, id: \.action) { choice in
                                            Button(choice.action.title + "…") { select(row.title, label, choice) }
                                                .buttonStyle(.bordered).disabled(applying)
                                        }
                                        Text("停用和恢复下次登录生效，当前会话不变").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                        } label: {
                            summary(row)
                        }
                        .id([row.group, row.title, row.label ?? "", row.detail])
                        .padding(.vertical, 4)
                        if index < rows.count - 1 { Divider() }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .id(group)
        }
    }

    private func summary(_ row: Operations.Row) -> some View {
        let purpose = row.purpose.map { $0.hasSuffix("。") ? String($0.dropLast()) : $0 }
        let subtitle = [purpose, row.schedule].compactMap { $0 }.joined(separator: " · ")
        let tone: Tone = row.needsAttention ? .caution : row.state == "正在运行" ? .healthy : .neutral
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
            StatusPill(text: row.state, tone: tone)
        }.padding(.vertical, 5)
    }
}
