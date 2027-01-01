import SwiftUI

struct AutomationPage: View {
    @Binding var tab: AutomationTab
    @ObservedObject var model: Model
    var active: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("自动化视图", selection: $tab) {
                    ForEach(AutomationTab.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                if tab == .live {
                    Text("前台每 10 秒刷新 · 解释器 \(model.processes.rows.filter(\.interpreter).count) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if tab == .inventory {
                OperationsList(area: .automation, active: active)
            } else {
                LiveProcessesView(model: model)
            }
        }
    }
}
