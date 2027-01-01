import SwiftUI

struct LockedFolder: Identifiable {
    let path: String
    let report: Lock.Report
    var id: String { path }
}

@MainActor final class FileProtectionModel: ObservableObject {
    enum Section { case home, files, overview, resources, local, operations }
    @Published var section = Section.home
    var showingFiles: Bool { section == .files }
    @Published private(set) var snapshot: ProtectionSnapshot?
    @Published private(set) var protections = [String]()
    @Published private(set) var folders = [LockedFolder]()
    @Published private(set) var checkedAt: Date?

    var locked: Bool { !folders.isEmpty && folders.allSatisfy(\.report.complete) }
    var title: String {
        checkedAt == nil ? "归档 · 检查中…" : folders.isEmpty ? "归档 · 没有安装锁" : locked ? "归档 · 已锁好" : "归档 · 未全部锁好"
    }

    func refresh(list: String = Folders.installed, home: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        let result = await Task.detached(priority: .utility) {
            ((try? Folders.load(list)) ?? []).map { LockedFolder(path: $0, report: Lock.run([$0])) }
        }.value
        guard !Task.isCancelled else { return }
        let snap = await Task.detached(priority: .utility) { ProtectionSnapshot.read(home: home) }.value
        guard !Task.isCancelled else { return }
        snapshot = snap
        protections = snap.summaryLines
        folders = result
        checkedAt = Date()
    }
}

struct DashboardPicker: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        Picker("主窗口页面", selection: $model.section) {
            Text("首页").tag(FileProtectionModel.Section.home)
            Text("文件保护").tag(FileProtectionModel.Section.files)
            Text("本机概览").tag(FileProtectionModel.Section.overview)
            Text("本机文件").tag(FileProtectionModel.Section.local)
            Text("资源管理").tag(FileProtectionModel.Section.resources)
            Text("运维").tag(FileProtectionModel.Section.operations)
        }
        .labelsHidden().pickerStyle(.segmented).controlSize(.large).frame(width: 514)
    }
}

struct FileProtectionPage: View {
    @ObservedObject var model: FileProtectionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.title, systemImage: model.locked ? "lock.fill" : "lock.open")
                    .font(.title2.bold()).foregroundStyle(model.locked ? Color.green : .orange)
                Spacer()
                if let date = model.checkedAt { Text(date, style: .time).foregroundStyle(.secondary) }
                Button("刷新", systemImage: "arrow.clockwise") { Task { await model.refresh() } }.keyboardShortcut("r")
            }
            Text("归档锁只覆盖下列目录。新文件的内容保护以巡检结果为准。").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(model.protections, id: \.self) { row in
                        Text(row).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                    ForEach(model.folders) { folder in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.path).fontWeight(.medium)
                            Text(folder.report.summary).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

enum ProtectionRows {
    static func read(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        ProtectionSnapshot.read(home: home).summaryLines
    }
}
