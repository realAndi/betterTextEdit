import CoreGraphics
import CoreText
import Foundation

/// Turns text into the bytes a show-text operator carries — and measures it
/// before a single byte is written.
///
/// Reflow needs those two things to agree exactly. A line is broken because it
/// was measured as too wide, and it is then set with the codes this same type
/// hands back; if the measuring came from anywhere else — the system's idea of
/// Helvetica rather than the file's `/Widths`, say — the break lands in one
/// place and the glyphs land in another, and the paragraph comes out ragged in
/// a way no amount of tuning the wrap fixes. So there is one path, and both
/// callers walk it.
///
/// Building the reverse map is the expensive part, so a setter is made once per
/// edit and reused across every candidate break in the paragraph.
final class PDFTextSetter {
    /// What the text is being set in: the font the file already carries, or one
    /// about to be embedded.
    enum Face {
        case existing(PDFFontInfo)
        case embedded(CTFont, PDFFontEmbedder.Choice)
    }

    /// What a stretch of text costs to draw, which is all a wrap needs to
    /// know. Separate from `Setting` because deciding where to break measures
    /// the same paragraph many times over and has no use for the bytes.
    struct Metrics {
        /// Total advance, in thousandths of the font size.
        var width: CGFloat
        var glyphCount: Int
        /// Single-byte code 32s, the only thing word spacing applies to.
        var wordSpaces: Int
    }

    struct Setting {
        var bytes: Data
        /// Total advance, in thousandths of the font size.
        var width: CGFloat
        var glyphCount: Int
        /// Single-byte code 32s, the only thing word spacing applies to.
        var wordSpaces: Int
        /// Every glyph paired with the text it stands for, for `/ToUnicode`.
        /// Empty for a font already in the file, which needs no new mapping.
        var mapping: [CGGlyph: String]
    }

    let face: Face

    /// Codes the file's own font has, by character. Empty when embedding.
    private let codes: [String: UInt32]
    private var widths: [Character: CGFloat] = [:]
    private var glyphs: [Character: [CGGlyph]] = [:]

    /// The one character `Tw` applies to, if this face has it at code 32.
    /// Nil whenever word spacing cannot come into it — an embedded font is
    /// reached through two-byte Identity-H codes, and the spec is explicit
    /// that word spacing ignores those.
    private let wordSpaceCharacter: Character?

    /// Nil when the chosen font can't be embedded at all.
    init?(font choice: PDFFontEmbedder.Choice?, original: PDFFontInfo) {
        if let choice {
            let font = CTFontCreateWithName(choice.postScriptName as CFString, 1000, nil)
            guard PDFFontEmbedder.canEmbed(font) else { return nil }
            face = .embedded(font, choice)
            codes = [:]
            wordSpaceCharacter = nil
        } else {
            face = .existing(original)
            let map = Self.reverseMap(for: original)
            codes = map
            let singleByte = !original.isComposite && original.bytesPerCode <= 1
            wordSpaceCharacter = singleByte && map[" "] == 32 ? " " : nil
        }
    }

    var isEmbedding: Bool {
        if case .embedded = face { return true }
        return false
    }

    var displayName: String {
        switch face {
        case let .existing(font): font.baseFont
        case .embedded(_, let choice): choice.displayName
        }
    }

    // MARK: - Measuring

    /// The advance of a single character, in thousandths of the font size.
    /// Nil when this face has no glyph for it, which is what stops a wrap from
    /// breaking text that could never have been written anyway.
    func width(of character: Character) -> CGFloat? {
        if let cached = widths[character] { return cached }

        let measured: CGFloat
        switch face {
        case let .existing(font):
            guard let code = codes[String(character)] else { return nil }
            measured = font.width(forCode: code)
        case .embedded(let font, _):
            guard let found = glyphList(for: character, in: font) else { return nil }
            var mutable = found
            measured = CTFontGetAdvancesForGlyphs(font, .horizontal, &mutable, nil, mutable.count)
        }

        widths[character] = measured
        return measured
    }

    /// The advance of a whole string, in thousandths. Nil if any character is
    /// unsettable.
    func width(of text: some StringProtocol) -> CGFloat? {
        var total: CGFloat = 0
        for character in text {
            guard let width = width(of: character) else { return nil }
            total += width
        }
        return total
    }

    /// What it costs to draw a stretch of text. Nil if any character is
    /// unsettable, which is the same answer `set` would give — so a wrap never
    /// commits to a break the writer then can't honour.
    func metrics(of text: some StringProtocol) -> Metrics? {
        var total: CGFloat = 0
        var glyphCount = 0
        var wordSpaces = 0

        for character in text {
            guard let measured = width(of: character) else { return nil }
            total += measured
            switch face {
            case .existing:
                glyphCount += 1
            case .embedded(let font, _):
                guard let found = glyphList(for: character, in: font) else { return nil }
                glyphCount += found.count
            }
            if character == wordSpaceCharacter { wordSpaces += 1 }
        }

        return Metrics(width: total, glyphCount: glyphCount, wordSpaces: wordSpaces)
    }

    func canSet(_ text: some StringProtocol) -> Bool {
        text.allSatisfy { width(of: $0) != nil }
    }

    // MARK: - Setting

    /// The bytes for a show-text operator. Nil when the face can't say it.
    func set(_ text: some StringProtocol) -> Setting? {
        guard !text.isEmpty else {
            return Setting(bytes: Data(), width: 0, glyphCount: 0, wordSpaces: 0, mapping: [:])
        }

        guard let measured = metrics(of: text) else { return nil }

        var bytes = Data()
        var mapping: [CGGlyph: String] = [:]

        for character in text {
            switch face {
            case let .existing(font):
                guard let code = codes[String(character)] else { return nil }
                if font.isComposite || font.bytesPerCode > 1 {
                    bytes.append(UInt8(truncatingIfNeeded: code >> 8))
                    bytes.append(UInt8(truncatingIfNeeded: code))
                } else {
                    guard code < 256 else { return nil }
                    bytes.append(UInt8(code))
                }

            case .embedded(let font, _):
                guard let found = glyphList(for: character, in: font) else { return nil }
                for glyph in found {
                    bytes.append(UInt8(truncatingIfNeeded: glyph >> 8))
                    bytes.append(UInt8(truncatingIfNeeded: glyph))
                }
                mapping[found[0]] = String(character)
                for extra in found.dropFirst() { mapping[extra] = "" }
            }
        }

        return Setting(
            bytes: bytes, width: measured.width, glyphCount: measured.glyphCount,
            wordSpaces: measured.wordSpaces, mapping: mapping
        )
    }

    // MARK: - Faces

    /// The glyphs one character cluster produces, so a combining pair or an
    /// emoji keeps its glyphs together and maps back to the right text.
    private func glyphList(for character: Character, in font: CTFont) -> [CGGlyph]? {
        if let cached = glyphs[character] { return cached }

        var units = Array(String(character).utf16)
        var found = [CGGlyph](repeating: 0, count: units.count)
        guard CTFontGetGlyphsForCharacters(font, &units, &found, units.count) else { return nil }

        let real = found.filter { $0 != 0 }
        guard !real.isEmpty else { return nil }
        glyphs[character] = real
        return real
    }

    /// Finds codes for text in a font the file already carries.
    ///
    /// Only mappings the file actually states are trusted — `/ToUnicode`, and
    /// the glyph names in `/Differences`. It is tempting to fall back on the
    /// standard encoding for everything else, since it says what code 98
    /// *would* mean, and the failure that produces is the worst kind: the code
    /// gets written, the subset has no glyph for it, and the character silently
    /// vanishes from the page. Better to say no and let a font be chosen.
    private static func reverseMap(for font: PDFFontInfo) -> [String: UInt32] {
        var reverse: [String: UInt32] = [:]

        let drawn = font.program?.characters
        func offer(_ character: String, _ code: UInt32) {
            guard !character.isEmpty, font.hasGlyph(forCode: code) else { return }
            // A space has nothing to draw, and a font may leave it unnamed.
            if let drawn, character != " ", !drawn.contains(font.text(forCode: code)) { return }
            // Lowest code wins, so a font with duplicate mappings is at least
            // deterministic about which one it picks.
            if let existing = reverse[character], existing <= code { return }
            reverse[character] = code
        }

        for (code, mapped) in font.toUnicode { offer(mapped, code) }
        for (code, name) in font.differences {
            guard let scalar = PDFGlyphNames.unicode(forGlyphName: name) else { continue }
            offer(String(scalar), UInt32(code))
        }

        // What the font's encoding names, for the codes it actually kept.
        //
        // A simple non-symbolic font states its mapping through its encoding,
        // and the reader here already trusts that mapping in the direction that
        // matters for extraction. Refusing it in the other direction is what
        // used to make any PDF written by macOS — which states no `/ToUnicode`
        // and no `/Differences` at all — unable to reuse its own font for a
        // single character, substituting and embedding a whole new one to
        // change a typo.
        //
        // The danger the caution was aimed at is real but is handled a line
        // above: the encoding says what code 98 *would* mean, and in a subset
        // the glyph may be gone, so the code would be written and the character
        // would silently vanish. `hasGlyph` is exactly that question, answered
        // from `/Widths`, so every code offered here has already been checked
        // against the glyphs the subset kept. A font with no `/Widths` has
        // nothing to check against, so only one that never had a subset taken
        // of it — one the file did not embed — is trusted without them.
        if !font.isComposite, !font.isSymbolic, !font.isEmbedded || !font.widths.isEmpty {
            for code in 32 ..< 256 {
                guard let scalar = PDFGlyphNames.unicode(forCode: UInt8(code), encoding: font.baseEncoding)
                else { continue }
                offer(String(scalar), UInt32(code))
            }
        }

        return reverse
    }
}
