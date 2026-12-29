import Compression
import Foundation

/// The entries of a zip, read from its central directory, and their bytes inflated up to a limit.
/// Refuses zip64, encrypted entries, methods other than stored and deflate, duplicate names and anything malformed.
struct StickerPackArchive: Sendable {
    struct Entry: Sendable {
        let method: Int
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
    }

    nonisolated static let maxEntries = 512

    let data: Data
    let entries: [String: Entry]

    nonisolated init?(_ data: Data, maxEntries: Int = Self.maxEntries) {
        let eocdSize = 22
        guard data.count >= eocdSize else { return nil }
        // The end record sits at the end, after a comment of up to 64 KB.
        let lowest = max(0, data.count - eocdSize - 0xFFFF)
        guard
            let end = stride(from: data.count - eocdSize, through: lowest, by: -1).first(where: {
                Self.u32(data, $0) == 0x0605_4b50
            }),
            Self.u16(data, end + 4) == 0, Self.u16(data, end + 6) == 0
        else { return nil }
        let count = Self.u16(data, end + 10)
        let directorySize = Self.u32(data, end + 12)
        let directoryOffset = Self.u32(data, end + 16)
        // 0xFFFF and 0xFFFFFFFF mean the real values are in a zip64 record.
        guard count != 0xFFFF, count == Self.u16(data, end + 8), count <= maxEntries,
            directoryOffset != 0xFFFF_FFFF, directoryOffset + directorySize <= end
        else { return nil }
        var entries: [String: Entry] = [:]
        var offset = directoryOffset
        let directoryEnd = directoryOffset + directorySize
        for _ in 0..<count {
            guard offset + 46 <= directoryEnd, Self.u32(data, offset) == 0x0201_4b50 else { return nil }
            let flags = Self.u16(data, offset + 8)
            let method = Self.u16(data, offset + 10)
            let compressedSize = Self.u32(data, offset + 20)
            let size = Self.u32(data, offset + 24)
            let nameLength = Self.u16(data, offset + 28)
            let next = offset + 46 + nameLength + Self.u16(data, offset + 30) + Self.u16(data, offset + 32)
            let headerOffset = Self.u32(data, offset + 42)
            guard flags & 1 == 0, method == 0 || method == 8, compressedSize != 0xFFFF_FFFF, size != 0xFFFF_FFFF,
                headerOffset != 0xFFFF_FFFF, headerOffset + compressedSize <= directoryOffset, next <= directoryEnd,
                let name = String(
                    bytes: data[data.startIndex + offset + 46..<data.startIndex + offset + 46 + nameLength],
                    encoding: .utf8),
                entries[name] == nil
            else { return nil }
            entries[name] = Entry(method: method, compressedSize: compressedSize, size: size, headerOffset: headerOffset)
            offset = next
        }
        self.data = data
        self.entries = entries
    }

    /// The entry's bytes; nil when it is missing, larger than `limit`, or doesn't unpack to the size the directory
    /// gives. A leading slash is refused.
    nonisolated func read(_ path: String, limit: Int) -> Data? {
        guard !path.hasPrefix("/") else { return nil }
        // The same exact key `pack(in:)` checked, so the size it summed is the size read here.
        guard let entry = entries[path], entry.size <= limit, Self.u32(data, entry.headerOffset) == 0x0403_4b50 else {
            return nil
        }
        let start = entry.headerOffset + 30 + Self.u16(data, entry.headerOffset + 26) + Self.u16(data, entry.headerOffset + 28)
        guard start + entry.compressedSize <= data.count else { return nil }
        let compressed = data[data.startIndex + start..<data.startIndex + start + entry.compressedSize]
        guard entry.method == 8 else { return entry.compressedSize == entry.size ? Data(compressed) : nil }
        guard entry.size > 0 else { return nil }
        // One spare byte: a stream longer than the directory says fills it and is refused rather than cut.
        var output = [UInt8](repeating: 0, count: entry.size + 1)
        let written = compressed.withUnsafeBytes { source in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(&output, entry.size + 1, base, source.count, nil, COMPRESSION_ZLIB)
        }
        return written == entry.size ? Data(output[..<entry.size]) : nil
    }

    /// Little-endian integers; 0 past the end, which every caller then refuses.
    private nonisolated static func u16(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 2 <= data.count else { return 0 }
        let i = data.startIndex + offset
        return Int(data[i]) | Int(data[i + 1]) << 8
    }

    private nonisolated static func u32(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let i = data.startIndex + offset
        return Int(data[i]) | Int(data[i + 1]) << 8 | Int(data[i + 2]) << 16 | Int(data[i + 3]) << 24
    }
}
