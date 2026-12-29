import UIKit
import Foundation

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
    private(set) var lookupNames: [String: String] = [:]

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
        let letter = String(entry.name.prefix(1)).uppercased()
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

    /// Fetch high-resolution artwork for the given bundle IDs from Apple's
    /// public lookup endpoint. Sends only bundle IDs (and store region) to Apple.
    /// Returns the set of bundle IDs for which an icon was downloaded & cached.
    func fetchAppStoreIcons(bundleIDs: [String]) async -> Set<String> {
        let wanted = bundleIDs.filter {
            !lookupInFlight.contains($0) &&
            !FileManager.default.fileExists(atPath: cachedIconURL(for: $0).path) &&
            !FileManager.default.fileExists(atPath: importedIconURL(for: $0).path)
        }
        guard !wanted.isEmpty else { return [] }
        wanted.forEach { lookupInFlight.insert($0) }
        defer { wanted.forEach { lookupInFlight.remove($0) } }

        var fetched: Set<String> = []
        var remaining = wanted
        let regions = lookupRegions()
        for (round, region) in regions.enumerated() {
            if remaining.isEmpty { break }
            if round > 0 {
                // Be polite about rate limits (~20 lookup requests/minute).
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            let batches = stride(from: 0, to: remaining.count, by: 50).map {
                Array(remaining[$0..<min($0 + 50, remaining.count)])
            }
            var stillMissing: [String] = []
            for batch in batches {
                let found = await lookupBatch(batch, region: region)
                fetched.formUnion(found)
                stillMissing.append(contentsOf: batch.filter { !found.contains($0) })
            }
            remaining = stillMissing
        }
        for id in fetched { memoryCache.removeValue(forKey: id) }
        return fetched
    }

    private func lookupRegions() -> [String] {
        var regions: [String] = []
        if let region = Locale.current.region?.identifier, !region.isEmpty {
            regions.append(region)
        }
        if !regions.contains("US") { regions.append("US") }
        return regions
    }

    private func lookupBatch(_ bundleIDs: [String], region: String) async -> Set<String> {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [
            URLQueryItem(name: "bundleId", value: bundleIDs.joined(separator: ",")),
            URLQueryItem(name: "country", value: region)
        ]
        guard let url = components.url else { return [] }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return []
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else {
                return []
            }
            var fetched: Set<String> = []
            // Match by returned bundleId, never by position: unknown IDs are
            // silently absent from the response.
            for result in results {
                guard let bundleID = result["bundleId"] as? String,
                      bundleIDs.contains(bundleID) else { continue }
                if let trackName = result["trackName"] as? String, !trackName.isEmpty {
                    lookupNames[bundleID] = trackName
                }
                guard let artwork = (result["artworkUrl512"] as? String)
                        ?? (result["artworkUrl100"] as? String) else { continue }
                if await downloadArtwork(artwork, for: bundleID) {
                    fetched.insert(bundleID)
                }
            }
            return fetched
        } catch {
            return []
        }
    }

    private func downloadArtwork(_ urlString: String, for bundleID: String) async -> Bool {
        // Try 1024 first, fall back to the original 512 artwork.
        var candidates: [String] = []
        if urlString.contains("512x512bb") {
            candidates.append(urlString.replacingOccurrences(of: "512x512bb.jpg", with: "1024x1024bb.png")
                                       .replacingOccurrences(of: "512x512bb.png", with: "1024x1024bb.png"))
        }
        candidates.append(urlString)
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 { continue }
                guard let image = UIImage(data: data), image.size.width >= 100,
                      let png = image.pngData() else { continue }
                try png.write(to: cachedIconURL(for: bundleID), options: .atomic)
                return true
            } catch {
                continue
            }
        }
        return false
    }
}
