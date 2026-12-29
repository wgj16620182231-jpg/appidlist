import UIKit
import Foundation

/// Diagnostics for the most recent App Store lookup run, shown on the
/// diagnostics page so a device-side failure can be located precisely.
struct LookupDiagnostics: Codable {
    var lastDate: Date?
    var regions: [String] = []
    var batches: Int = 0
    var nameSuccess: Int = 0
    var iconSuccess: Int = 0
    var notFound: Int = 0
    var skippedSystem: Int = 0
    var lastHTTPStatus: Int?
    var lastError: String?
}

/// Incremental progress emitted while a lookup run is in flight, so the UI
/// can apply names/icons batch by batch instead of waiting for everything.
struct LookupUpdate {
    var done: Int
    var total: Int
    var names: [String: String]
    var iconIDs: Set<String>
    var diagnostics: LookupDiagnostics
}

/// Icon acquisition order:
/// 1. imported-from-IPA icon (user supplied, most trustworthy for sideloaded apps)
/// 2. on-device system icon via private API reflection (may return a placeholder
///    on some iOS versions — detected by fingerprinting a nonexistent bundle ID)
/// 3. Apple App Store lookup artwork (high resolution, cached on disk)
/// 4. generated placeholder tile
@MainActor
final class IconService {
    static let shared = IconService()

    private var memoryCache: [String: (image: UIImage, source: IconSource)] = [:]
    private var placeholderFingerprint: Data?
    private var placeholderChecked = false
    private var lookupInFlight: Set<String> = []
    /// trackName from lookup responses, keyed by bundle ID (for name repair).
    /// Persisted so Chinese names show immediately on the next launch.
    private(set) var lookupNames: [String: String] = [:]
    private(set) var diagnostics = LookupDiagnostics()

    private let namesKey = "lookupNames.v1"
    private let diagnosticsKey = "lookupDiagnostics.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: namesKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            lookupNames = decoded
        }
        if let data = UserDefaults.standard.data(forKey: diagnosticsKey),
           let decoded = try? JSONDecoder().decode(LookupDiagnostics.self, from: data) {
            diagnostics = decoded
        }
    }

    private func persistNames() {
        if let data = try? JSONEncoder().encode(lookupNames) {
            UserDefaults.standard.set(data, forKey: namesKey)
        }
    }

    private func persistDiagnostics() {
        if let data = try? JSONEncoder().encode(diagnostics) {
            UserDefaults.standard.set(data, forKey: diagnosticsKey)
        }
    }

    private var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("IconCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var importedDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("ImportedIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileName(for bundleID: String) -> String {
        bundleID.replacingOccurrences(of: "/", with: "_") + ".png"
    }

    func importedIconURL(for bundleID: String) -> URL {
        importedDir.appendingPathComponent(fileName(for: bundleID))
    }
    func cachedIconURL(for bundleID: String) -> URL {
        cacheDir.appendingPathComponent(fileName(for: bundleID))
    }

    func saveImportedIcon(_ pngData: Data, for bundleID: String) {
        try? pngData.write(to: importedIconURL(for: bundleID), options: .atomic)
        memoryCache.removeValue(forKey: bundleID)
    }

    /// Synchronous best-available icon (no network). Returns image + source.
    func icon(for entry: AppEntry) -> (image: UIImage, source: IconSource) {
        if let hit = memoryCache[entry.bundleID] { return hit }

        // 1. Imported from IPA
        if let data = try? Data(contentsOf: importedIconURL(for: entry.bundleID)),
           let image = UIImage(data: data) {
            let result = (image, IconSource.importedIPA)
            memoryCache[entry.bundleID] = result
            return result
        }
        // 2. Cached App Store artwork
        if let data = try? Data(contentsOf: cachedIconURL(for: entry.bundleID)),
           let image = UIImage(data: data) {
            let result = (image, IconSource.appStore)
            memoryCache[entry.bundleID] = result
            return result
        }
        // 3. System icon via private API
        if let image = systemIcon(for: entry.bundleID) {
            let result = (image, IconSource.system)
            memoryCache[entry.bundleID] = result
            return result
        }
        // 4. Placeholder
        let result = (placeholderImage(for: entry), IconSource.placeholder)
        // Don't pin placeholder in memory cache forever: a lookup may fill it in.
        return result
    }

    func hasRealIcon(for entry: AppEntry) -> Bool {
        icon(for: entry).source != .placeholder
    }

    // MARK: - System icon (private API, placeholder-aware)

    private func systemIcon(for bundleID: String) -> UIImage? {
        let scale = UIScreen.main.scale
        guard let image = PrivateAPIHelper.systemIcon(forBundleID: bundleID, scale: scale) else {
            return nil
        }
        // Detect the generic placeholder some iOS versions return instead of failing.
        if !placeholderChecked {
            placeholderChecked = true
            let fakeID = "com.wgj.nonexistent.\(UUID().uuidString)"
            if let fake = PrivateAPIHelper.systemIcon(forBundleID: fakeID, scale: scale) {
                placeholderFingerprint = fingerprint(of: fake)
            }
        }
        if let fp = placeholderFingerprint, fingerprint(of: image) == fp {
            return nil
        }
        return image
    }

    /// Small grayscale fingerprint to compare placeholder vs real icons.
    private func fingerprint(of image: UIImage) -> Data? {
        let size = CGSize(width: 16, height: 16)
        UIGraphicsBeginImageContextWithOptions(size, true, 1)
        image.draw(in: CGRect(origin: .zero, size: size))
        let small = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return small?.pngData()
    }

    // MARK: - Placeholder tile

    func placeholderImage(for entry: AppEntry) -> UIImage {
        let size = CGSize(width: 256, height: 256)
        let renderer = UIGraphicsImageRenderer(size: size)
        let hue = CGFloat(abs(entry.bundleID.hashValue) % 360) / 360.0
        let color = UIColor(hue: hue, saturation: 0.45, brightness: 0.75, alpha: 1)
        // Letter from the display name; when the name is still just the
        // bundle ID, use its last component (doubao -> D, not C for com).
        let letterSource: String
        if entry.name == entry.bundleID {
            letterSource = entry.bundleID.split(separator: ".").last.map(String.init) ?? entry.name
        } else {
            letterSource = entry.name
        }
        let letter = String(letterSource.prefix(1)).uppercased()
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 128, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            let textSize = (letter as NSString).size(withAttributes: attrs)
            (letter as NSString).draw(
                at: CGPoint(x: (size.width - textSize.width) / 2,
                            y: (size.height - textSize.height) / 2),
                withAttributes: attrs)
        }
    }

    // MARK: - App Store lookup

    /// Fetch names + high-resolution artwork for the given bundle IDs from
    /// Apple's public lookup endpoint. Sends only bundle IDs (and store
    /// region) to Apple. Names are applied (via `onUpdate`) as soon as each
    /// lookup batch returns; artwork downloads run with limited concurrency
    /// so one slow image never blocks the rest.
    @discardableResult
    func fetchAppStoreIcons(bundleIDs: [String],
                            onUpdate: @escaping @MainActor (LookupUpdate) -> Void) async
        -> (names: [String: String], icons: Set<String>) {
        // Skip only IDs that already have both a cached/imported icon and a
        // known store name; an ID with an icon but no name still needs lookup.
        let wanted = Array(Set(bundleIDs)).filter { id in
            guard !lookupInFlight.contains(id) else { return false }
            let hasIcon = FileManager.default.fileExists(atPath: cachedIconURL(for: id).path)
                || FileManager.default.fileExists(atPath: importedIconURL(for: id).path)
            return !(hasIcon && lookupNames[id] != nil)
        }
        guard !wanted.isEmpty else { return ([:], []) }
        wanted.forEach { lookupInFlight.insert($0) }
        defer { wanted.forEach { lookupInFlight.remove($0) } }

        let regions = lookupRegions()
        diagnostics = LookupDiagnostics(lastDate: Date(), regions: regions)
        var allNames: [String: String] = [:]
        var allIcons: Set<String> = []
        var resolved: Set<String> = []
        var remaining = wanted

        for (round, region) in regions.enumerated() {
            if remaining.isEmpty { break }
            if round > 0 {
                // Be polite about rate limits (~20 lookup requests/minute).
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            let batches = stride(from: 0, to: remaining.count, by: 50).map {
                Array(remaining[$0..<min($0 + 50, remaining.count)])
            }
            var stillMissing: [String] = []
            for (batchIndex, batch) in batches.enumerated() {
                if batchIndex > 0 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                let result = await lookupBatch(batch, region: region)
                // Apply names immediately, before any artwork downloads.
                for (id, name) in result.names {
                    // First region that finds a name wins (CN name must not
                    // be overwritten by a later US round retrying the icon).
                    if allNames[id] == nil {
                        lookupNames[id] = name
                        allNames[id] = name
                    }
                    resolved.insert(id)
                }
                if !result.names.isEmpty { persistNames() }
                onUpdate(LookupUpdate(done: resolved.count, total: wanted.count,
                                      names: result.names, iconIDs: [],
                                      diagnostics: diagnostics))

                // Download this batch's artwork with limited concurrency.
                let downloaded = await downloadArtworks(result.artwork)
                for id in downloaded {
                    allIcons.insert(id)
                    resolved.insert(id)
                    memoryCache.removeValue(forKey: id)
                }
                if !downloaded.isEmpty {
                    onUpdate(LookupUpdate(done: resolved.count, total: wanted.count,
                                          names: [:], iconIDs: downloaded,
                                          diagnostics: diagnostics))
                }
                stillMissing.append(contentsOf: batch.filter { id in
                    !downloaded.contains(id)
                        && !FileManager.default.fileExists(atPath: cachedIconURL(for: id).path)
                        && !FileManager.default.fileExists(atPath: importedIconURL(for: id).path)
                })
            }
            remaining = stillMissing
        }

        diagnostics.nameSuccess = allNames.count
        diagnostics.iconSuccess = allIcons.count
        diagnostics.notFound = wanted.count - resolved.count
        diagnostics.lastDate = Date()
        persistDiagnostics()
        onUpdate(LookupUpdate(done: resolved.count, total: wanted.count,
                              names: [:], iconIDs: [],
                              diagnostics: diagnostics))
        return (allNames, allIcons)
    }

    private func lookupRegions() -> [String] {
        // Locale region first, then CN, then US. CN is mandatory: many
        // Chinese apps exist only in the CN store (verified on device:
        // com.cn.sinocare.healthy is found with country=CN, not US), and
        // the device locale region is not always CN.
        var regions: [String] = []
        if let region = Locale.current.region?.identifier, !region.isEmpty {
            regions.append(region)
        }
        for fallback in ["CN", "US"] where !regions.contains(fallback) {
            regions.append(fallback)
        }
        return regions
    }

    private struct BatchResult {
        var names: [String: String] = [:]
        var artwork: [String: String] = [:]  // bundleID -> artwork URL
    }

    private func lookupBatch(_ bundleIDs: [String], region: String) async -> BatchResult {
        var result = BatchResult()
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [
            URLQueryItem(name: "bundleId", value: bundleIDs.joined(separator: ",")),
            URLQueryItem(name: "country", value: region)
        ]
        guard let url = components.url else {
            diagnostics.lastError = "lookup URL 构造失败"
            return result
        }
        diagnostics.batches += 1
        do {
            let (data, response) = try await Self.session.data(from: url)
            if let http = response as? HTTPURLResponse {
                diagnostics.lastHTTPStatus = http.statusCode
                if http.statusCode != 200 {
                    diagnostics.lastError = "lookup HTTP \(http.statusCode)（地区 \(region)）"
                    return result
                }
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else {
                diagnostics.lastError = "lookup 返回无法解析（地区 \(region)）"
                return result
            }
            // Match by returned bundleId, never by position: unknown IDs are
            // silently absent from the response.
            for item in results {
                guard let bundleID = item["bundleId"] as? String,
                      bundleIDs.contains(bundleID) else { continue }
                if let trackName = item["trackName"] as? String, !trackName.isEmpty {
                    result.names[bundleID] = trackName
                }
                if let artwork = (item["artworkUrl512"] as? String)
                    ?? (item["artworkUrl100"] as? String) {
                    result.artwork[bundleID] = artwork
                }
            }
            return result
        } catch {
            diagnostics.lastError = "lookup 请求失败（地区 \(region)）: \(error.localizedDescription)"
            return result
        }
    }

    /// Shared session with sane timeouts so one stalled request can't hang
    /// the whole run (the v1.0 serial download had no visible progress).
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    /// Download artwork for a batch, at most 6 at a time.
    private func downloadArtworks(_ artwork: [String: String]) async -> Set<String> {
        // Skip IDs that already have an imported/cached icon on disk.
        let jobs: [(id: String, url: String, dest: URL)] = artwork.compactMap { id, url in
            let dest = cachedIconURL(for: id)
            if FileManager.default.fileExists(atPath: dest.path)
                || FileManager.default.fileExists(atPath: importedIconURL(for: id).path) {
                return nil
            }
            return (id, url, dest)
        }
        guard !jobs.isEmpty else { return [] }
        var downloaded: Set<String> = []
        await withTaskGroup(of: String?.self) { group in
            var index = 0
            func addNext() {
                guard index < jobs.count else { return }
                let job = jobs[index]
                index += 1
                group.addTask {
                    await Self.downloadArtwork(job.url, to: job.dest) ? job.id : nil
                }
            }
            for _ in 0..<min(6, jobs.count) { addNext() }
            for await finished in group {
                if let id = finished { downloaded.insert(id) }
                addNext()
            }
        }
        return downloaded
    }

    /// Try 1024 first, fall back quickly to the original 512 artwork.
    private nonisolated static func downloadArtwork(_ urlString: String, to dest: URL) async -> Bool {
        var candidates: [String] = []
        if urlString.contains("512x512bb") {
            candidates.append(urlString.replacingOccurrences(of: "512x512bb.jpg", with: "1024x1024bb.png")
                                       .replacingOccurrences(of: "512x512bb.png", with: "1024x1024bb.png"))
        }
        candidates.append(urlString)
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 { continue }
                guard let image = UIImage(data: data), image.size.width >= 100,
                      let png = image.pngData() else { continue }
                try png.write(to: dest, options: .atomic)
                return true
            } catch {
                continue
            }
        }
        return false
    }
}
