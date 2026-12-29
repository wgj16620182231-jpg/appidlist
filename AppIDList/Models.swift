import Foundation

enum AppCategory: String, Codable, CaseIterable {
    case user = "第三方"
    case system = "系统"
    case unknown = "未知"
    case manual = "手动导入"
}

enum IconSource: String, Codable {
    case system = "本机系统图标"
    case appStore = "App Store 高清图标"
    case importedIPA = "导入 IPA 提取"
    case placeholder = "占位图（未取到真实图标）"
    case none = "无"
}

struct AppEntry: Identifiable, Codable, Hashable {
    var name: String
    var bundleID: String
    var category: AppCategory
    var version: String?
    var enumSource: String

    var id: String { bundleID }
}

struct RouteResult: Identifiable, Codable {
    var id: String { route }
    var route: String
    var success: Bool
    var count: Int
    var detail: String
    var date: Date
}

enum AppFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case user = "第三方"
    case system = "系统"
    case manual = "手动导入"
    var id: String { rawValue }
}
