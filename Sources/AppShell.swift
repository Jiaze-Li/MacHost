import Foundation

enum AppSection: String, CaseIterable, Hashable, Identifiable {
    case home, protection, automation, storage, skills

    var id: Self { self }

    var title: String {
        switch self {
        case .home: "首页"
        case .protection: "安全护栏"
        case .automation: "自动化"
        case .storage: "空间与文件"
        case .skills: "AI 技能"
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .protection: "shield"
        case .automation: "bolt.horizontal"
        case .storage: "internaldrive"
        case .skills: "sparkles.rectangle.stack"
        }
    }

    var subtitle: String {
        switch self {
        case .home: "本机状态总览"
        case .protection: "只读状态 · 关窗不影响后台保护"
        case .automation: "脚本台账与实时运行进程"
        case .storage: "空间与位置巡检、开发占用与自动整理"
        case .skills: "多客户端统一清单与引用追踪"
        }
    }
}

enum AutomationTab: String, CaseIterable, Hashable {
    case inventory = "脚本与启动项"
    case live = "实时进程"
}

enum StorageTab: String, CaseIterable, Hashable {
    case overview = "空间与位置"
    case development = "开发占用"
    case tidy = "自动整理"
}

@MainActor final class AppNavigation: ObservableObject {
    @Published var section: AppSection = .home
    @Published var automationTab: AutomationTab = .inventory
    @Published var storageTab: StorageTab = .overview
    @Published var showMigration = false
    @Published var showDesktopCard = false
    @Published var mainWindowVisible = false
}
