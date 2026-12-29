import Foundation
import UIKit
import Photos

@MainActor
final class AppStore: ObservableObject {
    @Published var entries: [AppEntry] = []
    @Published var routeResults: [RouteResult] = []
    @Published var diagnosticLog: [String] = []
    @Published var isLoading = false
    @Published var toast: String?
    @Published var iconVersion = 0
    @Published var lastExportMessage: String?

    /// User consent for sending bundle IDs to Apple's lookup endpoint.
    @Published var lookupConsent: Bool {
        didSet { UserDefaults.standard.set(lookupConsent, forKey: "lookupConsent") }
    }
    @Published var lookupAsked: Bool {
        didSet { UserDefaults.standard.set(lookupAsked, forKey: "lookupAsked") }
    }

    private var manualEntries: [AppEntry] = []

    /// Common Apple system apps, for when enumeration only yields bundle IDs.
    static let knownAppleNames: [String: String] = [
        "com.apple.Preferences": "设置", "com.apple.camera": "相机",
        "com.apple.mobileslideshow": "照片", "com.apple.mobilecal": "日历",
        "com.apple.mobiletimer": "时钟", "com.apple.Maps": "地图",
        "com.apple.weather": "天气", "com.apple.MobileSMS": "信息",
        "com.apple.mobilephone": "电话", "com.apple.mobilesafari": "Safari 浏览器",
        "com.apple.mobilemail": "邮件", "com.apple.Music": "音乐",
        "com.apple.AppStore": "App Store", "com.apple.DocumentsApp": "文件",
        "com.apple.mobilenotes": "备忘录", "com.apple.reminders": "提醒事项",
        "com.apple.calculator": "计算器", "com.apple.compass": "指南针",
        "com.apple.VoiceMemos": "语音备忘录", "com.apple.Health": "健康",
        "com.apple.Fitness": "健身", "com.apple.Passbook": "钱包",
        "com.apple.shortcuts": "快捷指令", "com.apple.findmy": "查找",
        "com.apple.tv": "TV", "com.apple.iBooks": "图书",
        "com.apple.podcasts": "播客", "com.apple.news": "新闻",
        "com.apple.MobileAddressBook": "通讯录", "com.apple.facetime": "FaceTime 通话",
        "com.apple.TestFlight": "TestFlight", "com.apple.Translate": "翻译",
        "com.apple.freeform": "无边记", "com.apple.journal": "手记",
        "com.apple.games": "游戏", "com.apple.Passwords": "密码"
    ]
    private let manualKey = "manualEntries.v1"

    init() {
        lookupConsent = UserDefaults.standard.bool(forKey: "lookupConsent")
        lookupAsked = UserDefaults.standard.bool(forKey: "lookupAsked")
        loadManualEntries()
    }

    // MARK: - Enumeration

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        var results: [RouteResult] = []
        var log: [String] = []
        var found: [String: AppEntry] = [:]

        log.append("设备: \(UIDevice.current.model) / iOS \(UIDevice.current.systemVersion)")
        log.append("本应用 Bundle ID: \(Bundle.main.bundleIdentifier ?? "未知")")
        log.append("开始枚举: \(Date().formatted(date: .numeric, time: .standard))")

        // Route 1: hotd0g-based LaunchServices database read (primary on iOS 27).
        let hotdogLog = NSMutableArray()
        let hotdogApps = await Task.detached(priority: .userInitiated) {
            HotdogCore.enumerateInstalledApps(withLog: hotdogLog, carrierFolderPath: nil)
        }.value
        let hotdogLines = (hotdogLog as? [String]) ?? []
        log.append(contentsOf: hotdogLines.map { "[hotd0g] \($0)" })
        for dict in hotdogApps {
            if let entry = Self.entry(from: dict, source: "hotd0g / LaunchServices 数据库") {
                found[entry.bundleID] = entry
            }
        }
        results.append(RouteResult(
            route: "hotd0g 读取 LaunchServices 数据库",
            success: hotdogApps.count > 1,
            count: hotdogApps.count,
            detail: hotdogLines.last ?? "无日志",
            date: Date()))

        // Route 2: LSApplicationWorkspace reflection (fallback; may be refused).
        let lsLog = NSMutableArray()
        let lsApps = await Task.detached(priority: .userInitiated) {
            PrivateAPIHelper.installedAppsViaLaunchServices(withLog: lsLog)
        }.value
        let lsLines = (lsLog as? [String]) ?? []
        log.append(contentsOf: lsLines.map { "[LaunchServices API] \($0)" })
        var lsAdded = 0
        for dict in lsApps {
            if let entry = Self.entry(from: dict, source: "LSApplicationWorkspace 反射"),
               found[entry.bundleID] == nil {
                found[entry.bundleID] = entry
                lsAdded += 1
            }
        }
        results.append(RouteResult(
            route: "LSApplicationWorkspace 私有 API 反射",
            success: lsApps.count > 1,
            count: lsApps.count,
            detail: (lsLines.last ?? "无日志") + "（新增 \(lsAdded) 个）",
            date: Date()))

        // Route 3: manual IPA imports always work.
        for entry in manualEntries {
            if found[entry.bundleID] == nil {
                found[entry.bundleID] = entry
            } else if var existing = found[entry.bundleID], existing.category == .manual {
                existing.name = entry.name
                found[entry.bundleID] = existing
            }
        }
        results.append(RouteResult(
            route: "手动导入 IPA",
            success: true,
            count: manualEntries.count,
            detail: manualEntries.isEmpty ? "尚未导入任何 IPA" : "已导入 \(manualEntries.count) 个",
            date: Date()))

        // Always include ourselves so the list is never completely empty.
        if let ownID = Bundle.main.bundleIdentifier, found[ownID] == nil {
            found[ownID] = AppEntry(name: "包名与图标", bundleID: ownID, category: .user,
                                    version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                                    enumSource: "本应用")
        }

        // Repair poor names via per-app LSApplicationProxy lookup when allowed.
        var nameRepaired = 0
        for (bundleID, var entry) in found {
            let tail = bundleID.split(separator: ".").last.map(String.init)
            if entry.name == bundleID || entry.name == tail,
               let localized = PrivateAPIHelper.localizedName(forBundleID: bundleID),
               !localized.isEmpty {
                entry.name = localized
                found[bundleID] = entry
                nameRepaired += 1
            }
        }
        if nameRepaired > 0 {
            log.append("通过 LSApplicationProxy 补全 \(nameRepaired) 个应用名称")
        }

        entries = found.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        routeResults = results
        diagnosticLog = log
        log.append("合计识别 \(entries.count) 个应用")
        diagnosticLog = log

        if entries.count <= 1 {
            showToast("没能枚举到已安装应用，请看「诊断」页")
        }

        if lookupConsent {
            await fetchMissingIcons()
        }
    }

    private static func entry(from dict: [String: String], source: String) -> AppEntry? {
        guard let bundleID = dict["bundleID"], !bundleID.isEmpty else { return nil }
        let category: AppCategory
        switch dict["category"] {
        case "system": category = .system
        case "user": category = .user
        default: category = bundleID.hasPrefix("com.apple.") ? .system : .unknown
        }
        var name = dict["name"] ?? bundleID
        if name == bundleID, let known = Self.knownAppleNames[bundleID] {
            name = known
        }
        return AppEntry(name: name, bundleID: bundleID,
                        category: category, version: dict["version"], enumSource: source)
    }

    // MARK: - Icons

    func fetchMissingIcons() async {
        // Also look up entries whose name is just the bundle ID tail, so the
        // store's localized trackName can repair the display name.
        let missing = entries.filter { entry in
            !IconService.shared.hasRealIcon(for: entry)
                || entry.name == entry.bundleID
                || entry.name == entry.bundleID.split(separator: ".").last.map(String.init)
        }.map(\.bundleID)
        guard !missing.isEmpty else { return }
        let fetched = await IconService.shared.fetchAppStoreIcons(bundleIDs: missing)
        var renamed = false
        for index in entries.indices {
            if let storeName = IconService.shared.lookupNames[entries[index].bundleID],
               entries[index].name == entries[index].bundleID
                || entries[index].name == entries[index].bundleID.split(separator: ".").last.map(String.init) {
                entries[index].name = storeName
                renamed = true
            }
        }
        if renamed {
            entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        if !fetched.isEmpty || renamed {
            iconVersion += 1
        }
    }

    func iconStats() -> (real: Int, placeholder: Int) {
        var real = 0
        for entry in entries where IconService.shared.hasRealIcon(for: entry) {
            real += 1
        }
        return (real, entries.count - real)
    }

    // MARK: - Copy / toast

    func copyBundleID(_ entry: AppEntry) {
        UIPasteboard.general.string = entry.bundleID
        showToast("已复制 \(entry.bundleID)")
    }

    func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toast == message { toast = nil }
        }
    }

    // MARK: - Manual IPA import

    func importIPA(at url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let result = try IPAImporter.importIPA(at: url)
            if let icon = result.iconPNG {
                IconService.shared.saveImportedIcon(icon, for: result.entry.bundleID)
            }
            manualEntries.removeAll { $0.bundleID == result.entry.bundleID }
            manualEntries.append(result.entry)
            saveManualEntries()
            if let index = entries.firstIndex(where: { $0.bundleID == result.entry.bundleID }) {
                if entries[index].category == .manual {
                    entries[index] = result.entry
                }
            } else {
                entries.append(result.entry)
                entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            iconVersion += 1
            showToast(result.message)
            diagnosticLog.append("[导入 IPA] \(result.message)")
        } catch {
            showToast("导入失败：\(error.localizedDescription)")
            diagnosticLog.append("[导入 IPA] 失败: \(error.localizedDescription)")
        }
    }

    private func loadManualEntries() {
        guard let data = UserDefaults.standard.data(forKey: manualKey),
              let decoded = try? JSONDecoder().decode([AppEntry].self, from: data) else { return }
        manualEntries = decoded
    }

    private func saveManualEntries() {
        if let data = try? JSONEncoder().encode(manualEntries) {
            UserDefaults.standard.set(data, forKey: manualKey)
        }
    }

    // MARK: - Save single icon

    func saveIconToPhotos(_ entry: AppEntry) async {
        let (image, source) = IconService.shared.icon(for: entry)
        guard source != .placeholder, let png = image.pngData() else {
            showToast("这个 App 还没有取到真实图标，先联网拉取或导入它的 IPA")
            return
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("没有相册权限，请到 设置 → 隐私与安全性 → 照片 里允许")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "\(entry.bundleID).png"
                request.addResource(with: .photo, data: png, options: options)
            }
            showToast("图标已保存到相册")
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
        }
    }

    /// Write the icon PNG to a temp file for the share sheet. Nil if placeholder.
    func shareableIconFile(for entry: AppEntry) -> URL? {
        let (image, source) = IconService.shared.icon(for: entry)
        guard source != .placeholder, let png = image.pngData() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(entry.bundleID).png")
        do {
            try png.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Batch export

    /// Build ZIP with icons/<BundleID>.png + apps.csv. Returns temp file URL.
    func exportAllIcons() async -> URL? {
        if lookupConsent {
            await fetchMissingIcons()
        }
        var zipEntries: [(name: String, data: Data)] = []
        var csv = "\u{FEFF}名称,Bundle ID,图标文件名\n"
        var exported = 0
        for entry in entries {
            let (image, source) = IconService.shared.icon(for: entry)
            var fileName = ""
            if source != .placeholder, let png = image.pngData() {
                fileName = "\(entry.bundleID).png"
                zipEntries.append((name: "icons/\(fileName)", data: png))
                exported += 1
            }
            csv += "\(Self.csvField(entry.name)),\(Self.csvField(entry.bundleID)),\(Self.csvField(fileName))\n"
        }
        zipEntries.append((name: "apps.csv", data: Data(csv.utf8)))
        let zipData = Zip.makeZip(entries: zipEntries)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("应用图标导出.zip")
        do {
            try zipData.write(to: url, options: .atomic)
            lastExportMessage = "已打包 \(exported)/\(entries.count) 个真实图标 + apps.csv 清单"
            return url
        } catch {
            showToast("导出失败：\(error.localizedDescription)")
            return nil
        }
    }

    private static func csvField(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    // MARK: - Diagnostics text

    func diagnosticText() -> String {
        var lines: [String] = []
        lines.append("包名与图标 诊断报告")
        lines.append("系统: iOS \(UIDevice.current.systemVersion) / \(UIDevice.current.model)")
        lines.append("识别应用总数: \(entries.count)")
        let stats = iconStats()
        lines.append("图标: 真实 \(stats.real) 个，占位 \(stats.placeholder) 个")
        lines.append("联网拉图标: \(lookupConsent ? "已允许" : "未允许")")
        lines.append("")
        lines.append("枚举路线:")
        for result in routeResults {
            lines.append("- \(result.route): \(result.success ? "成功" : "未成功")，\(result.count) 个。\(result.detail)")
        }
        lines.append("")
        lines.append("日志:")
        lines.append(contentsOf: diagnosticLog)
        return lines.joined(separator: "\n")
    }
}
