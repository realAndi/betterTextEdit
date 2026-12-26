import CoreGraphics
import CoreText
import Foundation

/// One `/Font` resource, read far enough to turn show-text operators into
/// characters with positions — and, later, back again.
///
/// There is no text in a PDF. A page holds glyph *codes*, and what those codes
/// mean depends entirely on the font resource they were shown in: how many
/// bytes make one code, which glyph each code selects, how wide that glyph is,
/// and — only if the writer bothered to say — what character it stands for.
/// This is that dictionary, flattened into something the layout pass can use
/// without going back to the file.
struct PDFFontInfo {
    /// The resource key it was found under: `/F1`, `/TT2`. Rewriting text has
    /// to name the font the same way the page does.
    var resourceName = ""

    var subtype = "Type1"
    var baseFont = ""

    /// Composite (Type0) fonts address glyphs through a CMap and are almost
    /// always two bytes per code; simple fonts are always one.
    var isComposite = false
    var bytesPerCode = 1

    /// Whether the font program travels with the file. A subsetted embedded
    /// font is the reason typed text can't always reuse the original font.
    var isEmbedded = false
    var embeddedSubsetTag: String?
    /// What the embedded program itself says it can draw, for a simple font.
    var program: PDFFontProgram?

    // Widths, in thousandths of the font size — the unit PDF text space uses.
    var firstChar = 0
    var widths: [CGFloat] = []
    var missingWidth: CGFloat?
    var compositeWidths: [Int: CGFloat] = [:]
    var defaultWidth: CGFloat = 1000

    // Code to character.
    var toUnicode: [UInt32: String] = [:]
    var differences: [Int: String] = [:]
    var baseEncoding: String?

    // Descriptor metrics, as fractions of the font size.
    var ascent: CGFloat = 0.75
    var descent: CGFloat = -0.22
    var italicAngle: CGFloat = 0
    var isSymbolic = false
    var isSerif = false
    var isFixedPitch = false
    var isBold = false

    /// Slanted, by its descriptor or by its name. Plenty of files state neither
    /// an angle nor a flag for the obliques a reader already has.
    var isItalic: Bool {
        if italicAngle != 0 { return true }
        let name = displayName.lowercased()
        return ["italic", "oblique", "cmti", "cmsl", "cmbxti"].contains { name.contains($0) }
    }

    /// Whether its name says it is heavy. `Medi` is what URW's Times and
    /// Helvetica, the ones in most free software, call their bold.
    var isNamedBold: Bool {
        let name = displayName.lowercased()
        if ["bold", "cmbx", "sfbx"].contains(where: { name.contains($0) }) { return true }
        guard let style = name.split(whereSeparator: { $0 == "-" || $0 == "," }).dropFirst().last else { return false }
        return style.hasSuffix("medi") || style.hasSuffix("mediital")
            || ["demi", "heavy", "black"].contains { style.contains($0) }
    }

    /// Whether it goes by nothing but a number: `CIDFont+F2`, `T1_0`.
    var isNameless: Bool {
        displayName.hasPrefix("CIDFont") || displayName.filter(\.isLetter).count < 4
    }

    /// Whether it has serifs, or letters all one width, for picking something
    /// like it. The descriptor has a flag for each and a great many files leave
    /// them off — everything TeX makes says only that its fonts are symbolic —
    /// so the name is asked as well.
    var looksSerif: Bool {
        if isSerif { return true }
        let name = displayName.lowercased()
        if name.contains("sans") || name.contains("cmss") { return false }
        return [
            "roman", "serif", "times", "georgia", "garamond", "palatino", "baskerville", "cambria", "minion",
            "caslon", "bodoni", "didot", "bookman", "schoolbook", "charter", "utopia", "libertine", "termes",
            "pagella", "nimbusrom", "cmr", "cmbx", "cmti", "cmsl", "sfrm", "sfbx", "sfti",
        ].contains { name.contains($0) }
    }
    var looksFixed: Bool {
        if isFixedPitch { return true }
        let name = displayName.lowercased()
        return ["courier", "mono", "typewriter", "consolas", "menlo", "cmtt", "sftt"].contains { name.contains($0) }
    }

    /// True when the mapping from codes to characters is a reconstruction
    /// rather than something the file stated. Extraction still works; it is
    /// editing that should hesitate, because a wrong mapping means the
    /// replacement text is wrong in a way nobody sees until it prints.
    var hasReliableUnicode = false

    /// What to call this font in front of a person.
    ///
    /// The subset tag goes: `ABCDEF+Arial` is Arial, and the six letters in
    /// front of it say only that the file carries part of the face rather than
    /// all of it. A resource with no `/BaseFont` at all falls back to its key,
    /// since a font still has to be told from the one beside it in a list.
    var displayName: String {
        guard !baseFont.isEmpty else { return resourceName }
        guard let embeddedSubsetTag else { return baseFont }
        return String(baseFont.dropFirst(embeddedSubsetTag.count + 1))
    }

    // MARK: Decoding

    struct Glyph {
        var code: UInt32
        var text: String
        /// Advance in thousandths of the font size, before spacing is applied.
        var width: CGFloat
        /// A single-byte code 32 — the only thing word spacing applies to.
        var isWordSpace: Bool
        /// A space the writer made by moving the pen. It reads as one and there
        /// is no code behind it.
        var isGap = false

        static let gap = Glyph(code: 0, text: " ", width: 0, isWordSpace: false, isGap: true)
    }

    /// Splits a show-text string into glyphs.
    func decode(_ data: Data) -> [Glyph] {
        let bytes = [UInt8](data)
        var out: [Glyph] = []
        out.reserveCapacity(bytes.count / max(1, bytesPerCode))

        var index = 0
        let step = max(1, bytesPerCode)
        while index < bytes.count {
            var code: UInt32 = 0
            var used = 0
            while used < step, index + used < bytes.count {
                code = code << 8 | UInt32(bytes[index + used])
                used += 1
            }
            index += max(1, used)

            out.append(Glyph(
                code: code,
                text: text(forCode: code),
                width: width(forCode: code),
                isWordSpace: step == 1 && code == 32
            ))
        }
        return out
    }

    func text(forCode code: UInt32) -> String {
        if let mapped = toUnicode[code] { return mapped }

        // A /Differences entry names the glyph; the name is what identifies it.
        if !isComposite, let name = differences[Int(code)] {
            return PDFGlyphNames.text(forGlyphName: name) ?? ""
        }
        guard !isComposite, code < 256 else { return "" }
        guard let scalar = PDFGlyphNames.unicode(forCode: UInt8(code), encoding: baseEncoding) else { return "" }
        return String(scalar)
    }

    /// The advance for a code, in thousandths of the font size.
    func width(forCode code: UInt32) -> CGFloat {
        if isComposite { return compositeWidths[Int(code)] ?? defaultWidth }

        let index = Int(code) - firstChar
        if widths.indices.contains(index) { return widths[index] }
        if let missingWidth { return missingWidth }

        // A base-14 font is allowed to carry no /Widths at all. Rather than
        // ship four 256-entry metric tables, ask the real font — macOS has all
        // of them, and a viewer opening this file would substitute the same one.
        //
        // To the whole thousandth, which is how the standard fourteen are
        // published and so what a reader advances by. The outlines macOS has
        // are a sliver off that, and a sliver a letter is a visible gap by the
        // end of a line.
        return PDFFontMetrics.advance(of: text(forCode: code), inFontNamed: baseFont).rounded()
    }

    /// Whether the font actually carries a glyph for a code.
    ///
    /// The distinction that matters for writing: an *encoding* says what a code
    /// would mean, while a subsetted font contains only the glyphs the page it
    /// came from happened to use. `/Widths` is the best evidence available
    /// without decompiling the font program — a subset lists a width of zero,
    /// or no width at all, for the codes it left out.
    ///
    /// A font with no `/Widths` is a base-14 face, which is never a subset and
    /// has everything its encoding names.
    func hasGlyph(forCode code: UInt32) -> Bool {
        if isComposite { return compositeWidths[Int(code)] != nil }
        guard !widths.isEmpty else { return true }
        let index = Int(code) - firstChar
        guard widths.indices.contains(index) else { return false }
        return widths[index] > 0
    }

    /// The width of a whole string, in thousandths — used to size a rewritten
    /// run against the space the original occupied.
    func width(of text: String) -> CGFloat {
        PDFFontMetrics.advance(of: text, inFontNamed: baseFont)
    }
}

// MARK: - What is really in there

/// The characters an embedded font program has shapes for.
///
/// `/Widths` is supposed to be the answer and often isn't. TeX lists the width
/// of every character in the face it started from, whether or not the subset
/// kept it, so a paragraph in its bold looks as if it could take a "b" that was
/// left out. The code goes into the file, reads back as "b", and draws nothing.
///
/// Asked once and only when something has to be written, because answering means
/// inflating the font.
final class PDFFontProgram: @unchecked Sendable {
    private let charSet: String?
    private let isTrueType: Bool
    private let data: () -> Data?
    private let lock = NSLock()
    private var answer: Set<String>??

    init(charSet: String?, isTrueType: Bool, data: @escaping () -> Data?) {
        self.charSet = charSet
        self.isTrueType = isTrueType
        self.data = data
    }

    /// Nil where the program won't say, and `/Widths` is all there is to go by.
    var characters: Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        if let answer { return answer }
        let found = read()
        answer = .some(found)
        return found
    }

    private func read() -> Set<String>? {
        func characters(named names: some Sequence<String>) -> Set<String>? {
            let found = Set(names.compactMap { PDFGlyphNames.text(forGlyphName: $0) })
            return found.isEmpty ? nil : found
        }
        // A Type 1 subset can list its glyphs beside itself: `(/a/b/quoteright)`.
        if let charSet, let found = characters(named: charSet.split(separator: "/").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }) { return found }

        // TrueType goes by numbers, and its subsets commonly drop the names.
        guard !isTrueType, let data = data(), let provider = CGDataProvider(data: data as CFData),
              let font = CGFont(provider)
        else { return nil }
        return characters(named: (1 ..< max(1, font.numberOfGlyphs)).lazy.compactMap {
            font.name(for: CGGlyph($0)) as String?
        })
    }
}

// MARK: - Reading the resource

enum PDFFontLoader {
    /// Reads one font resource. Anything missing falls back to a value that
    /// keeps layout plausible rather than aborting: a page whose font
    /// dictionary is damaged should still show its text in roughly the right
    /// places.
    static func load(_ value: PDFValue, named resourceName: String, from file: PDFFile) -> PDFFontInfo {
        var info = PDFFontInfo()
        info.resourceName = resourceName

        guard let dictionary = file.resolve(value).dictionaryValue else { return info }
        info.subtype = dictionary["Subtype"]?.nameValue ?? "Type1"
        info.baseFont = file.resolve(dictionary["BaseFont"]).nameValue ?? ""

        // A subsetted embedded font is tagged `ABCDEF+RealName`.
        if info.baseFont.count > 7 {
            let prefix = info.baseFont.prefix(7)
            if prefix.hasSuffix("+"), prefix.dropLast().allSatisfy({ $0.isUppercase && $0.isLetter }) {
                info.embeddedSubsetTag = String(prefix.dropLast())
            }
        }

        if let stream = file.resolve(dictionary["ToUnicode"]).streamValue,
           let data = file.decode(stream) {
            info.toUnicode = parseToUnicode(data)
            info.hasReliableUnicode = !info.toUnicode.isEmpty
        }

        if info.subtype == "Type0" {
            loadComposite(&info, dictionary: dictionary, file: file)
        } else {
            loadSimple(&info, dictionary: dictionary, file: file)
        }
        return info
    }

    // MARK: Simple fonts

    private static func loadSimple(_ info: inout PDFFontInfo, dictionary: [String: PDFValue], file: PDFFile) {
        info.bytesPerCode = 1
        info.firstChar = file.resolve(dictionary["FirstChar"]).intValue ?? 0
        info.widths = file.resolve(dictionary["Widths"]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }

        switch file.resolve(dictionary["Encoding"]) {
        case let .name(name):
            info.baseEncoding = name
        case let .dictionary(encoding):
            info.baseEncoding = file.resolve(encoding["BaseEncoding"]).nameValue
            info.differences = parseDifferences(file.resolve(encoding["Differences"]).asArray, file: file)
        default:
            break
        }

        if !info.differences.isEmpty || info.baseEncoding != nil {
            // A stated encoding is a stated code-to-glyph mapping, which for
            // Latin text is as good as a /ToUnicode.
            info.hasReliableUnicode = info.hasReliableUnicode || !info.isSymbolic
        }

        loadDescriptor(&info, file.resolve(dictionary["FontDescriptor"]).dictionaryValue, file: file)

        // The base-14 fonts carry no descriptor and no widths, and their names
        // say everything about them that matters here.
        if info.widths.isEmpty {
            let name = info.baseFont.lowercased()
            info.isSerif = name.contains("times") || name.contains("roman") || name.contains("georgia")
            info.isFixedPitch = name.contains("courier") || name.contains("mono")
            info.isBold = info.isBold || info.isNamedBold
            info.isSymbolic = info.isSymbolic || name.contains("symbol") || name.contains("dingbat")
            info.hasReliableUnicode = info.hasReliableUnicode || !info.isSymbolic
        }
    }

    // MARK: Composite fonts

    private static func loadComposite(_ info: inout PDFFontInfo, dictionary: [String: PDFValue], file: PDFFile) {
        info.isComposite = true
        info.bytesPerCode = 2

        // Identity-H is the overwhelming majority: the code *is* the glyph id.
        // A named CMap other than Identity is a mapping we would have to load
        // from the system's CMap files, which are not shipped; an embedded one
        // at least states its own code lengths.
        switch file.resolve(dictionary["Encoding"]) {
        case let .name(name) where !name.hasPrefix("Identity"):
            info.hasReliableUnicode = info.hasReliableUnicode || !info.toUnicode.isEmpty
        case let .stream(stream):
            if let data = file.decode(stream) {
                info.bytesPerCode = codeLength(inCMap: data) ?? 2
            }
        default:
            break
        }

        guard let descendant = file.resolve(file.resolve(dictionary["DescendantFonts"]).asArray.first ?? .null).dictionaryValue
        else { return }

        info.subtype = descendant["Subtype"]?.nameValue ?? info.subtype
        info.defaultWidth = file.resolve(descendant["DW"]).doubleValue.map { CGFloat($0) } ?? 1000
        info.compositeWidths = parseCompositeWidths(file.resolve(descendant["W"]).asArray, file: file)
        loadDescriptor(&info, file.resolve(descendant["FontDescriptor"]).dictionaryValue, file: file)
    }

    /// Pulls the code length out of an embedded CMap's `codespacerange`.
    private static func codeLength(inCMap data: Data) -> Int? {
        var lexer = PDFLexer([UInt8](data))
        while let token = lexer.next() {
            guard case let .keyword(word) = token, word == "begincodespacerange" else { continue }
            if case let .string(low)? = lexer.next() { return max(1, min(4, low.count)) }
            return nil
        }
        return nil
    }

    // MARK: Descriptor

    private static func loadDescriptor(_ info: inout PDFFontInfo, _ descriptor: [String: PDFValue]?, file: PDFFile) {
        guard let descriptor else { return }

        // `/Ascent` is defined as positive and `/Descent` as negative, and a
        // steady trickle of real files gets the sign of one or both wrong. The
        // consequence isn't cosmetic: a positive descent puts the whole glyph
        // box above the baseline, so the text's own bounds no longer contain
        // the text, and every click target and highlight derived from them
        // lands somewhere else. Only the signs are corrected — the magnitudes
        // are the font's business, and CJK faces legitimately exceed one em.
        if let ascent = file.resolve(descriptor["Ascent"]).doubleValue, ascent != 0 {
            info.ascent = abs(CGFloat(ascent)) / 1000
        }
        if let descent = file.resolve(descriptor["Descent"]).doubleValue, descent != 0 {
            info.descent = -abs(CGFloat(descent)) / 1000
        }
        info.italicAngle = file.resolve(descriptor["ItalicAngle"]).doubleValue.map { CGFloat($0) } ?? 0
        if let missing = file.resolve(descriptor["MissingWidth"]).doubleValue {
            info.missingWidth = CGFloat(missing)
        }

        let flags = file.resolve(descriptor["Flags"]).intValue ?? 0
        info.isFixedPitch = flags & 1 != 0
        info.isSerif = flags & 2 != 0
        info.isSymbolic = flags & 4 != 0 && flags & 32 == 0
        info.isBold = flags & (1 << 18) != 0
            // Only where there is no name to go by. A bold says it is one, and
            // the stem says whatever whoever wrote the file made of it: Google
            // Docs measures an italic's across the slant, and Ghostscript gives
            // plain Georgia more than twice what a bold has.
            || (info.isNameless && (file.resolve(descriptor["StemV"]).doubleValue ?? 0) > 120)
            || (file.resolve(descriptor["FontWeight"]).doubleValue ?? 0) >= 600
            || info.isNamedBold

        for key in ["FontFile", "FontFile2", "FontFile3"] where descriptor[key] != nil {
            info.isEmbedded = true
            guard !info.isComposite else { continue }
            info.program = PDFFontProgram(
                charSet: file.resolve(descriptor["CharSet"]).stringBytes.map { String(decoding: $0, as: UTF8.self) },
                isTrueType: key == "FontFile2",
                data: { file.resolve(descriptor[key]).streamValue.flatMap { file.decode($0) } }
            )
        }
    }

    // MARK: Tables

    private static func parseDifferences(_ items: [PDFValue], file: PDFFile) -> [Int: String] {
        var out: [Int: String] = [:]
        var code = 0
        for item in items {
            switch file.resolve(item) {
            case let .integer(value): code = value
            case let .real(value): code = Int(value)
            case let .name(name):
                out[code] = name
                code += 1
            default: break
            }
        }
        return out
    }

    /// Reads a CID font's `/W`, which interleaves two shapes:
    /// `c [w1 w2 …]` for consecutive CIDs, and `cFirst cLast w` for a run that
    /// all share one width.
    private static func parseCompositeWidths(_ items: [PDFValue], file: PDFFile) -> [Int: CGFloat] {
        var out: [Int: CGFloat] = [:]
        var index = 0
        while index < items.count {
            guard let first = file.resolve(items[index]).intValue else { index += 1; continue }
            index += 1
            guard index < items.count else { break }

            let next = file.resolve(items[index])
            if let list = next.arrayValue {
                index += 1
                for (offset, width) in list.enumerated() {
                    guard let value = file.resolve(width).doubleValue else { continue }
                    out[first + offset] = CGFloat(value)
                }
            } else if let last = next.intValue, index + 1 < items.count,
                      let width = file.resolve(items[index + 1]).doubleValue {
                index += 2
                // A hostile file can name a range covering every CID there is.
                guard last >= first, last - first < 65_536 else { continue }
                for cid in first ... last { out[cid] = CGFloat(width) }
            } else {
                index += 1
            }
        }
        return out
    }

    /// Reads a `/ToUnicode` CMap.
    ///
    /// Only `bfchar` and `bfrange` carry mappings; everything else in the
    /// stream is PostScript boilerplate that says nothing about characters.
    static func parseToUnicode(_ data: Data) -> [UInt32: String] {
        var out: [UInt32: String] = [:]
        var lexer = PDFLexer([UInt8](data))

        func code(_ data: Data) -> UInt32 {
            data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        /// Destinations are UTF-16BE, however many code units long.
        func text(_ data: Data) -> String {
            var units: [UInt16] = []
            var index = data.startIndex
            while index + 1 < data.endIndex {
                units.append(UInt16(data[index]) << 8 | UInt16(data[index + 1]))
                index += 2
            }
            if units.isEmpty, let single = data.first { units = [UInt16(single)] }
            return String(decoding: units, as: UTF16.self)
        }

        while let token = lexer.next() {
            guard case let .keyword(word) = token else { continue }

            if word == "beginbfchar" {
                while true {
                    guard case let .string(from)? = lexer.next() else { break }
                    guard case let .string(to)? = lexer.next() else { break }
                    out[code(from)] = text(to)
                }
            } else if word == "beginbfrange" {
                entries: while true {
                    guard let first = lexer.next() else { break }
                    guard case let .string(low) = first else { break }
                    guard case let .string(high)? = lexer.next() else { break }
                    let start = code(low), end = code(high)
                    guard end >= start, end - start < 65_536 else { break }

                    switch lexer.next() {
                    case let .string(destination)?:
                        // The destination increments with the code, in its last
                        // UTF-16 unit.
                        let base = text(destination)
                        guard let scalar = base.unicodeScalars.first else { break entries }
                        let prefix = String(base.unicodeScalars.dropLast())
                        let lastValue = base.unicodeScalars.last?.value ?? scalar.value
                        for offset in 0 ... (end - start) {
                            guard let moved = Unicode.Scalar(lastValue + offset) else { continue }
                            out[start + offset] = prefix + String(moved)
                        }
                    case .arrayStart?:
                        var offset: UInt32 = 0
                        while let token = lexer.next() {
                            if token == .arrayEnd { break }
                            if case let .string(destination) = token, start + offset <= end {
                                out[start + offset] = text(destination)
                            }
                            offset += 1
                        }
                    default:
                        break entries
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Metrics from the real font

/// Advances for fonts the file did not measure, asked of macOS's copy.
///
/// Every base-14 font ships with the system, so a PDF that names `/Helvetica`
/// and supplies no `/Widths` can be measured exactly rather than guessed at —
/// and a font that isn't installed falls back to Helvetica, which is what a
/// viewer would substitute anyway.
enum PDFFontMetrics {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fonts: [String: CTFont] = [:]
    private nonisolated(unsafe) static var cache: [String: [UInt32: CGFloat]] = [:]

    /// The em square PDF measures widths against.
    static let unitsPerEm: CGFloat = 1000

    static func advance(of text: String, inFontNamed baseFont: String) -> CGFloat {
        text.unicodeScalars.reduce(0) { $0 + advance(of: $1, inFontNamed: baseFont) }
    }

    static func advance(of scalar: Unicode.Scalar, inFontNamed baseFont: String) -> CGFloat {
        let name = systemName(for: baseFont)
        lock.lock()
        defer { lock.unlock() }

        if let cached = cache[name]?[scalar.value] { return cached }
        let font = fonts[name] ?? {
            let created = CTFontCreateWithName(name as CFString, unitsPerEm, nil)
            fonts[name] = created
            return created
        }()

        var characters = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        var width: CGFloat = scalar == " " ? 278 : 500
        if CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count),
           let glyph = glyphs.first, glyph != 0 {
            var single = [glyph]
            width = CTFontGetAdvancesForGlyphs(font, .horizontal, &single, nil, 1)
        }
        cache[name, default: [:]][scalar.value] = width
        return width
    }

    /// Maps a PDF base font name onto something `CTFontCreateWithName` knows.
    static func systemName(for baseFont: String) -> String {
        // Strip a subset tag: `ABCDEF+Helvetica`.
        var name = baseFont
        if name.count > 7, name.dropFirst(6).hasPrefix("+") { name = String(name.dropFirst(7)) }
        guard !name.isEmpty else { return "Helvetica" }

        switch name {
        case "Times-Roman": return "Times-Roman"
        case "Times-Bold": return "Times-Bold"
        case "Times-Italic": return "Times-Italic"
        case "Times-BoldItalic": return "Times-BoldItalic"
        case "Symbol", "ZapfDingbats": return name
        default: return name
        }
    }
}

// MARK: - Glyph names and encodings

/// Turns character codes and glyph names into characters.
enum PDFGlyphNames {
    /// The character a code stands for under one of the standard encodings.
    ///
    /// The three overlap completely across ASCII, and Foundation already knows
    /// the two that are really code pages, so only the differences are spelled
    /// out here.
    static func unicode(forCode code: UInt8, encoding: String?) -> Unicode.Scalar? {
        switch encoding {
        case "MacRomanEncoding":
            return decode(code, as: .macOSRoman)
        case "StandardEncoding", "PDFDocEncoding", nil:
            // StandardEncoding matches ASCII except for the two quotes, and
            // its high half is a different order that /Differences almost
            // always overrides in practice.
            if code == 39 { return Unicode.Scalar(0x2019) }
            if code == 96 { return Unicode.Scalar(0x2018) }
            return decode(code, as: .windowsCP1252)
        default:
            return decode(code, as: .windowsCP1252)
        }
    }

    private static func decode(_ code: UInt8, as encoding: String.Encoding) -> Unicode.Scalar? {
        guard let text = String(data: Data([code]), encoding: encoding), let scalar = text.unicodeScalars.first
        else { return nil }
        return scalar
    }

    /// The character a glyph name stands for.
    static func unicode(forGlyphName name: String) -> Unicode.Scalar? {
        if let known = table[name] { return known }

        // `uni0041`, and the `uXXXX`–`uXXXXXX` form beside it.
        if name.hasPrefix("uni"), name.count >= 7,
           let value = UInt32(name.dropFirst(3).prefix(4), radix: 16) {
            return Unicode.Scalar(value)
        }
        if name.hasPrefix("u"), name.count >= 5, name.count <= 7,
           let value = UInt32(name.dropFirst(1), radix: 16) {
            return Unicode.Scalar(value)
        }
        // A bare `A`, which is legal and means what it looks like.
        if name.count == 1 { return name.unicodeScalars.first }
        // The Adobe Glyph List, for the thousands of names the table above
        // doesn't bother keeping in memory — only when it names one
        // character; a name whose glyph is a sequence has no scalar to
        // return here, see `text(forGlyphName:)`.
        if let sequence = PDFGlyphList.text(forGlyphName: name), sequence.unicodeScalars.count == 1 {
            return sequence.unicodeScalars.first
        }
        // `g43`, `cid12`, `index7` — a glyph identified by number, which says
        // nothing about what character it draws.
        return nil
    }

    /// The character(s) a glyph name stands for. Almost always one
    /// character; a `String` because a handful of Adobe Glyph List names —
    /// Hebrew points composed onto a base letter, a few Arabic ligatures —
    /// mean more than one code point, which `unicode(forGlyphName:)` has no
    /// way to hand back.
    static func text(forGlyphName name: String) -> String? {
        if let scalar = unicode(forGlyphName: name) { return String(scalar) }
        return PDFGlyphList.text(forGlyphName: name)
    }

    /// Glyph names for the codes of WinAnsiEncoding, which is also where the
    /// name-to-character table comes from: every name here is paired with the
    /// character CP1252 gives that code.
    private static let winAnsiNames = """
    . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . . .
    space exclam quotedbl numbersign dollar percent ampersand quotesingle
    parenleft parenright asterisk plus comma hyphen period slash
    zero one two three four five six seven eight nine
    colon semicolon less equal greater question at
    A B C D E F G H I J K L M N O P Q R S T U V W X Y Z
    bracketleft backslash bracketright asciicircum underscore grave
    a b c d e f g h i j k l m n o p q r s t u v w x y z
    braceleft bar braceright asciitilde bullet
    Euro bullet quotesinglbase florin quotedblbase ellipsis dagger daggerdbl
    circumflex perthousand Scaron guilsinglleft OE bullet Zcaron bullet
    bullet quoteleft quoteright quotedblleft quotedblright bullet endash emdash
    tilde trademark scaron guilsinglright oe bullet zcaron Ydieresis
    space exclamdown cent sterling currency yen brokenbar section
    dieresis copyright ordfeminine guillemotleft logicalnot hyphen registered macron
    degree plusminus twosuperior threesuperior acute mu paragraph periodcentered
    cedilla onesuperior ordmasculine guillemotright onequarter onehalf threequarters questiondown
    Agrave Aacute Acircumflex Atilde Adieresis Aring AE Ccedilla
    Egrave Eacute Ecircumflex Edieresis Igrave Iacute Icircumflex Idieresis
    Eth Ntilde Ograve Oacute Ocircumflex Otilde Odieresis multiply
    Oslash Ugrave Uacute Ucircumflex Udieresis Yacute Thorn germandbls
    agrave aacute acircumflex atilde adieresis aring ae ccedilla
    egrave eacute ecircumflex edieresis igrave iacute icircumflex idieresis
    eth ntilde ograve oacute ocircumflex otilde odieresis divide
    oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis
    """.split(whereSeparator: \.isWhitespace).map(String.init)

    private static let table: [String: Unicode.Scalar] = {
        var out: [String: Unicode.Scalar] = [:]
        for (code, name) in winAnsiNames.enumerated() where name != "." && code < 256 {
            // A code CP1252 leaves undefined decodes to the control character
            // of the same number, and the six such codes above are all spelled
            // `bullet` here for want of a name. Letting one of them answer to
            // it would shadow code 149, the real bullet, further down the same
            // table — and a /Differences array naming `bullet`, which is what
            // a bulleted list does, would decode to an invisible DELETE.
            guard out[name] == nil, let scalar = decode(UInt8(code), as: .windowsCP1252),
                  scalar.value >= 0x20, !(0x7F...0x9F).contains(scalar.value)
            else { continue }
            out[name] = scalar
        }
        // Names that no single-byte encoding reaches, but that turn up in
        // /Differences constantly — ligatures above all.
        let extra: [String: UInt32] = [
            "fi": 0xFB01, "fl": 0xFB02, "ff": 0xFB00, "ffi": 0xFB03, "ffl": 0xFB04,
            "nbspace": 0x00A0, "nonbreakingspace": 0x00A0, "hyphensoft": 0x00AD,
            "minus": 0x2212, "fraction": 0x2044, "Delta": 0x2206, "Omega": 0x2126,
            "pi": 0x03C0, "mu": 0x00B5, "lozenge": 0x25CA, "notequal": 0x2260,
            "lessequal": 0x2264, "greaterequal": 0x2265, "approxequal": 0x2248,
            "infinity": 0x221E, "integral": 0x222B, "radical": 0x221A,
            "partialdiff": 0x2202, "summation": 0x2211, "product": 0x220F,
            "arrowleft": 0x2190, "arrowup": 0x2191, "arrowright": 0x2192, "arrowdown": 0x2193,
            "quotesingle": 0x0027, "grave": 0x0060, "dotlessi": 0x0131,
            "Lslash": 0x0141, "lslash": 0x0142, "Scedilla": 0x015E, "scedilla": 0x015F,
            "Zdotaccent": 0x017B, "zdotaccent": 0x017C, "Amacron": 0x0100, "amacron": 0x0101,
            "trademarkserif": 0x2122, "apple": 0xF8FF,
        ]
        for (name, value) in extra {
            guard let scalar = Unicode.Scalar(value) else { continue }
            out[name] = scalar
        }
        return out
    }()
}
