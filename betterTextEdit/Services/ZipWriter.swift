import Compression
import Foundation

/// A minimal ZIP writer — the other half of `ZipArchive`, and just as small.
///
/// Office packages are ZIP files, and macOS still has no public ZIP API, so a
/// `.docx` written here is assembled by hand: one local header and one central
/// directory entry per part, DEFLATE through `libcompression` — whose
/// `COMPRESSION_ZLIB` is exactly the raw stream ZIP stores — and a CRC-32 of
/// the uncompressed bytes, which ZIP requires and Foundation doesn't provide.
///
/// Only what a package needs: no ZIP64, no encryption, no data descriptors. A
/// document is a handful of parts well under 4 GB. Parts go out in the order
/// they were added, which matters once: `[Content_Types].xml` is expected first
/// by some readers, so callers add it first.
struct ZipWriter {
    struct Entry {
        let name: String
        let data: Data
        let compress: Bool
    }

    private(set) var entries: [Entry] = []

    /// The timestamp stamped on every entry. Injectable so a test can produce
    /// byte-identical archives.
    var date: Date

    init(date: Date = Date()) {
        self.date = date
    }

    /// Adds one part. `compress: false` stores it as-is, which is right for
    /// bytes that are already compressed — a JPEG or PNG in `word/media/`.
    mutating func add(_ name: String, _ data: Data, compress: Bool = true) {
        entries.append(Entry(name: name, data: data, compress: compress))
    }

    /// The finished archive.
    func finish() -> Data {
        var out = Data()
        var directory = Data()
        let (dosTime, dosDate) = Self.dosTimestamp(date)

        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = Self.crc32(entry.data)

            // Store rather than deflate when deflating wouldn't help; ZIP
            // readers are fine either way, and a stored entry is simpler.
            var method: UInt16 = 0
            var payload = entry.data
            if entry.compress, !entry.data.isEmpty,
               let deflated = Self.deflate(entry.data), deflated.count < entry.data.count {
                method = 8
                payload = deflated
            }

            let headerOffset = out.count

            // Local file header.
            out.append(le32(0x0403_4B50))
            out.append(le16(20)) // version needed: 2.0 (deflate)
            out.append(le16(0x0800)) // flags: names are UTF-8
            out.append(le16(method))
            out.append(le16(dosTime))
            out.append(le16(dosDate))
            out.append(le32(crc))
            out.append(le32(UInt32(payload.count)))
            out.append(le32(UInt32(entry.data.count)))
            out.append(le16(UInt16(name.count)))
            out.append(le16(0)) // extra
            out.append(name)
            out.append(payload)

            // Central directory record for the same entry.
            directory.append(le32(0x0201_4B50))
            directory.append(le16(20)) // version made by
            directory.append(le16(20)) // version needed
            directory.append(le16(0x0800))
            directory.append(le16(method))
            directory.append(le16(dosTime))
            directory.append(le16(dosDate))
            directory.append(le32(crc))
            directory.append(le32(UInt32(payload.count)))
            directory.append(le32(UInt32(entry.data.count)))
            directory.append(le16(UInt16(name.count)))
            directory.append(le16(0)) // extra
            directory.append(le16(0)) // comment
            directory.append(le16(0)) // disk number
            directory.append(le16(0)) // internal attributes
            directory.append(le32(0)) // external attributes
            directory.append(le32(UInt32(headerOffset)))
            directory.append(name)
        }

        let directoryOffset = out.count
        out.append(directory)

        // End of central directory.
        out.append(le32(0x0605_4B50))
        out.append(le16(0)) // this disk
        out.append(le16(0)) // directory disk
        out.append(le16(UInt16(entries.count)))
        out.append(le16(UInt16(entries.count)))
        out.append(le32(UInt32(directory.count)))
        out.append(le32(UInt32(directoryOffset)))
        out.append(le16(0)) // comment
        return out
    }

    // MARK: - Deflate

    /// Raw DEFLATE, as ZIP method 8 wants it. `nil` when compression failed,
    /// which the caller answers by storing the bytes instead.
    static func deflate(_ source: Data) -> Data? {
        guard !source.isEmpty else { return nil }
        // Incompressible input can grow a little; leave room for that.
        let capacity = source.count + source.count / 8 + 1024
        var destination = Data(count: capacity)
        let written = destination.withUnsafeMutableBytes { output -> Int in
            source.withUnsafeBytes { input -> Int in
                guard let outputBase = output.bindMemory(to: UInt8.self).baseAddress,
                      let inputBase = input.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(
                    outputBase, capacity,
                    inputBase, source.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        return destination.prefix(written)
    }

    // MARK: - CRC-32

    private static let crcTable: [UInt32] = (0 ..< 256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0 ..< 8 {
            value = (value & 1) == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    /// The CRC-32 ZIP records for each entry (IEEE 802.3, the same one gzip uses).
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - DOS timestamps

    /// ZIP still records times the way MS-DOS did: two 16-bit fields, two-second
    /// resolution, and no year before 1980.
    private static func dosTimestamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max((parts.year ?? 1980) - 1980, 0)
        let time = UInt16(((parts.hour ?? 0) << 11) | ((parts.minute ?? 0) << 5) | ((parts.second ?? 0) / 2))
        let day = UInt16((min(year, 127) << 9) | ((parts.month ?? 1) << 5) | (parts.day ?? 1))
        return (time, day)
    }

    // MARK: - Little-endian writes

    private func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    private func le32(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8(value >> 24),
        ])
    }
}
