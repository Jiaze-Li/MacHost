import SwiftUI
import Charts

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
