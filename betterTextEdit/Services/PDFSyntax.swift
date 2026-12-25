import Foundation

/// The PDF object model, and the lexer and parser that read it.
///
/// PDFKit and Core Graphics both hand back a *resolved* view of a document —
/// dictionaries and streams with the references already followed — which is
/// everything you need to draw a page and nothing you need to rewrite one.
/// Editing a PDF in place means knowing which object number a stream lives at,
/// what its bytes were before any filter ran, and where the cross-reference
/// table starts. None of that is reachable through the framework, so the file
/// is parsed here instead.
///
/// Nothing in this file resolves an indirect reference. That needs the
/// cross-reference table, which is `PDFFile`'s job.

// MARK: - Values

/// One value from a PDF's object graph.
///
/// Eight basic types, plus the indirect reference — `12 0 R` — that stitches
/// them together.
indirect enum PDFValue: Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case real(Double)
    /// A string's *decoded* bytes. Whether the file spelled it `(a\)b)` or
    /// `<612962>` is not recorded, and does not need to be: the writer picks
    /// its own spelling.
    case string(Data)
    case name(String)
    case array([PDFValue])
    case dictionary([String: PDFValue])
    case stream(PDFStream)
    case reference(number: Int, generation: Int)
}

/// A stream's dictionary and its bytes *exactly as they sat in the file* —
/// still compressed, still encoded.
///
/// Decoding needs the filter chain, and some filters take parameters that are
/// themselves indirect, so it happens on `PDFFile` where references resolve.
struct PDFStream: Equatable {
    var dictionary: [String: PDFValue]
    var raw: Data
}

extension PDFValue {
    var intValue: Int? {
        switch self {
        case let .integer(value): value
        case let .real(value): Int(value)
        default: nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .integer(value): Double(value)
        case let .real(value): value
        default: nil
        }
    }

    var boolValue: Bool? { if case let .bool(value) = self { value } else { nil } }
    var nameValue: String? { if case let .name(value) = self { value } else { nil } }
    var stringBytes: Data? { if case let .string(value) = self { value } else { nil } }
    var arrayValue: [PDFValue]? { if case let .array(value) = self { value } else { nil } }
    var streamValue: PDFStream? { if case let .stream(value) = self { value } else { nil } }

    /// Dictionaries and streams both answer here: a stream *is* a dictionary
    /// with bytes attached, and almost every caller wants the dictionary.
    var dictionaryValue: [String: PDFValue]? {
        switch self {
        case let .dictionary(value): value
        case let .stream(value): value.dictionary
        default: nil
        }
    }

    var referenceValue: (number: Int, generation: Int)? {
        if case let .reference(number, generation) = self { (number, generation) } else { nil }
    }

    var isNull: Bool { self == .null }

    /// A value that is either one item or an array of them — `/Filter` being
    /// the one everybody meets first — read uniformly as a list.
    var asArray: [PDFValue] {
        switch self {
        case .null: []
        case let .array(items): items
        default: [self]
        }
    }
}

// MARK: - Lexing

enum PDFToken: Equatable {
    case integer(Int)
    case real(Double)
    case string(Data)
    case name(String)
    case arrayStart, arrayEnd
    case dictionaryStart, dictionaryEnd
    case braceOpen, braceClose
    /// A bare keyword: `obj`, `R`, `true`, and every content-stream operator.
    case keyword(String)
}

/// Splits PDF syntax into tokens.
///
/// The same grammar covers file objects and content streams — the difference
/// is only which keywords are expected — so both parsers sit on this one lexer.
struct PDFLexer {
    let bytes: [UInt8]
    private(set) var index: Int

    init(_ bytes: [UInt8], at index: Int = 0) {
        self.bytes = bytes
        self.index = min(max(index, 0), bytes.count)
    }

    var isAtEnd: Bool { index >= bytes.count }

    mutating func seek(to index: Int) { self.index = min(max(index, 0), bytes.count) }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x00 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D || byte == 0x20
    }

    static func isDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: true
        default: false
        }
    }

    static func isRegular(_ byte: UInt8) -> Bool { !isWhitespace(byte) && !isDelimiter(byte) }

    static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: byte - 0x30
        case 0x41 ... 0x46: byte - 0x41 + 10
        case 0x61 ... 0x66: byte - 0x61 + 10
        default: nil
        }
    }

    /// Steps over whitespace and comments.
    mutating func skipWhitespace() {
        while index < bytes.count {
            let byte = bytes[index]
            if Self.isWhitespace(byte) {
                index += 1
            } else if byte == 0x25 { // '%' runs to the end of the line
                while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D { index += 1 }
            } else {
                return
            }
        }
    }

    mutating func next() -> PDFToken? {
        // Stray delimiters are skipped rather than recursed over: a file full
        // of unbalanced brackets should not be able to overflow the stack.
        while true {
            skipWhitespace()
            guard index < bytes.count else { return nil }
            let byte = bytes[index]

            switch byte {
            case 0x5B: index += 1; return .arrayStart
            case 0x5D: index += 1; return .arrayEnd
            case 0x7B: index += 1; return .braceOpen
            case 0x7D: index += 1; return .braceClose
            case 0x2F: return .name(readName())
            case 0x28: return .string(readLiteralString())
            case 0x3C:
                if index + 1 < bytes.count, bytes[index + 1] == 0x3C {
                    index += 2
                    return .dictionaryStart
                }
                return .string(readHexString())
            case 0x3E:
                if index + 1 < bytes.count, bytes[index + 1] == 0x3E {
                    index += 2
                    return .dictionaryEnd
                }
                index += 1
                continue
            case 0x29:
                index += 1
                continue
            default:
                break
            }

            if byte == 0x2B || byte == 0x2D || byte == 0x2E || (byte >= 0x30 && byte <= 0x39) {
                return readNumber()
            }

            let start = index
            while index < bytes.count, Self.isRegular(bytes[index]) { index += 1 }
            guard index > start else { index += 1; continue }
            return .keyword(String(decoding: bytes[start ..< index], as: UTF8.self))
        }
    }

    /// Reads the next token without consuming it.
    mutating func peek() -> PDFToken? {
        let save = index
        let token = next()
        index = save
        return token
    }

    // MARK: Pieces

    private mutating func readNumber() -> PDFToken {
        let start = index
        var isReal = false
        if bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
        while index < bytes.count {
            let byte = bytes[index]
            if byte >= 0x30, byte <= 0x39 {
                index += 1
            } else if byte == 0x2E {
                isReal = true
                index += 1
            } else if byte == 0x2B || byte == 0x2D {
                // "1-2" and "34.5-" both occur in the wild. Swallow the sign
                // rather than end the number and leave a bare operator behind.
                index += 1
            } else {
                break
            }
        }
        let text = String(decoding: bytes[start ..< index], as: UTF8.self)
        if !isReal, let value = Int(text) { return .integer(value) }
        return .real(Double(text) ?? 0)
    }

    private mutating func readName() -> String {
        index += 1 // '/'
        var out: [UInt8] = []
        while index < bytes.count, Self.isRegular(bytes[index]) {
            let byte = bytes[index]
            if byte == 0x23, index + 2 < bytes.count,
               let high = Self.hexDigit(bytes[index + 1]), let low = Self.hexDigit(bytes[index + 2]) {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(byte)
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func readLiteralString() -> Data {
        index += 1 // '('
        var out = Data()
        var depth = 1
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 0x28:
                depth += 1
                out.append(byte)
            case 0x29:
                depth -= 1
                if depth == 0 { return out }
                out.append(byte)
            case 0x5C:
                guard index < bytes.count else { return out }
                let escape = bytes[index]
                index += 1
                switch escape {
                case 0x6E: out.append(0x0A) // n
                case 0x72: out.append(0x0D) // r
                case 0x74: out.append(0x09) // t
                case 0x62: out.append(0x08) // b
                case 0x66: out.append(0x0C) // f
                case 0x0A: break            // a backslash at end of line continues it
                case 0x0D: if index < bytes.count, bytes[index] == 0x0A { index += 1 }
                case 0x30 ... 0x37:
                    var value = Int(escape - 0x30)
                    var digits = 1
                    while digits < 3, index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x37 {
                        value = value * 8 + Int(bytes[index] - 0x30)
                        index += 1
                        digits += 1
                    }
                    out.append(UInt8(value & 0xFF))
                default: out.append(escape)
                }
            default:
                out.append(byte)
            }
        }
        return out
    }

    private mutating func readHexString() -> Data {
        index += 1 // '<'
        var out = Data()
        var pending: UInt8?
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 0x3E { break }
            guard let digit = Self.hexDigit(byte) else { continue }
            if let high = pending {
                out.append(high << 4 | digit)
                pending = nil
            } else {
                pending = digit
            }
        }
        // An odd number of digits means the last one is a high nibble.
        if let high = pending { out.append(high << 4) }
        return out
    }
}

// MARK: - Parsing objects

/// Builds `PDFValue`s from a token stream.
struct PDFObjectParser {
    var lexer: PDFLexer

    /// Set when parsing stopped at a keyword the object grammar has no place
    /// for — `endobj`, `stream`, or a content-stream operator. The lexer is
    /// left sitting just past it.
    private(set) var stoppedAt: String?

    /// A stream's `/Length` is frequently an indirect reference, and the bytes
    /// can't be cut without it. `PDFFile` supplies the resolver.
    var resolveLength: ((PDFValue) -> Int?)?

    init(_ lexer: PDFLexer) { self.lexer = lexer }

    init(_ bytes: [UInt8], at index: Int = 0) { self.lexer = PDFLexer(bytes, at: index) }

    mutating func parseValue(depth: Int = 0) -> PDFValue? {
        guard let token = lexer.next() else { return nil }
        return parseValue(startingWith: token, depth: depth)
    }

    mutating func parseValue(startingWith token: PDFToken, depth: Int = 0) -> PDFValue? {
        // Deeply nested arrays are legal and rare; deeply nested arrays that
        // never close are a malformed file trying to run us out of stack.
        guard depth < 96 else { return .null }

        switch token {
        case let .integer(value):
            // `12 0 R` is a reference. `12 0` on its own is two numbers, which
            // is what a rectangle looks like, so only a full match consumes the
            // lookahead.
            let save = lexer.index
            if case let .integer(generation)? = lexer.next(),
               case let .keyword(word)? = lexer.next(), word == "R" {
                return .reference(number: value, generation: generation)
            }
            lexer.seek(to: save)
            return .integer(value)

        case let .real(value): return .real(value)
        case let .string(value): return .string(value)
        case let .name(value): return .name(value)

        case .arrayStart:
            var items: [PDFValue] = []
            while let token = lexer.next() {
                if token == .arrayEnd { break }
                // A `>>` here means the array was never closed. Stop, rather
                // than swallow the rest of the file into it.
                if token == .dictionaryEnd { break }
                guard let value = parseValue(startingWith: token, depth: depth + 1) else { break }
                items.append(value)
            }
            return .array(items)

        case .dictionaryStart:
            var dictionary: [String: PDFValue] = [:]
            while let token = lexer.next() {
                if token == .dictionaryEnd { break }
                // Anything but a name where a key belongs is damage. Skip it
                // and hope the next token gets us back in step.
                guard case let .name(key) = token else { continue }
                guard let value = parseValue(depth: depth + 1) else { break }
                dictionary[key] = value
            }
            return finishDictionary(dictionary)

        case .keyword("true"): return .bool(true)
        case .keyword("false"): return .bool(false)
        case .keyword("null"): return .null

        case let .keyword(word):
            stoppedAt = word
            return nil

        case .arrayEnd, .dictionaryEnd, .braceOpen, .braceClose:
            return nil
        }
    }

    /// A dictionary followed by `stream` is a stream. Everything else is just
    /// a dictionary.
    private mutating func finishDictionary(_ dictionary: [String: PDFValue]) -> PDFValue {
        let save = lexer.index
        guard case let .keyword(word)? = lexer.next(), word == "stream" else {
            lexer.seek(to: save)
            return .dictionary(dictionary)
        }

        // The keyword is followed by CRLF, or by a bare LF, and then the bytes
        // begin. A bare CR is not legal here and is not treated as an ending.
        if lexer.index < lexer.bytes.count, lexer.bytes[lexer.index] == 0x0D { lexer.seek(to: lexer.index + 1) }
        if lexer.index < lexer.bytes.count, lexer.bytes[lexer.index] == 0x0A { lexer.seek(to: lexer.index + 1) }
        let start = lexer.index

        // A wrong `/Length` is not a cosmetic problem — every byte after the
        // stream would be read at the wrong offset — and it is wrong often
        // enough to be worth checking against the keyword that must follow.
        var end: Int?
        if let length = dictionary["Length"].flatMap({ resolveLength?($0) ?? $0.intValue }),
           length >= 0, start + length <= lexer.bytes.count,
           Self.endstreamFollows(lexer.bytes, at: start + length) {
            end = start + length
        }
        let stop = end ?? Self.findEndstream(lexer.bytes, from: start) ?? lexer.bytes.count

        let data = Data(lexer.bytes[start ..< stop])
        lexer.seek(to: stop)
        let afterData = lexer.index
        if case let .keyword(word)? = lexer.next(), word == "endstream" {} else { lexer.seek(to: afterData) }
        return .stream(PDFStream(dictionary: dictionary, raw: data))
    }

    private static let endstream = Array("endstream".utf8)

    private static func endstreamFollows(_ bytes: [UInt8], at index: Int) -> Bool {
        var probe = index
        var slack = 0
        while probe < bytes.count, PDFLexer.isWhitespace(bytes[probe]), slack < 4 {
            probe += 1
            slack += 1
        }
        guard probe + endstream.count <= bytes.count else { return false }
        return Array(bytes[probe ..< probe + endstream.count]) == endstream
    }

    /// Finds the `endstream` that closes a stream whose length lied, and backs
    /// off the end-of-line that belongs to the keyword rather than the data.
    private static func findEndstream(_ bytes: [UInt8], from start: Int) -> Int? {
        guard let found = search(bytes, for: endstream, from: start) else { return nil }
        var end = found
        if end > start, bytes[end - 1] == 0x0A { end -= 1 }
        if end > start, bytes[end - 1] == 0x0D { end -= 1 }
        return end
    }

    static func search(_ bytes: [UInt8], for needle: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, needle.count <= bytes.count else { return nil }
        let first = needle[0]
        var index = max(start, 0)
        let limit = bytes.count - needle.count
        while index <= limit {
            if bytes[index] == first {
                var matched = 1
                while matched < needle.count, bytes[index + matched] == needle[matched] { matched += 1 }
                if matched == needle.count { return index }
            }
            index += 1
        }
        return nil
    }

    static func searchBackwards(_ bytes: [UInt8], for needle: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, needle.count <= bytes.count else { return nil }
        var index = min(start, bytes.count - needle.count)
        while index >= 0 {
            var matched = 0
            while matched < needle.count, bytes[index + matched] == needle[matched] { matched += 1 }
            if matched == needle.count { return index }
            index -= 1
        }
        return nil
    }
}
