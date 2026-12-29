import Foundation
import UIKit

struct IPAImportResult {
    var entry: AppEntry
    var iconPNG: Data?
    var message: String
}

enum IPAImportError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

/// Reads an .ipa (ZIP) without loading the whole file into memory:
/// tail scan for the central directory, then seek-read only the entries
/// we need (Info.plist + loose icon PNGs). Nothing is extracted to disk.
enum IPAImporter {

    static func importIPA(at url: URL) throws -> IPAImportResult {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize > 22 else { throw IPAImportError.message("文件太小，不是有效的 IPA") }

        let entries = try readCentralDirectory(handle: handle, fileSize: fileSize)

        // Locate Payload/<App>.app/Info.plist (first level only).
        let infoCandidates = entries.filter { entry in
            let parts = entry.name.split(separator: "/")
            return parts.count == 3 && parts[0] == "Payload"
                && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }
        guard let infoEntry = infoCandidates.first else {
            throw IPAImportError.message("IPA 里没找到 Payload/*.app/Info.plist，可能不是标准 IPA")
        }
        let appDir = infoEntry.name.split(separator: "/").prefix(2).joined(separator: "/") + "/"

        let infoData = try extract(infoEntry, handle: handle)
        guard let plist = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw IPAImportError.message("Info.plist 里没有 CFBundleIdentifier，无法识别这个 IPA")
        }
        let name = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? bundleID
        let version = plist["CFBundleShortVersionString"] as? String

        let entry = AppEntry(name: name, bundleID: bundleID, category: .manual,
                             version: version, enumSource: "手动导入 IPA")

        // Loose icon PNGs declared in Info.plist first, then filename patterns.
        var declaredBases: [String] = []
        if let icons = plist["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            declaredBases.append(contentsOf: files)
        }
        if let files = plist["CFBundleIconFiles"] as? [String] {
            declaredBases.append(contentsOf: files)
        }
        if let single = plist["CFBundleIconFile"] as? String {
            declaredBases.append(single)
        }

        let appEntries = entries.filter { $0.name.hasPrefix(appDir) && !$0.name.dropFirst(appDir.count).contains("/") }
        var iconCandidates: [ZipEntryInfo] = []
        for candidate in appEntries where candidate.name.lowercased().hasSuffix(".png") {
            let fileName = String(candidate.name.dropFirst(appDir.count))
            let stem = String(fileName.dropLast(4))
            let declared = declaredBases.contains { base in
                stem == base || stem.hasPrefix(base + "@") || stem.hasPrefix(base + "~")
            }
            let patterned = stem.hasPrefix("AppIcon") || stem.hasPrefix("Icon")
            if declared || patterned {
                iconCandidates.append(candidate)
            }
        }

        // Pick the largest icon by pixel size (parse PNG IHDR), tie-break by file size.
        var best: (data: Data, pixels: Int)?
        for candidate in iconCandidates {
            guard let data = try? extract(candidate, handle: handle),
                  let pixels = pngPixelWidth(data) else { continue }
            if best == nil || pixels > best!.pixels {
                best = (data, pixels)
            }
        }

        if let best {
            // Re-encode through UIImage so Apple-optimized CgBI PNGs become
            // standard PNGs that open anywhere.
            if let image = UIImage(data: best.data), let png = image.pngData() {
                return IPAImportResult(entry: entry, iconPNG: png,
                                       message: "已导入「\(name)」并提取图标（\(best.pixels)×\(best.pixels)）")
            }
            return IPAImportResult(entry: entry, iconPNG: best.data,
                                   message: "已导入「\(name)」，图标为 Apple 优化格式，电脑上可能打不开")
        }

        let hasAssetsCar = appEntries.contains { $0.name.hasSuffix("Assets.car") }
        if hasAssetsCar {
            return IPAImportResult(entry: entry, iconPNG: nil,
                message: "已记录「\(name)」的 Bundle ID，但它的图标只存放在 Assets.car 里，本工具无法提取。可开启联网图标从 App Store 补全（签名/下架应用可能补不到）。")
        }
        return IPAImportResult(entry: entry, iconPNG: nil,
            message: "已记录「\(name)」的 Bundle ID，但 IPA 里没有松散的图标 PNG 文件。")
    }

    // MARK: - ZIP central directory via FileHandle

    private static func readCentralDirectory(handle: FileHandle, fileSize: UInt64) throws -> [ZipEntryInfo] {
        let tailLength = min(fileSize, 65_557)
        try handle.seek(toOffset: fileSize - tailLength)
        let tail = handle.readData(ofLength: Int(tailLength))
        var eocdIndex: Int?
        var i = tail.count - 22
        while i >= 0 {
            if tail.readUInt32(at: i) == 0x06054b50 {
                let commentLen = Int(tail.readUInt16(at: i + 20))
                if i + 22 + commentLen == tail.count {
                    eocdIndex = i
                    break
                }
            }
            i -= 1
        }
        guard let eocd = eocdIndex else {
            throw IPAImportError.message("不是有效的 ZIP/IPA 文件（找不到中央目录）")
        }
        var total = Int(tail.readUInt16(at: eocd + 10))
        var centralOffset = UInt64(tail.readUInt32(at: eocd + 16))
        var centralSize = UInt64(tail.readUInt32(at: eocd + 12))

        // ZIP64: values saturated at 0xFFFF/0xFFFFFFFF mean the real values
        // live in the ZIP64 end-of-central-directory record before the locator.
        if total == 0xFFFF || centralOffset == 0xFFFFFFFF || centralSize == 0xFFFFFFFF {
            // Locator is 20 bytes immediately before the classic EOCD.
            let locatorIndex = eocd - 20
            guard locatorIndex >= 0, tail.readUInt32(at: locatorIndex) == 0x07064b50 else {
                throw IPAImportError.message("这是 ZIP64 大文件，但定位记录不完整，暂不支持")
            }
            let zip64Offset = tail.readUInt64(at: locatorIndex + 8)
            try handle.seek(toOffset: zip64Offset)
            let record = handle.readData(ofLength: 56)
            guard record.count >= 56, record.readUInt32(at: 0) == 0x06064b50 else {
                throw IPAImportError.message("ZIP64 记录损坏，暂不支持这个文件")
            }
            total = Int(record.readUInt64(at: 32))
            centralSize = record.readUInt64(at: 40)
            centralOffset = record.readUInt64(at: 48)
        }

        guard centralSize <= 200_000_000 else {
            throw IPAImportError.message("IPA 中央目录异常过大，暂不支持")
        }
        try handle.seek(toOffset: centralOffset)
        let central = handle.readData(ofLength: Int(centralSize))
        var entries: [ZipEntryInfo] = []
        var offset = 0
        for _ in 0..<total {
            guard offset + 46 <= central.count, central.readUInt32(at: offset) == 0x02014b50 else {
                throw IPAImportError.message("IPA 中央目录不完整")
            }
            let flags = central.readUInt16(at: offset + 8)
            if flags & 0x0001 != 0 {
                throw IPAImportError.message("IPA 条目被加密，无法读取")
            }
            let method = central.readUInt16(at: offset + 10)
            var compressed = UInt64(central.readUInt32(at: offset + 20))
            var uncompressed = UInt64(central.readUInt32(at: offset + 24))
            let nameLen = Int(central.readUInt16(at: offset + 28))
            let extraLen = Int(central.readUInt16(at: offset + 30))
            let commentLen = Int(central.readUInt16(at: offset + 32))
            var localOffset = UInt64(central.readUInt32(at: offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLen + extraLen + commentLen <= central.count else {
                throw IPAImportError.message("IPA 中央目录越界")
            }
            let name = String(decoding: central[nameStart..<(nameStart + nameLen)], as: UTF8.self)

            // ZIP64 extra field (0x0001): 64-bit values in fixed order for
            // whichever fields were saturated.
            if uncompressed == 0xFFFFFFFF || compressed == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                var extraOffset = nameStart + nameLen
                let extraEnd = extraOffset + extraLen
                while extraOffset + 4 <= extraEnd {
                    let tag = central.readUInt16(at: extraOffset)
                    let size = Int(central.readUInt16(at: extraOffset + 2))
                    var valueOffset = extraOffset + 4
                    if tag == 0x0001 {
                        if uncompressed == 0xFFFFFFFF { uncompressed = central.readUInt64(at: valueOffset); valueOffset += 8 }
                        if compressed == 0xFFFFFFFF { compressed = central.readUInt64(at: valueOffset); valueOffset += 8 }
                        if localOffset == 0xFFFFFFFF { localOffset = central.readUInt64(at: valueOffset); valueOffset += 8 }
                    }
                    extraOffset += 4 + size
                }
            }

            entries.append(ZipEntryInfo(name: name, method: method,
                                        compressedSize: Int(compressed),
                                        uncompressedSize: Int(uncompressed),
                                        localHeaderOffset: Int(localOffset)))
            offset = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func extract(_ entry: ZipEntryInfo, handle: FileHandle) throws -> Data {
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        let header = handle.readData(ofLength: 30)
        guard header.count == 30, header.readUInt32(at: 0) == 0x04034b50 else {
            throw IPAImportError.message("IPA 本地文件头不完整：\(entry.name)")
        }
        let nameLen = Int(header.readUInt16(at: 26))
        let extraLen = Int(header.readUInt16(at: 28))
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset + 30 + nameLen + extraLen))
        let raw = handle.readData(ofLength: entry.compressedSize)
        guard raw.count == entry.compressedSize else {
            throw IPAImportError.message("IPA 数据不完整：\(entry.name)")
        }
        let data: Data
        switch entry.method {
        case 0: data = raw
        case 8: data = try Zip.inflate(raw, expectedSize: entry.uncompressedSize)
        default: throw IPAImportError.message("不支持的压缩方式 method \(entry.method)：\(entry.name)")
        }
        guard data.count == entry.uncompressedSize else {
            throw IPAImportError.message("解压大小不符：\(entry.name)")
        }
        return data
    }

    /// Pixel width from PNG IHDR (searched, since CgBI chunks precede IHDR).
    private static func pngPixelWidth(_ data: Data) -> Int? {
        let marker: [UInt8] = [0x49, 0x48, 0x44, 0x52] // "IHDR"
        guard data.count > 24 else { return nil }
        var i = 0
        while i + 8 < data.count {
            if data[i] == marker[0], data[i + 1] == marker[1],
               data[i + 2] == marker[2], data[i + 3] == marker[3] {
                let width = (Int(data[i + 4]) << 24) | (Int(data[i + 5]) << 16)
                    | (Int(data[i + 6]) << 8) | Int(data[i + 7])
                return width > 0 ? width : nil
            }
            i += 1
        }
        return nil
    }
}

extension Data {
    func readUInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(self[offset + i]) << (8 * i)
        }
        return value
    }
}
