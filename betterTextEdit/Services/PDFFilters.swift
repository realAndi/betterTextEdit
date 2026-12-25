import Compression
import Foundation

/// Undoes the encodings a PDF stream can be wrapped in.
///
/// A stream names its filters in `/Filter`, innermost first, and their settings
/// in `/DecodeParms`. Nearly everything modern is `FlateDecode`; the rest are
/// here because a file that uses one of them would otherwise be unreadable, and
/// an editor that can only open the files it wrote itself is not an editor.
///
/// Image-only filters — `DCTDecode`, `JPXDecode`, `CCITTFaxDecode`, `JBIG2Decode`
/// — are deliberately *not* undone: their output is a picture, not bytes any
/// caller here wants, and `PDFImageExtractor` already goes through Core Graphics
/// for those. Hitting one returns nil rather than a plausible-looking mess.
enum PDFFilters {
    /// Filters whose output is an encoded image rather than plain bytes.
    static let imageFilters: Set<String> = [
        "DCTDecode", "DCT", "JPXDecode", "CCITTFaxDecode", "CCF", "JBIG2Decode",
    ]

    /// Runs a stream's filter chain in order.
    ///
    /// `resolve` follows indirect references, which `/Filter` and `/DecodeParms`
    /// are both allowed to be.
    static func decode(_ stream: PDFStream, resolve: (PDFValue) -> PDFValue) -> Data? {
        let filters = resolve(stream.dictionary["Filter"] ?? .null).asArray.compactMap {
            resolve($0).nameValue
        }
        guard !filters.isEmpty else { return stream.raw }

        let parameters = resolve(stream.dictionary["DecodeParms"] ?? stream.dictionary["DP"] ?? .null).asArray

        var data = stream.raw
        for (index, filter) in filters.enumerated() {
            guard !imageFilters.contains(filter) else { return nil }

            let parms = index < parameters.count
                ? resolve(parameters[index]).dictionaryValue ?? [:]
                : [:]

            guard let next = apply(filter, to: data) else { return nil }
            data = undoPredictor(next, parms: parms, resolve: resolve)
        }
        return data
    }

    private static func apply(_ filter: String, to data: Data) -> Data? {
        switch filter {
        case "FlateDecode", "Fl": inflate(data)
        case "LZWDecode", "LZW": lzwDecode(data, earlyChange: 1)
        case "ASCIIHexDecode", "AHx": asciiHexDecode(data)
        case "ASCII85Decode", "A85": ascii85Decode(data)
        case "RunLengthDecode", "RL": runLengthDecode(data)
        // A filter nobody has heard of, or `Crypt`, which means the document is
        // encrypted and this is not the layer that should be guessing.
        default: nil
        }
    }

    // MARK: - Flate

    /// Inflates a zlib stream through the Compression framework.
    ///
    /// `COMPRESSION_ZLIB` is a slight misnomer: it is *raw* DEFLATE, with no
    /// zlib wrapper, while PDF's FlateDecode is the wrapped form. The two-byte
    /// header comes off first when it's actually there — some writers omit it,
    /// so its presence is checked rather than assumed.
    static func inflate(_ data: Data) -> Data? {
        var input = Data(data)
        if input.count >= 2 {
            let low = input[input.startIndex], high = input[input.startIndex + 1]
            if low & 0x0F == 8, (UInt16(low) << 8 | UInt16(high)) % 31 == 0 {
                input = Data(input.dropFirst(2))
            }
        }
        guard !input.isEmpty else { return Data() }

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }

        let capacity = 64 * 1024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }

        return input.withUnsafeBytes { raw -> Data? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = base
            stream.src_size = raw.count

            var output = Data()
            var status = COMPRESSION_STATUS_OK
            repeat {
                stream.dst_ptr = destination
                stream.dst_size = capacity
                status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                switch status {
                case COMPRESSION_STATUS_OK, COMPRESSION_STATUS_END:
                    output.append(destination, count: capacity - stream.dst_size)
                default:
                    // Truncated or corrupt. Whatever decoded cleanly before the
                    // damage is still worth more than nothing.
                    return output.isEmpty ? nil : output
                }
            } while status == COMPRESSION_STATUS_OK
            return output
        }
    }

    /// Deflates to the zlib-wrapped form PDF expects, which means putting back
    /// the header and the Adler-32 that `COMPRESSION_ZLIB` leaves off.
    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }

        let capacity = 64 * 1024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }

        let body: Data? = data.withUnsafeBytes { raw -> Data? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = base
            stream.src_size = raw.count

            var output = Data()
            var status = COMPRESSION_STATUS_OK
            repeat {
                stream.dst_ptr = destination
                stream.dst_size = capacity
                status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else { return nil }
                output.append(destination, count: capacity - stream.dst_size)
            } while status == COMPRESSION_STATUS_OK
            return output
        }
        guard let body else { return nil }

        var out = Data([0x78, 0x9C]) // deflate, 32K window, default compression
        out.append(body)
        var checksum = adler32(data).bigEndian
        withUnsafeBytes(of: &checksum) { out.append(contentsOf: $0) }
        return out
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return b << 16 | a
    }

    // MARK: - Predictors

    /// Undoes the row-wise differencing that `/Predictor` applies on top of
    /// Flate and LZW.
    ///
    /// This is not an optional nicety: cross-reference streams are written with
    /// PNG predictor 12 nearly universally, so a parser that skips this reads
    /// every object offset wrong.
    static func undoPredictor(_ data: Data, parms: [String: PDFValue], resolve: (PDFValue) -> PDFValue) -> Data {
        let predictor = resolve(parms["Predictor"] ?? .null).intValue ?? 1
        guard predictor > 1 else { return data }

        let colors = resolve(parms["Colors"] ?? .null).intValue ?? 1
        let bits = resolve(parms["BitsPerComponent"] ?? .null).intValue ?? 8
        let columns = resolve(parms["Columns"] ?? .null).intValue ?? 1
        guard colors > 0, bits > 0, columns > 0 else { return data }

        let pixel = max(1, (colors * bits + 7) / 8)
        let rowLength = (columns * colors * bits + 7) / 8
        guard rowLength > 0 else { return data }

        var bytes = [UInt8](data)

        // TIFF predictor 2: horizontal differencing, no per-row tag byte.
        if predictor == 2 {
            guard bits == 8 else { return data }
            var row = 0
            while row + rowLength <= bytes.count {
                for index in (row + pixel) ..< (row + rowLength) {
                    bytes[index] = bytes[index] &+ bytes[index - pixel]
                }
                row += rowLength
            }
            return Data(bytes)
        }

        // PNG predictors 10–15: every row carries its filter type up front.
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var previous = [UInt8](repeating: 0, count: rowLength)
        var current = [UInt8](repeating: 0, count: rowLength)
        var index = 0

        while index < bytes.count {
            let type = bytes[index]
            index += 1
            let available = min(rowLength, bytes.count - index)
            guard available > 0 else { break }
            for offset in 0 ..< available { current[offset] = bytes[index + offset] }
            if available < rowLength {
                for offset in available ..< rowLength { current[offset] = 0 }
            }
            index += available

            switch type {
            case 0:
                break
            case 1:
                for offset in pixel ..< rowLength { current[offset] = current[offset] &+ current[offset - pixel] }
            case 2:
                for offset in 0 ..< rowLength { current[offset] = current[offset] &+ previous[offset] }
            case 3:
                for offset in 0 ..< rowLength {
                    let left = offset >= pixel ? Int(current[offset - pixel]) : 0
                    current[offset] = current[offset] &+ UInt8((left + Int(previous[offset])) / 2)
                }
            case 4:
                for offset in 0 ..< rowLength {
                    let left = offset >= pixel ? Int(current[offset - pixel]) : 0
                    let up = Int(previous[offset])
                    let corner = offset >= pixel ? Int(previous[offset - pixel]) : 0
                    let estimate = left + up - corner
                    let dLeft = abs(estimate - left), dUp = abs(estimate - up), dCorner = abs(estimate - corner)
                    let nearest = (dLeft <= dUp && dLeft <= dCorner) ? left : (dUp <= dCorner ? up : corner)
                    current[offset] = current[offset] &+ UInt8(nearest & 0xFF)
                }
            default:
                break
            }

            out.append(contentsOf: current)
            swap(&previous, &current)
        }
        return Data(out)
    }

    // MARK: - The older filters

    static func asciiHexDecode(_ data: Data) -> Data {
        var out = Data()
        var pending: UInt8?
        for byte in data {
            if byte == 0x3E { break } // '>'
            guard let digit = PDFLexer.hexDigit(byte) else { continue }
            if let high = pending {
                out.append(high << 4 | digit)
                pending = nil
            } else {
                pending = digit
            }
        }
        if let high = pending { out.append(high << 4) }
        return out
    }

    static func ascii85Decode(_ data: Data) -> Data {
        var out = [UInt8]()
        var group = [UInt32]()
        var bytes = [UInt8](data)

        // An optional `<~` lead-in, which PostScript uses and PDF tolerates.
        if bytes.count >= 2, bytes[0] == 0x3C, bytes[1] == 0x7E { bytes.removeFirst(2) }

        func flush(_ group: [UInt32], count: Int) {
            var padded = group
            while padded.count < 5 { padded.append(84) }
            var value: UInt32 = 0
            for digit in padded { value = value &* 85 &+ digit }
            let quad = [
                UInt8(truncatingIfNeeded: value >> 24),
                UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 8),
                UInt8(truncatingIfNeeded: value),
            ]
            out.append(contentsOf: quad.prefix(count))
        }

        for byte in bytes {
            if byte == 0x7E { break } // '~>' terminator
            if PDFLexer.isWhitespace(byte) { continue }
            if byte == 0x7A, group.isEmpty { // 'z' stands for four zero bytes
                out.append(contentsOf: [0, 0, 0, 0])
                continue
            }
            guard byte >= 0x21, byte <= 0x75 else { continue }
            group.append(UInt32(byte - 0x21))
            if group.count == 5 {
                flush(group, count: 4)
                group.removeAll(keepingCapacity: true)
            }
        }
        // A trailing partial group encodes one fewer byte than it has digits.
        if group.count > 1 { flush(group, count: group.count - 1) }
        return Data(out)
    }

    static func runLengthDecode(_ data: Data) -> Data {
        var out = [UInt8]()
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            if length == 128 { break } // end of data
            if length < 128 {
                let count = length + 1
                guard index + count <= bytes.count else {
                    out.append(contentsOf: bytes[index...])
                    break
                }
                out.append(contentsOf: bytes[index ..< index + count])
                index += count
            } else {
                guard index < bytes.count else { break }
                out.append(contentsOf: repeatElement(bytes[index], count: 257 - length))
                index += 1
            }
        }
        return Data(out)
    }

    /// The variable-code-width LZW that PDF inherited from TIFF.
    ///
    /// `EarlyChange` is the one detail worth knowing: with its default of 1 the
    /// code width grows one entry *before* the table is actually full, and a
    /// decoder that gets it wrong produces plausible garbage rather than an
    /// obvious failure.
    static func lzwDecode(_ data: Data, earlyChange: Int) -> Data {
        func freshTable() -> [[UInt8]] { (0 ..< 256).map { [UInt8($0)] } + [[], []] }

        var out = [UInt8]()
        var table = freshTable()
        var codeLength = 9
        var previous: [UInt8]?
        var buffer = 0
        var bits = 0

        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= codeLength {
                let code = (buffer >> (bits - codeLength)) & ((1 << codeLength) - 1)
                bits -= codeLength

                if code == 256 {
                    table = freshTable()
                    codeLength = 9
                    previous = nil
                    continue
                }
                if code == 257 { return Data(out) }

                let entry: [UInt8]
                if code < table.count, !table[code].isEmpty {
                    entry = table[code]
                } else if let previous, !previous.isEmpty {
                    entry = previous + [previous[0]]
                } else {
                    return Data(out)
                }

                out.append(contentsOf: entry)
                if let previous { table.append(previous + [entry[0]]) }
                previous = entry

                if table.count + earlyChange >= (1 << codeLength), codeLength < 12 { codeLength += 1 }
            }
        }
        return Data(out)
    }
}
