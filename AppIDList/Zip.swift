import Foundation
import Compression

// Minimal ZIP support with no third-party dependencies.
// Writer: stored (no compression) entries — fine for PNG/CSV export.
// Reader: central-directory parsing, stored + deflate entries (for IPA import).

enum ZipError: LocalizedError {
    case notAZip
    case unsupported(String)
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .notAZip: return "不是有效的 ZIP/IPA 文件"
        case .unsupported(let s): return "不支持的压缩方式：\(s)"
        case .corrupt(let s): return "文件损坏：\(s)"
        }
    }
}

struct ZipEntryInfo {
    let name: String
    let method: UInt16
    let compressedSize: Int
    let uncompressedSize: Int
    let localHeaderOffset: Int
}

enum Zip {
    // MARK: - CRC32
    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    // MARK: - Writer (stored)
    static func makeZip(entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        // Fixed DOS date/time: 2026-01-01 00:00:00
        let dosTime: UInt16 = 0
        let dosDate: UInt16 = UInt16(((2026 - 1980) << 9) | (1 << 5) | 1)

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let offset = UInt32(out.count)

            out.appendUInt32(0x04034b50) // local file header
            out.appendUInt16(20)         // version needed
            out.appendUInt16(0x0800)     // UTF-8 filename flag
            out.appendUInt16(0)          // method: stored
            out.appendUInt16(dosTime)
            out.appendUInt16(dosDate)
            out.appendUInt32(crc)
            out.appendUInt32(size)
            out.appendUInt32(size)
            out.appendUInt16(UInt16(nameData.count))
            out.appendUInt16(0)          // extra length
            out.append(nameData)
            out.append(entry.data)

            central.appendUInt32(0x02014b50) // central directory header
            central.appendUInt16(20)         // version made by
            central.appendUInt16(20)         // version needed
            central.appendUInt16(0x0800)
            central.appendUInt16(0)
            central.appendUInt16(dosTime)
            central.appendUInt16(dosDate)
            central.appendUInt32(crc)
            central.appendUInt32(size)
            central.appendUInt32(size)
            central.appendUInt16(UInt16(nameData.count))
            central.appendUInt16(0) // extra
            central.appendUInt16(0) // comment
            central.appendUInt16(0) // disk number
            central.appendUInt16(0) // internal attrs
            central.appendUInt32(0) // external attrs
            central.appendUInt32(offset)
            central.append(nameData)
        }

        let centralOffset = UInt32(out.count)
        out.append(central)
        out.appendUInt32(0x06054b50) // end of central directory
        out.appendUInt16(0)
        out.appendUInt16(0)
        out.appendUInt16(UInt16(entries.count))
        out.appendUInt16(UInt16(entries.count))
        out.appendUInt32(UInt32(central.count))
        out.appendUInt32(centralOffset)
        out.appendUInt16(0)
        return out
    }

    // MARK: - Reader
    static func listEntries(in data: Data) throws -> [ZipEntryInfo] {
        guard data.count >= 22 else { throw ZipError.notAZip }
        // Find End Of Central Directory by scanning backwards.
        let scanStart = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var i = data.count - 22
        while i >= scanStart {
            if data.readUInt32(at: i) == 0x06054b50 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else { throw ZipError.notAZip }
        let total = Int(data.readUInt16(at: eocd + 10))
        var offset = Int(data.readUInt32(at: eocd + 16))
        var entries: [ZipEntryInfo] = []
        for _ in 0..<total {
            guard offset + 46 <= data.count, data.readUInt32(at: offset) == 0x02014b50 else {
                throw ZipError.corrupt("中央目录不完整")
            }
            let method = data.readUInt16(at: offset + 10)
            let compressed = Int(data.readUInt32(at: offset + 20))
            let uncompressed = Int(data.readUInt32(at: offset + 24))
            let nameLen = Int(data.readUInt16(at: offset + 28))
            let extraLen = Int(data.readUInt16(at: offset + 30))
            let commentLen = Int(data.readUInt16(at: offset + 32))
            let localOffset = Int(data.readUInt32(at: offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLen <= data.count else { throw ZipError.corrupt("文件名越界") }
            let name = String(decoding: data[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            entries.append(ZipEntryInfo(name: name, method: method,
                                        compressedSize: compressed,
                                        uncompressedSize: uncompressed,
                                        localHeaderOffset: localOffset))
            offset = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }

    static func extract(_ entry: ZipEntryInfo, from data: Data) throws -> Data {
        let offset = entry.localHeaderOffset
        guard offset + 30 <= data.count, data.readUInt32(at: offset) == 0x04034b50 else {
            throw ZipError.corrupt("本地文件头不完整：\(entry.name)")
        }
        let nameLen = Int(data.readUInt16(at: offset + 26))
        let extraLen = Int(data.readUInt16(at: offset + 28))
        let dataStart = offset + 30 + nameLen + extraLen
        let dataEnd = dataStart + entry.compressedSize
        guard dataEnd <= data.count else { throw ZipError.corrupt("数据越界：\(entry.name)") }
        let raw = data.subdata(in: dataStart..<dataEnd)
        switch entry.method {
        case 0:
            return raw
        case 8:
            return try inflate(raw, expectedSize: entry.uncompressedSize)
        default:
            throw ZipError.unsupported("method \(entry.method)（\(entry.name)）")
        }
    }

    static func inflate(_ raw: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { return Data() }
        var dst = Data(count: expectedSize)
        let written: Int = dst.withUnsafeMutableBytes { dstBuffer in
            raw.withUnsafeBytes { srcBuffer in
                guard let dstPtr = dstBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcPtr = srcBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                // COMPRESSION_ZLIB in Apple's Compression framework is raw DEFLATE,
                // which is what ZIP entries use.
                return compression_decode_buffer(dstPtr, expectedSize, srcPtr, raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else {
            throw ZipError.corrupt("解压失败（期望 \(expectedSize) 字节，实际 \(written)）")
        }
        return dst
    }
}

extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 2))
    }
    mutating func appendUInt32(_ value: UInt32) {
        var v = value.littleEndian
        append(Data(bytes: &v, count: 4))
    }
    func readUInt16(at offset: Int) -> UInt16 {
        let lo = UInt16(self[offset])
        let hi = UInt16(self[offset + 1])
        return lo | (hi << 8)
    }
    func readUInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value |= UInt32(self[offset + i]) << (8 * i)
        }
        return value
    }
}
