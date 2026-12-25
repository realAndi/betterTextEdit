import CoreGraphics
import Foundation

/// Turns `PDFValue`s back into the bytes a PDF file is made of.
///
/// The reader is deliberately forgiving; the writer is the opposite. Anything
/// it emits has to be something every reader in the world accepts, because a
/// file that only betterTextEdit can open is a file the user has lost.
enum PDFObjectWriter {
    // MARK: - Numbers

    /// Formats a real the way PDF requires: a plain decimal, never an exponent.
    ///
    /// `"\(1e-7)"` in Swift is `1e-07`, which is not a PDF number and which
    /// some readers treat as the end of the object.
    static func number(_ value: CGFloat) -> String {
        guard value.isFinite else { return "0" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int(value))
        }
        var text = String(format: "%.5f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text.isEmpty || text == "-" ? "0" : text
    }

    // MARK: - Values

    static func data(for value: PDFValue) -> Data {
        var out = Data()
        append(value, to: &out)
        return out
    }

    static func append(_ value: PDFValue, to out: inout Data) {
        switch value {
        case .null:
            out.append(contentsOf: Array("null".utf8))
        case let .bool(flag):
            out.append(contentsOf: Array((flag ? "true" : "false").utf8))
        case let .integer(number):
            out.append(contentsOf: Array(String(number).utf8))
        case let .real(number):
            out.append(contentsOf: Array(self.number(CGFloat(number)).utf8))
        case let .name(name):
            out.append(contentsOf: Array(escaped(name: name).utf8))
        case let .string(bytes):
            appendString(bytes, to: &out)
        case let .array(items):
            out.append(0x5B) // [
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(0x20) }
                append(item, to: &out)
            }
            out.append(0x5D) // ]
        case let .dictionary(dictionary):
            appendDictionary(dictionary, to: &out)
        case let .stream(stream):
            appendDictionary(stream.dictionary, to: &out)
            out.append(contentsOf: Array("\nstream\n".utf8))
            out.append(stream.raw)
            out.append(contentsOf: Array("\nendstream".utf8))
        case let .reference(number, generation):
            out.append(contentsOf: Array("\(number) \(generation) R".utf8))
        }
    }

    private static func appendDictionary(_ dictionary: [String: PDFValue], to out: inout Data) {
        out.append(contentsOf: Array("<<".utf8))
        // Sorted so the same document written twice produces the same bytes,
        // which is what makes a round-trip test meaningful.
        for key in dictionary.keys.sorted() {
            out.append(contentsOf: Array(escaped(name: key).utf8))
            out.append(0x20)
            append(dictionary[key] ?? .null, to: &out)
        }
        out.append(contentsOf: Array(">>".utf8))
    }

    /// Names escape anything that isn't a regular character.
    static func escaped(name: String) -> String {
        var out = "/"
        for byte in Array(name.utf8) {
            if PDFLexer.isRegular(byte), byte > 0x20, byte < 0x7F, byte != 0x23 {
                out.append(Character(Unicode.Scalar(byte)))
            } else {
                out += String(format: "#%02X", byte)
            }
        }
        return out
    }

    /// Strings go out as hex when the literal form would be mostly escapes.
    private static func appendString(_ bytes: Data, to out: inout Data) {
        let printable = bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        if printable {
            out.append(0x28) // (
            for byte in bytes {
                if byte == 0x28 || byte == 0x29 || byte == 0x5C { out.append(0x5C) }
                out.append(byte)
            }
            out.append(0x29) // )
        } else {
            out.append(0x3C) // <
            out.append(contentsOf: Array(bytes.map { String(format: "%02X", $0) }.joined().utf8))
            out.append(0x3E) // >
        }
    }

    // MARK: - Indirect objects

    /// Writes `N G obj … endobj`.
    ///
    /// The generation defaults to zero because that is what an object being
    /// written for the first time has. Replacing one the file already defines
    /// means repeating the generation it was given there — the pair is what
    /// every reference to it names.
    static func indirectObject(number: Int, generation: Int = 0, value: PDFValue) -> Data {
        var out = Data(Array("\(number) \(generation) obj\n".utf8))
        append(value, to: &out)
        out.append(contentsOf: Array("\nendobj\n".utf8))
        return out
    }

    /// Wraps bytes as a stream object, compressing when that actually helps.
    ///
    /// A content stream is highly redundant text and Flate typically takes it
    /// to a fifth of its size, but a short one can come out *larger* once the
    /// zlib header and checksum are counted, so the uncompressed form wins by
    /// default and compression has to earn its place.
    static func stream(_ body: Data, extra: [String: PDFValue] = [:], compress: Bool = true) -> PDFStream {
        var dictionary = extra
        if compress, body.count > 128, let deflated = PDFFilters.deflate(body), deflated.count < body.count {
            dictionary["Filter"] = .name("FlateDecode")
            dictionary["Length"] = .integer(deflated.count)
            return PDFStream(dictionary: dictionary, raw: deflated)
        }
        dictionary["Length"] = .integer(body.count)
        return PDFStream(dictionary: dictionary, raw: body)
    }
}
