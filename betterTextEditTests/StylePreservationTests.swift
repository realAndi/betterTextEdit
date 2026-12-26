import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing

// What an edit has to leave alone.
//
// Every test here makes an edit the way the app makes it, then reads the file
// that comes out and compares it, letter by letter or pixel by pixel, with the
// file that went in. Nothing looks at a plan, a placement or an operator, so
// none of it cares how the engine gets there.
//
// Three kinds of test, and each says which it is:
//
// - Unmarked: a way styling is lost. Written to fail on the engine that sets a
//   whole paragraph in its first run's style, for the reason its name gives.
// - CONTROL: passes on that engine too. It is what stops a broken fixture, or a
//   broken comparison, from passing for a finding.
// - GUARD: passes on that engine too, and is something a fix could easily break.

// MARK: - Reading a page back

/// How one letter comes out on the page, however the file arranged it.
///
/// Measured from the finished matrix rather than from the operators, so a word
/// raised with `Ts` and one raised by moving the line are the same thing, and so
/// are a size in the `Tf` and a size in the `Tm`.
private struct Look {
    var font: String
    var size: CGFloat
    var color: PDFColor
    /// How far above the line's own baseline it sits.
    var lift: CGFloat
    var mode: Int
    /// Width against height: 1 for type at its natural proportions.
    var stretch: CGFloat
    /// How far off upright a slanted matrix leans it. Not an italic face, which
    /// is a font of its own.
    var lean: CGFloat

    func changes(to other: Look) -> [String] {
        var out: [String] = []
        if font != other.font { out.append("\(font) became \(other.font)") }
        if abs(size - other.size) > 0.06 { out.append("size \(short(size)) became \(short(other.size))") }
        if !color.matches(other.color) { out.append("colour \(short(color)) became \(short(other.color))") }
        if abs(lift - other.lift) > 0.06 { out.append("raised \(short(lift)) became \(short(other.lift))") }
        if mode != other.mode { out.append("render mode \(mode) became \(other.mode)") }
        if abs(stretch - other.stretch) > 0.01 { out.append("width \(short(stretch)) became \(short(other.stretch))") }
        if abs(lean - other.lean) > 0.01 { out.append("slant \(short(lean)) became \(short(other.lean))") }
        return out
    }
}

private func short(_ value: CGFloat) -> String { String(format: "%.2f", value) }
private func short(_ color: PDFColor) -> String {
    [color.red, color.green, color.blue].map(short).joined(separator: "/")
}

private struct Letter {
    var text: String
    var code: UInt32
    var look: Look
    var origin: CGPoint
    var end: CGFloat
    var fontIsBold: Bool
}

private struct Word {
    var text: String
    var letters: [Letter]
    /// Which line of the page it is on, counted from the top.
    var line: Int

    var left: CGFloat { letters.first?.origin.x ?? 0 }
    var right: CGFloat { letters.last?.end ?? 0 }
    /// The line's baseline, whatever the word itself is raised by.
    var baseline: CGFloat { letters.first.map { $0.origin.y - $0.look.lift } ?? 0 }
    var size: CGFloat { letters.first?.look.size ?? 0 }
    var box: CGRect {
        CGRect(x: left, y: baseline - size * 0.25, width: right - left, height: size * 1.1)
    }
    /// Where each letter sits against the first, which is the word's spacing.
    var spacing: [CGFloat] { letters.map { $0.origin.x - left } }
}

/// A page as words, split where there is a gap on the page. A space character, a
/// `TJ` number and a pen moved along all leave one, and all look the same.
private struct Reading {
    let page: PageUnderTest
    let words: [Word]

    init(_ data: Data, page index: Int = 0) throws {
        page = try #require(PageUnderTest(data: data, page: index), "the file would not open again")
        var words: [Word] = []

        for (number, line) in PDFTextLines.group(page.model.runs.filter(\.isVisible)).enumerated() {
            var letters: [(letter: Letter, startsWord: Bool)] = []
            var pen: CGFloat?
            var spaced = true
            for run in line.runs {
                let across = hypot(run.transform.a, run.transform.b), up = hypot(run.transform.c, run.transform.d)
                guard across > 0, up > 0, run.declaredSize != 0 else { continue }
                let unit = across / abs(run.declaredSize)
                let look = Look(
                    font: run.font.displayName, size: up, color: run.color, lift: 0, mode: run.renderMode,
                    stretch: across / up,
                    lean: (run.transform.a * run.transform.c + run.transform.b * run.transform.d) / (across * up)
                )
                for (glyph, origin) in zip(run.glyphs, run.glyphOrigins) {
                    let drawn = origin.x + glyph.width / 1000 * across
                    let gap = pen.map { origin.x - $0 } ?? 0
                    pen = drawn + run.characterSpacing * unit
                    if glyph.text == " " || glyph.text == "\u{A0}" { spaced = true; continue }
                    letters.append((
                        Letter(text: glyph.text, code: glyph.code, look: look, origin: origin, end: drawn,
                               fontIsBold: run.font.isBold),
                        spaced || gap > up * 0.16
                    ))
                    spaced = false
                }
            }

            // The baseline is the one most of the line's letters stand on.
            var heights: [Int: Int] = [:]
            for item in letters { heights[Int((item.letter.origin.y * 20).rounded()), default: 0] += 1 }
            let common = heights.max { ($0.value, $1.key) < ($1.value, $0.key) }
            let baseline = CGFloat(common?.key ?? 0) / 20
            for var item in letters {
                item.letter.look.lift = item.letter.origin.y - baseline
                if item.startsWord || words.last?.line != number {
                    words.append(Word(text: item.letter.text, letters: [item.letter], line: number))
                } else {
                    words[words.count - 1].text += item.letter.text
                    words[words.count - 1].letters.append(item.letter)
                }
            }
        }
        self.words = words
    }

    /// A word that is on the page exactly once.
    func word(_ text: String) throws -> Word {
        let found = words.filter { $0.text == text }
        try #require(found.count == 1, "“\(text)” is on the page \(found.count) times: \(words.map(\.text).joined(separator: " "))")
        return found[0]
    }

    /// The paragraph every edit here is made to.
    func paragraph(_ text: String = "Monday") throws -> PDFTextBlock {
        try #require(page.blocks.first { $0.text.contains(text) }, "no paragraph says “\(text)”")
    }

    /// The words of that paragraph, line by line.
    func lines(of words: [Word]) -> [[Word]] {
        Dictionary(grouping: words, by: \.line).sorted { $0.key < $1.key }.map(\.value)
    }
}

/// The words that are on both pages once and look different, and how.
///
/// Words rather than positions, because a retype is allowed to move everything
/// after it. `removed` names the ones the edit took away.
private func lost(_ before: Reading, _ after: Reading, removed: Set<String> = []) -> [String] {
    func once(_ reading: Reading) -> [String: Word] {
        Dictionary(grouping: reading.words, by: \.text).compactMapValues { $0.count == 1 ? $0[0] : nil }
    }
    let now = once(after)
    let there = Set(after.words.map(\.text))
    var out: [String] = []
    for (text, word) in once(before).sorted(by: { ($0.value.line, $0.value.left) < ($1.value.line, $1.value.left) })
    where !removed.contains(text) {
        guard let new = now[text] else {
            if !there.contains(text) { out.append("“\(text)” is gone from: \(after.words.map(\.text).joined(separator: " "))") }
            continue
        }
        guard new.letters.count == word.letters.count else {
            out.append("“\(text)” is drawn with \(new.letters.count) glyphs, not \(word.letters.count)")
            continue
        }
        var seen: [String] = []
        for (old, new) in zip(word.letters, new.letters) {
            for change in old.look.changes(to: new.look) where !seen.contains(change) { seen.append(change) }
        }
        if !seen.isEmpty { out.append("“\(text)”: " + seen.joined(separator: ", ")) }
    }
    return out
}

private func summary(_ problems: [String]) -> Comment {
    Comment(rawValue: "\(problems.count) lost: " + problems.prefix(6).joined(separator: "; "))
}

// MARK: - Making the edit

/// A retype, committed the way the app commits one: every character in its own
/// font if that can say it, and otherwise in the face the app suggests.
private func retyping(
    _ block: PDFTextBlock, on page: PageUnderTest, as text: String, size: CGFloat? = nil, color: PDFColor? = nil
) throws -> Data {
    let written = size == nil && color == nil
        ? try page.retyping(text, in: block)
        : try page.applying(text, to: block, size: size, color: color)
    return try #require(written, "the edit wrote nothing")
}

private func retyping(_ data: Data, _ old: String, as new: String, in paragraph: String = "Monday") throws -> Data {
    let reading = try Reading(data)
    let block = try reading.paragraph(paragraph)
    try #require(block.text.contains(old), "the paragraph reads “\(block.text)”")
    return try retyping(block, on: reading.page, as: block.text.replacingOccurrences(of: old, with: new))
}

/// A drag, committed the way the app commits one.
private func reframing(
    _ data: Data, by delta: CGPoint = .zero, width: CGFloat = 1, saying change: (old: String, new: String)? = nil,
    paragraph: String = "Monday"
) throws -> Data {
    let page = try Reading(data).page
    let block = try Reading(data).paragraph(paragraph)
    var frame = block.frame
    frame.origin.x += delta.x
    frame.origin.y += delta.y
    frame.width *= width
    let text = change.map { block.text.replacingOccurrences(of: $0.old, with: $0.new) } ?? block.text
    let change = try #require(try PDFReflow.change(
        for: block, replacement: text, frame: frame, font: nil, size: nil, color: nil
    ), "the edit wrote nothing")
    var edit = PDFTextRewriter.PageEdit(page: page.page, model: page.model)
    switch change {
    case let .rewrite(plan): edit.rewrites = [plan]
    case let .promote(insertion): edit.insertions = [insertion]
    case let .delete(runs): edit.removing = runs
    }
    return try PDFTextRewriter.apply([edit], file: page.file).data
}

/// The four things people do to a paragraph.
private enum Edit: String, CaseIterable, CustomTestStringConvertible {
    case typingBefore = "typing earlier in the line"
    case typingAfter = "typing later in the line"
    case moving
    case narrowing

    static let typing: [Edit] = [.typingBefore, .typingAfter]
    static let drop = CGPoint(x: 20, y: -150)

    var testDescription: String { rawValue }

    /// The words that aren't meant to be there afterwards.
    var removed: Set<String> { self == .typingAfter ? ["should"] : [] }

    /// Built out of letters every fixture already has, so a subset font can set
    /// it and nothing here turns on a missing glyph.
    func make(_ data: Data) throws -> Data {
        switch self {
        case .typingBefore: try retyping(data, "Monday", as: "another Monday")
        case .typingAfter: try retyping(data, "should", as: "shall")
        case .moving: try reframing(data, by: Self.drop)
        case .narrowing: try reframing(data, width: 0.75)
        }
    }
}

// MARK: - Making the page

private enum Face: String {
    case regular = "F1", bold = "F2", italic = "F3", serif = "F4", typewriter = "F5"
    /// The two fonts whose codes are not letters.
    case symbol = "F6", dingbats = "F7"
    /// States a character for its codes that is not the one the encoding names:
    /// an alternate “a” (drawn å, so it can be seen), and an “fi” ligature.
    case mapped = "F8"
    /// One picture, and nothing anywhere saying what it stands for.
    case icon = "F9"

    static let system: [Face: CTFont] = Dictionary(uniqueKeysWithValues: [
        (Face.regular, "Helvetica"), (.bold, "Helvetica-Bold"), (.italic, "Helvetica-Oblique"),
        (.serif, "Times-Roman"), (.typewriter, "Courier"), (.mapped, "Helvetica"),
    ].map { ($0.0, CTFontCreateWithName($0.1 as CFString, 1000, nil)) })

    func width(_ character: Character) -> CGFloat {
        switch self {
        case .symbol: return 631
        case .dingbats: return 755
        case .icon: return 800
        default:
            var units = Array(String(character).utf16), glyphs = [CGGlyph](repeating: 0, count: 2)
            guard let font = Self.system[self], units.count == 1,
                  CTFontGetGlyphsForCharacters(font, &units, &glyphs, 1) else { return 500 }
            return CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, nil, 1)
        }
    }

    func code(_ character: Character) -> String {
        switch character {
        case "å": "\\214"
        case "ﬁ": "\\336"
        case "•": "\\225"
        default: String(character)
        }
    }
}

/// A stretch of a paragraph set one way.
private struct Piece {
    var text: String
    var face = Face.regular
    var size: CGFloat = 12
    /// Operators that put its state on, and the ones that take it off again.
    var on = "", off = ""
    var letterSpacing: CGFloat = 0
    var wordSpacing: CGFloat = 0
    var stretch: CGFloat = 100
    var rise: CGFloat = 0
    /// Raises it by moving the line instead of with `Ts`, as most writers do.
    var raisedByMoving = false
    var lean: CGFloat = 0

    func advance(_ character: Character) -> CGFloat {
        (face.width(character) / 1000 * size + letterSpacing + (character == " " ? wordSpacing : 0)) * stretch / 100
    }
}

/// Sets a paragraph the way a word processor would: wrapped to its column from
/// the fonts' own widths, one operator to a stretch.
private struct Setting {
    var pieces: [Piece]
    var origin = CGPoint(x: 40, y: 340)
    var column: CGFloat = 360
    var leading: [CGFloat] = [16]
    var justified = false
    var centred = false
    /// Each stretch in a text object and a saved state of its own.
    var separately = false
    /// Spaces left out and their width put in the `TJ`, as TeX does.
    var gapsByMoving = false
    /// Kerning inside every word, pair by pair, as a typesetter would leave it.
    var kerned = false
    /// Every line inside a clip no bigger than itself. Only with `separately`.
    var clipped = false

    /// What a perfect edit would have made: the same paragraph set afresh, with
    /// the change already in it.
    func edited(_ edit: Edit) throws -> Setting {
        var out = self
        switch edit {
        case .typingBefore, .typingAfter:
            let (old, new) = edit == .typingBefore ? ("Monday", "another Monday") : ("should", "shall")
            for index in out.pieces.indices { out.pieces[index].text = out.pieces[index].text.replacingOccurrences(of: old, with: new) }
        case .moving:
            out.origin.x += Edit.drop.x
            out.origin.y += Edit.drop.y
        case .narrowing:
            out.column = try Reading(Sheet.of(self)).paragraph().frame.width * 0.75
        }
        return out
    }

    /// How far a pair is pulled together, in thousandths. Which one a pair gets
    /// is up to its letters, so the same pair is kerned the same way everywhere.
    private static let kerning: [Int] = [30, 55, 20, 40]

    func operators() -> String {
        let all = pieces.indices.flatMap { index in pieces[index].text.map { (character: $0, piece: index) } }
        func width(_ range: Range<Int>) -> CGFloat { range.reduce(0) { $0 + pieces[all[$1].piece].advance(all[$1].character) } }

        var lines: [Range<Int>] = []
        var start = 0, end = 0, index = 0
        while index < all.count {
            var stop = index
            while stop < all.count, all[stop].character == " " { stop += 1 }
            while stop < all.count, all[stop].character != " " { stop += 1 }
            if end > start, width(start ..< stop) > column {
                lines.append(start ..< end)
                start = index
                while start < all.count, all[start].character == " " { start += 1 }
            }
            end = stop
            index = stop
        }
        lines.append(start ..< end)

        var out = separately ? "" : "BT\n"
        var y = origin.y
        for (number, line) in lines.enumerated() {
            let natural = width(line)
            let spaces = line.filter { all[$0].character == " " }.count
            let gap = justified && number < lines.count - 1 && spaces > 0 ? (column - natural) / CGFloat(spaces) : 0
            var x = origin.x + (centred ? (column - natural) / 2 : 0)
            if !separately { out += "1 0 0 1 \(n(x)) \(n(y)) Tm\n" }

            var from = line.lowerBound
            while from < line.upperBound {
                let piece = pieces[all[from].piece]
                var to = from
                while to < line.upperBound, all[to].piece == all[from].piece { to += 1 }
                let shown = all[from ..< to].map(\.character)
                let advance = shown.reduce(0) { $0 + piece.advance($1) + ($1 == " " ? gap : 0) }
                    - (kerned ? CGFloat(kerns(shown).reduce(0, +)) / 1000 * piece.size : 0)

                let placed = piece.lean != 0 || piece.raisedByMoving
                let matrix = "1 0 \(n(piece.lean)) 1 \(n(x)) \(n(y + (piece.raisedByMoving ? piece.rise : 0))) Tm\n"
                let clip = clipped ? "\(n(origin.x - 2)) \(n(y - 4)) \(n(column + 4)) 15 re W n " : ""
                out += separately ? "q \(clip)\(piece.on)\nBT\n\(matrix)" : "\(piece.on)\n" + (placed ? matrix : "")
                out += "/\(piece.face.rawValue) \(n(piece.size)) Tf\n"
                let states: [(String, CGFloat, CGFloat)] = [
                    ("Tc", piece.letterSpacing, 0), ("Tw", piece.wordSpacing + gap, 0), ("Tz", piece.stretch, 100),
                    ("Ts", piece.raisedByMoving ? 0 : piece.rise, 0),
                ]
                for state in states where state.1 != state.2 || justified && state.0 == "Tw" { out += "\(n(state.1)) \(state.0)\n" }
                out += show(shown, piece) + "\n"
                if separately {
                    out += "ET Q\n"
                } else {
                    for state in states where state.1 != state.2 && !(justified && state.0 == "Tw") { out += "\(n(state.2)) \(state.0)\n" }
                    out += "\(piece.off)\n"
                    if placed { out += "1 0 0 1 \(n(x + advance)) \(n(y)) Tm\n" }
                }
                x += advance
                from = to
            }
            y -= leading[number % leading.count]
        }
        return out + (justified && !separately ? "0 Tw\n" : "") + (separately ? "" : "ET\n")
    }

    private func kerns(_ shown: [Character]) -> [Int] {
        zip(shown, shown.dropFirst()).map { left, right in
            left == " " || right == " " ? 0 : Self.kerning[left.unicodeScalars.first!.hashed(with: right.unicodeScalars.first!) % 4]
        }
    }

    private func show(_ shown: [Character], _ piece: Piece) -> String {
        if kerned {
            let kerns = kerns(shown)
            return "[" + shown.indices.map { index in
                "(\(piece.face.code(shown[index])))" + (index < kerns.count ? " \(kerns[index]) " : "")
            }.joined() + "] TJ"
        }
        if gapsByMoving {
            let space = Int(piece.face.width(" "))
            return "[" + shown.split(separator: " ", omittingEmptySubsequences: false)
                .map { "(" + $0.map(piece.face.code).joined() + ")" }.joined(separator: " -\(space) ") + "] TJ"
        }
        return "(" + shown.map(piece.face.code).joined() + ") Tj"
    }
}

private extension Unicode.Scalar {
    func hashed(with other: Unicode.Scalar) -> Int { Int(value * 3 + other.value) }
}

private func n(_ value: CGFloat) -> String { String(format: "%.4f", value) }

private let note = "A separate note at the foot of the page"

/// The page every hand-built paragraph goes on, with a note below it.
private enum Sheet {
    static let size = CGSize(width: 440, height: 400)
    /// Everything above the note: where the paragraph is, was, or may go.
    static let working = CGRect(x: 0, y: 90, width: 440, height: 310)

    /// The top of the page, where every paragraph starts out.
    static let paragraph = CGRect(x: 0, y: 250, width: 420, height: 150)

    static let noteOperators = "BT /F1 12 Tf 1 0 0 1 40 60 Tm (\(note)) Tj ET\n"

    static func of(_ setting: Setting, then rest: String = noteOperators) -> Data { page(setting.operators() + rest) }

    static func page(
        _ content: String, form: String? = nil, box: String = "0 0 440 400", annotations: String = ""
    ) -> Data {
        func stream(_ dictionary: String, _ body: String) -> String { HandBuiltPDF.stream(dictionary, body) }
        let profile = CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data? ?? Data()
        let hex = profile.map { String(format: "%02X", $0) }.joined() + ">"
        let base = "/Type /Font /Subtype /Type1 /BaseFont"
        let tint = "/FunctionType 2 /Domain [0 1] /N 1"
        let resources = """
        << /Font << /F1 << \(base) /Helvetica /Encoding /WinAnsiEncoding >> \
        /F2 << \(base) /Helvetica-Bold /Encoding /WinAnsiEncoding >> \
        /F3 << \(base) /Helvetica-Oblique /Encoding /WinAnsiEncoding >> \
        /F4 << \(base) /Times-Roman /Encoding /WinAnsiEncoding >> \
        /F5 << \(base) /Courier /Encoding /WinAnsiEncoding >> \
        /F6 << \(base) /Symbol /FirstChar 97 /LastChar 97 /Widths [631] >> \
        /F7 << \(base) /ZapfDingbats /FirstChar 52 /LastChar 52 /Widths [755] >> \
        /F8 << \(base) /Helvetica /Encoding /MacRomanEncoding /ToUnicode 8 0 R >> \
        /F9 << /Type /Font /Subtype /Type3 /FontBBox [0 0 800 800] /FontMatrix [0.001 0 0 0.001 0 0] \
        /CharProcs << /picture 9 0 R >> /Encoding << /Type /Encoding /Differences [65 /picture] >> \
        /FirstChar 65 /LastChar 65 /Widths [800] /Resources << >> >> >> \
        /ExtGState << /Faded << /ca 0.35 /CA 0.35 >> /Solid << /ca 1 /CA 1 >> >> \
        /ColorSpace << /ICC [/ICCBased 5 0 R] \
        /Cal [/CalRGB << /WhitePoint [0.9505 1 1.089] /Gamma [2.2 2.2 2.2] \
        /Matrix [0.4124 0.2126 0.0193 0.3576 0.7152 0.1192 0.1805 0.0722 0.9505] >>] \
        /Lab [/Lab << /WhitePoint [0.9642 1 0.8249] /Range [-100 100 -100 100] >>] \
        /Spot [/Separation /House#20Red /DeviceRGB << \(tint) /C0 [1 1 1] /C1 [0.8 0.1 0.2] >>] \
        /Two [/DeviceN [/One /Other] /DeviceRGB 6 0 R] \
        /Listed [/Indexed /DeviceRGB 1 <00000014781E>] >> \
        /Pattern << /Blend << /PatternType 2 /Shading << /ShadingType 2 /ColorSpace /DeviceRGB \
        /Coords [0 0 440 0] /Extend [true true] /Function << \(tint) /C0 [0.1 0.4 0.9] /C1 [0.1 0.4 0.9] >> >> >> /Tiles 7 0 R >> \
        /Shading << /Flat << /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 440 0] /Extend [true true] \
        /Function << \(tint) /C0 [0.1 0.6 0.3] /C1 [0.1 0.6 0.3] >> >> /Sunset << /ShadingType 2 /ColorSpace /DeviceRGB /Coords [40 0 400 0] /Extend [true true] \
        /Function << \(tint) /C0 [0.9 0.3 0.1] /C1 [0.2 0.1 0.7] >> >> >> \(form == nil ? "" : "/XObject << /Fm 10 0 R >>") >>
        """
        let toUnicode = """
        /CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Alternates def /CMapType 2 def
        1 begincodespacerange <00> <FF> endcodespacerange
        2 beginbfchar <8C> <0061> <DE> <00660069> endbfchar
        endcmap end end
        """
        return HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 440 400] /Contents 4 0 R /Annots [\(annotations)] \
            /Resources \(resources) >>
            """,
            stream("", content),
            stream("/N 3 /Filter /ASCIIHexDecode", hex),
            stream("/FunctionType 4 /Domain [0 1 0 1] /Range [0 1 0 1 0 1]", "{ pop pop 0.1 0.6 0.3 }"),
            stream("""
            /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 4 4] /XStep 4 /YStep 4 /Resources << >>
            """, "0.7 0.2 0.6 rg 0 0 4 4 re f"),
            stream("", toUnicode),
            stream("", "800 0 d0 0 0 700 700 re f"),
        ] + (form.map { [stream("/Type /XObject /Subtype /Form /BBox [\(box)] /Resources \(resources)", $0)] } ?? [])).data()
    }

    /// The paragraph nearly every test edits: something set differently in the
    /// middle of a line, with plain words either side of it.
    static func pieces(_ phrase: Piece) -> [Piece] {
        [
            Piece(text: "The committee met on Monday and the "),
            phrase,
            Piece(text: " should keep its budget for the coming year, with every number published each quarter so that all members can follow them."),
        ]
    }

    static func with(_ phrase: Piece) -> Data { of(Setting(pieces: pieces(phrase))) }

    static let phrase = "northern region"

    /// Four kinds of styling in one paragraph, for the tests that are about the
    /// edit rather than about the style.
    static let mixed: [Piece] = [
        Piece(text: "The committee met on Monday and the "),
        Piece(text: phrase, face: .bold),
        Piece(text: " should keep its "),
        Piece(text: "budget", on: "0.8 0.1 0.1 rg", off: "0 g"),
        Piece(text: " for the coming "),
        Piece(text: "year", face: .italic),
        Piece(text: "7", size: 7, rise: 4, raisedByMoving: true),
        Piece(text: " with every number published each quarter so that "),
        Piece(text: "all members", face: .bold),
        Piece(text: " can follow them."),
    ]
}

// MARK: - Looking at it

private func rendered(_ data: Data) throws -> RenderedPage { try #require(RenderedPage(data: data, page: 0, scale: 4)) }

/// The colour a word is painted: the pixel in it furthest from the paper. At
/// four pixels to the point a stem has a middle nothing has blended.
private func ink(of word: Word, in page: RenderedPage) -> [Int] {
    var strongest = [255, 255, 255], furthest = 0
    forEachPixel(of: page, in: word.box) { index in
        let pixel = (0 ..< 3).map { Int(page.pixels[index + $0]) }
        let distance = pixel.reduce(0) { $0 + (255 - $1) }
        if distance > furthest { furthest = distance; strongest = pixel }
    }
    return strongest
}

private func forEachPixel(of page: RenderedPage, in area: CGRect, _ body: (Int) -> Void) {
    let top = CGFloat(page.height) / page.scale
    let rows = max(0, Int((top - area.maxY) * page.scale)) ..< min(page.height, max(0, Int((top - area.minY) * page.scale)))
    let columns = max(0, Int(area.minX * page.scale)) ..< min(page.width, max(0, Int(area.maxX * page.scale)))
    for y in rows { for x in columns { body((y * page.width + x) * 4) } }
}

private func agrees(_ a: [Int], _ b: [Int], within slack: Int = 12) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= slack } }

/// How many pixels outside the paragraph's part of the page have changed.
private func disturbed(_ before: Data, _ after: Data, outside area: CGRect = Sheet.working) throws -> Int {
    try rendered(before).differences(from: rendered(after), ignoring: area)
}

/// How many pixels differ once the page is slid by a whole number of points.
private func misplaced(_ before: Data, _ after: Data, by delta: CGPoint, in area: CGRect = Sheet.working) throws -> (count: Int, ink: Int) {
    let a = try rendered(before), b = try rendered(after)
    let dx = Int(delta.x * a.scale), dy = -Int(delta.y * a.scale)
    var count = 0, ink = 0
    func isInk(_ page: RenderedPage, _ i: Int) -> Bool { page.pixels[i ..< i + 3].contains { $0 < 200 } }
    forEachPixel(of: a, in: area) { index in
        if isInk(a, index) { ink += 1 }
        let x = index / 4 % a.width + dx, y = index / 4 / a.width + dy
        guard x >= 0, x < b.width, y >= 0, y < b.height else { return }
        let other = (y * b.width + x) * 4
        if (0 ..< 3).contains(where: { abs(Int(a.pixels[index + $0]) - Int(b.pixels[other + $0])) > 96 }) { count += 1 }
    }
    return (count, ink)
}

// MARK: - What a word looks like

@Suite("Style preservation")
struct StylePreservationTests {
    // MARK: Whether the tests can be believed

    /// CONTROL. Every hand-built paragraph is read as one paragraph of several
    /// lines, with the words either side of the phrase on the phrase's line —
    /// which is what makes “earlier in the line” and “later in the line” true.
    @Test("Control: the fixtures are what they claim to be")
    func fixtures() throws {
        for piece in [Piece(text: Sheet.phrase), Piece(text: Sheet.phrase, face: .bold), Piece(text: Sheet.phrase, letterSpacing: 1.2)] {
            let reading = try Reading(Sheet.with(piece))
            let block = try reading.paragraph()
            #expect(block.lines.count >= 3 && !block.text.contains("\n"), "read as \(block.lines.count) lines: \(block.text)")
            let line = try reading.word("Monday").line
            for word in ["northern", "region", "should"] { #expect(try reading.word(word).line == line, "“\(word)” is on another line") }
        }
        let mixed = try Reading(Sheet.of(Setting(pieces: Sheet.mixed)))
        #expect(try mixed.word("region").letters.allSatisfy(\.fontIsBold))
        #expect(try mixed.word("budget").letters[0].look.color.matches(PDFColor(red: 0.8, green: 0.1, blue: 0.1)))
        #expect(try abs(#require(mixed.word("year7").letters.last).look.lift - 4) < 0.06)
    }

    /// CONTROL. The same edits, by the same route, to a paragraph with nothing
    /// in it to lose. If this fails the comparison is wrong, not the engine.
    @Test("Control: a paragraph set all one way comes through", arguments: Edit.allCases)
    fileprivate func plain(_ edit: Edit) throws {
        let before = Sheet.with(Piece(text: Sheet.phrase))
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
    }

    fileprivate static let settings: [(name: String, setting: Setting)] = [
        ("mixed styles", Setting(pieces: Sheet.mixed)),
        ("mixed styles, each on its own", Setting(pieces: Sheet.mixed, separately: true)),
        ("justified", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, face: .bold)), justified: true)),
        ("kerned", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), kerned: true)),
        ("spaced by TJ", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), gapsByMoving: true)),
        ("letter-spaced", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, letterSpacing: 1.2)))),
        ("condensed and slanted", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, stretch: 80, lean: 0.21)))),
        ("spot colour", Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, on: "/Spot cs 1 scn", off: "0 g")))),
    ]

    /// CONTROL. What the tests ask for can be had. Each paragraph is set again
    /// from scratch with the change already in it, which is what a perfect edit
    /// would leave, and has to satisfy the same comparisons.
    @Test("Control: a perfect edit passes", arguments: settings.map(\.name), Edit.allCases)
    fileprivate func ideal(_ name: String, _ edit: Edit) throws {
        let setting = try #require(Self.settings.first { $0.name == name }).setting
        let before = Sheet.of(setting), after = try Sheet.of(setting.edited(edit))
        let old = try Reading(before), new = try Reading(after)
        let problems = lost(old, new, removed: edit.removed) + respaced(old, new, ["committee", "northern", "region", "members"])
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
        if setting.justified { try checkJustified(before, after, edit) }
        if name == "spot colour" {
            #expect(try agrees(ink(of: old.word("northern"), in: rendered(before)), ink(of: new.word("northern"), in: rendered(after))))
        }
    }

    /// CONTROL. Lines above the first one that changed are left alone, so a
    /// phrase there keeps its look however the rest is rewritten.
    @Test("Control: a phrase above the edited line is untouched")
    func above() throws {
        let before = Sheet.with(Piece(text: Sheet.phrase, face: .bold))
        let after = try retyping(before, "follow", as: "all follow")
        let problems = try lost(Reading(before), Reading(after))
        #expect(problems.isEmpty, summary(problems))
    }

    // MARK: One kind of styling at a time

    /// Every edit, and whatever it says about the phrase in the middle and the
    /// words round it.
    private func check(_ phrase: Piece, _ edit: Edit) throws {
        let before = Sheet.with(phrase)
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("A bold phrase stays bold", arguments: Edit.allCases)
    fileprivate func bold(_ edit: Edit) throws { try check(Piece(text: Sheet.phrase, face: .bold), edit) }

    @Test("An italic phrase stays italic", arguments: Edit.allCases)
    fileprivate func italic(_ edit: Edit) throws { try check(Piece(text: Sheet.phrase, face: .italic), edit) }

    @Test("A phrase in another family stays in it", arguments: [Face.serif, .typewriter], [Edit.typingBefore, .moving])
    fileprivate func family(_ face: Face, _ edit: Edit) throws { try check(Piece(text: Sheet.phrase, face: face), edit) }

    @Test("A phrase at another size keeps it", arguments: [8.5, 13.5], [Edit.typingBefore, .moving])
    fileprivate func size(_ size: Double, _ edit: Edit) throws { try check(Piece(text: Sheet.phrase, size: size), edit) }

    @Test("A coloured phrase stays coloured", arguments: Edit.allCases)
    fileprivate func colour(_ edit: Edit) throws {
        try check(Piece(text: Sheet.phrase, on: "0.8 0.1 0.1 rg", off: "0 g"), edit)
    }

    /// Raised with `Ts`, which is how the spec says to, and by moving the line,
    /// which is how most writers do.
    @Test("Raised and lowered text stays there", arguments: [(4.0, false), (4.0, true), (-2.0, false), (-2.0, true)], [Edit.typingBefore, .moving])
    fileprivate func rise(_ raised: (Double, Bool), _ edit: Edit) throws {
        try check(Piece(text: Sheet.phrase, size: 8, rise: raised.0, raisedByMoving: raised.1), edit)
    }

    @Test("Condensed and expanded text keeps its width", arguments: [80.0, 115.0], [Edit.typingBefore, .moving])
    fileprivate func stretch(_ stretch: Double, _ edit: Edit) throws { try check(Piece(text: Sheet.phrase, stretch: stretch), edit) }

    /// Bold made by stroking round the letters, and an outline: what a program
    /// does for a weight the font does not have.
    @Test("Stroked text stays stroked", arguments: ["2 Tr 0.4 w", "1 Tr 0.4 w"], [Edit.typingBefore, .moving])
    fileprivate func stroked(_ state: String, _ edit: Edit) throws {
        try check(Piece(text: Sheet.phrase, on: state, off: "0 Tr 1 w"), edit)
    }

    /// Slanted by its matrix, which is how a program makes an italic the font
    /// does not have.
    @Test("A phrase slanted by its matrix stays slanted", arguments: Edit.allCases)
    fileprivate func slanted(_ edit: Edit) throws { try check(Piece(text: Sheet.phrase, lean: 0.21), edit) }

    /// The words whose letters are no longer the same distances apart.
    private func respaced(_ old: Reading, _ new: Reading, _ words: [String]) -> [String] {
        words.compactMap { word in
            guard let was = try? old.word(word).spacing, let now = try? new.word(word).spacing, was.count == now.count
            else { return "“\(word)” isn't there to measure" }
            let out = zip(was, now).map { abs($0 - $1) }.max() ?? 0
            return out < 0.06 ? nil : "the letters of “\(word)” have moved by up to \(short(out)) against each other"
        }
    }

    @Test("Letter-spaced text stays spaced", arguments: Edit.allCases)
    fileprivate func letterSpacing(_ edit: Edit) throws {
        let before = Sheet.with(Piece(text: Sheet.phrase, letterSpacing: 1.2))
        let problems = respaced(try Reading(before), try Reading(edit.make(before)), ["northern", "region"])
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("Word-spaced text stays spaced", arguments: [Edit.typingBefore, .typingAfter, .moving])
    fileprivate func wordSpacing(_ edit: Edit) throws {
        let before = Sheet.with(Piece(text: Sheet.phrase, wordSpacing: 5))
        func gap(_ data: Data) throws -> CGFloat {
            let reading = try Reading(data)
            let first = try reading.word("northern"), second = try reading.word("region")
            try #require(first.line == second.line)
            return second.left - first.right
        }
        let was = try gap(before), now = try gap(edit.make(before))
        #expect(abs(was - now) < 0.1, "the gap was \(short(was)) and is \(short(now))")
    }

    /// The writer's own kerning, in words nobody touched.
    @Test("Kerning inside words that did not change is kept", arguments: Edit.allCases)
    fileprivate func kerning(_ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), kerned: true))
        let problems = respaced(
            try Reading(before), try Reading(edit.make(before)),
            ["committee", "northern", "region", "keep", "coming", "number", "members"]
        )
        #expect(problems.isEmpty, summary(problems))
    }

    // MARK: Colour that is not three numbers

    /// The ways of stating a colour that are not `rg`. Judged by the pixels,
    /// since a reader that flattens them to RGB cannot be asked whether they
    /// survived: it calls the last spot colour here white.
    fileprivate static let colours: [(name: String, on: String)] = [
        ("grey", "0.6 g"), ("CMYK", "0 0.9 0.8 0 k"), ("calibrated", "/Cal cs 0.1 0.5 0.2 sc"),
        ("ICC profile", "/ICC cs 0.9 0.2 0.1 sc"), ("Lab", "/Lab cs 50 60 40 sc"), ("spot colour", "/Spot cs 1 scn"),
        ("two inks", "/Two cs 0.5 0.5 scn"), ("palette", "/Listed cs 1 sc"), ("gradient", "/Pattern cs /Blend scn"),
        ("tiles", "/Pattern cs /Tiles scn"), ("stroke", "1 Tr 1 w 0.1 0.5 0.8 RG"),
    ]

    @Test("A colour is kept whatever space states it", arguments: colours.map(\.name), [Edit.typingBefore, .moving])
    fileprivate func colourSpaces(_ name: String, _ edit: Edit) throws {
        let on = try #require(Self.colours.first { $0.name == name }).on
        let before = Sheet.with(Piece(text: Sheet.phrase, on: on, off: "0 g 0 Tr 1 w 0 G"))
        let after = try edit.make(before)
        let was = try rendered(before), now = try rendered(after)
        let old = try Reading(before), new = try Reading(after)
        #expect(try !agrees(ink(of: old.word("northern"), in: was), [0, 0, 0], within: 40), "the fixture's phrase is black to begin with")
        for word in ["northern", "Monday"] {
            let a = ink(of: try old.word(word), in: was), b = ink(of: try new.word(word), in: now)
            #expect(agrees(a, b), "“\(word)” was painted \(a) and is \(b)")
        }
    }

    /// The other way to fill type with a gradient: use the letters as a clip and
    /// pour the paint through them, which is what design tools do.
    @Test("A word filled through a clip keeps its fill", arguments: [Edit.typingBefore, .moving])
    fileprivate func clipFilled(_ edit: Edit) throws {
        let before = Sheet.page("""
        BT /F1 12 Tf 1 0 0 1 40 340 Tm (On Monday the ) Tj ET
        q BT 7 Tr /F2 12 Tf 1 0 0 1 124 340 Tm (northern) Tj ET /Flat sh Q
        BT /F1 12 Tf 1 0 0 1 180 340 Tm (region should report) Tj ET
        """ + "\n" + Sheet.noteOperators)
        let after = try edit.make(before)
        let was = ink(of: try Reading(before).word("northern"), in: try rendered(before))
        let now = ink(of: try Reading(after).word("northern"), in: try rendered(after))
        #expect(agrees(was, [26, 153, 77]), "the fixture's word is \(was)")
        #expect(agrees(was, now), "“northern” was painted \(was) and is \(now)")
    }

    @Test("Faded text stays faded", arguments: Edit.allCases)
    fileprivate func opacity(_ edit: Edit) throws {
        let before = Sheet.with(Piece(text: Sheet.phrase, on: "/Faded gs", off: "/Solid gs"))
        let after = try edit.make(before)
        let was = try rendered(before), now = try rendered(after)
        for word in ["northern", "Monday"] {
            let a = ink(of: try Reading(before).word(word), in: was), b = ink(of: try Reading(after).word(word), in: now)
            #expect(agrees(a, b), "“\(word)” was painted \(a) and is \(b)")
        }
    }

    // MARK: The first run's style spreading

    /// The other half of the same fault: a paragraph that opens with a bold
    /// word, a coloured one or a small raised one comes back all like that.
    fileprivate static let openings: [(name: String, piece: Piece)] = [
        ("bold", Piece(text: "Decision:", face: .bold)),
        ("coloured", Piece(text: "Decision:", on: "0.1 0.3 0.8 rg", off: "0 g")),
        ("letter-spaced capitals", Piece(text: "DECISION:", size: 11, letterSpacing: 1.2)),
        ("a raised note number", Piece(text: "7", size: 10, rise: 3)),
        ("a note number raised by moving", Piece(text: "7", size: 10, rise: 3, raisedByMoving: true)),
        ("a small note number", Piece(text: "7", size: 7, rise: 4, raisedByMoving: true)),
    ]

    @Test("The style a paragraph opens in stays on the opening", arguments: openings.map(\.name), [Edit.typingBefore, .moving, .narrowing])
    fileprivate func opening(_ name: String, _ edit: Edit) throws {
        let first = try #require(Self.openings.first { $0.name == name }).piece
        let before = Sheet.of(Setting(pieces: [
            first, Piece(text: " the committee met on Monday and the northern region should keep its budget for the coming year, with every number published each quarter."),
        ]))
        let old = try Reading(before)
        let new = try Reading(try edit.make(before))
        let problems = lost(old, new)
        #expect(problems.isEmpty, summary(problems))
        let spacing = respaced(old, new, ["committee", "budget"])
        #expect(spacing.isEmpty, summary(spacing))
        if edit == .typingBefore {
            let up = try new.word("committee").baseline - old.word("committee").baseline
            #expect(abs(up) < 0.06, "the whole line has moved up by \(short(up))")
        }
    }

    /// A later line that happens to start with a bold word hands its style to
    /// everything after it, when that is the first line to change.
    private func startingBold() throws -> (before: Data, after: Data) {
        let before = Sheet.of(Setting(pieces: [
            Piece(text: "The committee met on Monday and the northern region should "),
            Piece(text: "keep its budget", face: .bold),
            Piece(text: " for the coming year, with every number published each quarter so that all members can follow them."),
        ], column: 340))
        let old = try Reading(before)
        let bold = try old.word("keep")
        try #require(old.words.first { $0.line == bold.line }?.text == "keep", "the bold words don't start their line")
        return (before, try retyping(before, "coming", as: "whole coming"))
    }

    @Test("A line that starts bold doesn’t turn the rest bold")
    func lineStart() throws {
        let (before, after) = try startingBold()
        let problems = try lost(Reading(before), Reading(after))
        #expect(problems.isEmpty, summary(problems))
    }

    /// Lines are broken by measuring them, and what they are measured in has to
    /// be what they are set in. Here they are measured in the paragraph's first
    /// font and set in the changed line's.
    @Test("No line runs past the column the paragraph was in")
    func overhang() throws {
        let (before, after) = try startingBold()
        func edge(_ data: Data) throws -> CGFloat { try #require(try Reading(data).words.filter { $0.baseline > 100 }.map(\.right).max()) }
        let was = try edge(before), now = try edge(after)
        #expect(now <= was + 0.5, "a line now runs \(short(now - was)) points past the edge")
    }

    // MARK: Justified text

    /// Every line but the last ends where the column does. Judged from the last
    /// letter of each line rather than from any reading of the alignment.
    private func checkJustified(_ before: Data, _ after: Data, _ edit: Edit) throws {
        let old = try Reading(before)
        let was = old.lines(of: old.words.filter { $0.baseline > 200 })
        let edges = was.dropLast().compactMap(\.last?.right)
        try #require(edges.count >= 2 && edges.allSatisfy { abs($0 - edges[0]) < 1 }, "the fixture isn't justified: \(edges.map(short))")

        let block = try old.paragraph()
        let new = try Reading(after)
        let opening = try new.word("Monday")
        let lines = new.lines(of: new.words.filter { $0.line >= opening.line }).filter { line in
            !line.contains { $0.text == "note" }
        }
        #expect(lines.count >= 3)
        let right = switch edit {
        case .moving: edges[0] + Edit.drop.x
        case .narrowing: block.frame.origin.x + (edges[0] - block.frame.origin.x) * 0.75
        default: edges[0]
        }
        let ends = lines.dropLast().compactMap(\.last?.right)
        #expect(ends.allSatisfy { abs($0 - right) < 1 }, "the lines end at \(ends.map(short)), and the column at \(short(right))")
    }

    @Test("Justified text stays justified", arguments: Edit.allCases)
    fileprivate func justified(_ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), justified: true))
        try checkJustified(before, edit.make(before), edit)
    }

    @Test("Justified text with bold in it stays justified, and bold", arguments: Edit.allCases)
    fileprivate func justifiedMixed(_ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, face: .bold)), justified: true))
        let after = try edit.make(before)
        try checkJustified(before, after, edit)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    /// GUARD. Centring is worked out from widths, so it has to be worked out
    /// from the widths of every face in the line.
    @Test("Guard: a centred paragraph with bold in it stays centred", arguments: [Edit.typingBefore, .moving])
    fileprivate func centred(_ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase, face: .bold)), centred: true))
        let new = try Reading(try edit.make(before))
        let monday = try new.word("Monday").line
        let centre: CGFloat = 220 + (edit == .moving ? Edit.drop.x : 0)
        for line in new.lines(of: new.words.filter { $0.line >= monday }) where !line.contains(where: { $0.text == "note" }) {
            let middle = (try #require(line.first).left + #require(line.last).right) / 2
            #expect(abs(middle - centre) < 0.75, "a line is centred on \(short(middle)), not \(short(centre))")
        }
    }

    // MARK: Glyphs that are not the letters they read as

    /// A Greek letter in Symbol and a tick in Zapf Dingbats read as “a” and “4”
    /// to anything going by the code. Redrawn in Helvetica, they become that.
    @Test("A symbol doesn’t turn into a letter", arguments: [Face.symbol, .dingbats], [Edit.typingBefore, .moving])
    fileprivate func symbols(_ face: Face, _ edit: Edit) throws {
        let before = Sheet.with(Piece(text: face == .symbol ? "a" : "4", face: face))
        let after = try edit.make(before)
        func drawn(_ data: Data) throws -> [String] {
            try Reading(data).words.flatMap(\.letters).map(\.look.font).filter { ["Symbol", "ZapfDingbats"].contains($0) }
        }
        #expect(try drawn(before).count == 1)
        #expect(try drawn(after) == drawn(before), "the symbol isn't drawn in its own font any more")
    }

    /// An icon in a font that says nothing about it. It has no character, so it
    /// is not in the text that comes back from the editor, and is dropped.
    @Test("A picture glyph with no character isn’t dropped", arguments: Edit.allCases)
    fileprivate func icons(_ edit: Edit) throws {
        let before = Sheet.with(Piece(text: "A", face: .icon, on: "0.8 0.1 0.1 rg", off: "0 g"))
        func red(_ data: Data) throws -> Int {
            let page = try rendered(data)
            var count = 0
            forEachPixel(of: page, in: CGRect(origin: .zero, size: Sheet.size)) { index in
                if page.pixels[index] > 180, page.pixels[index + 1] < 60 { count += 1 }
            }
            return count
        }
        let was = try red(before), now = try red(edit.make(before))
        #expect(was > 500)
        #expect(abs(was - now) < was / 10, "\(was) red pixels became \(now)")
    }

    /// Two codes that read the same and are not drawn the same: a stylistic
    /// alternate, and the ligature a typesetter made of an f and an i.
    @Test("Alternates and ligatures in words that did not change are kept", arguments: ["cåtålogue", "ofﬁcer"], [Edit.typingBefore, .moving])
    fileprivate func alternates(_ word: String, _ edit: Edit) throws {
        let before = Sheet.with(Piece(text: word, face: .mapped))
        let reads = word == "ofﬁcer" ? "officer" : "catalogue"
        let old = try Reading(before).word(reads)
        let new = try Reading(try edit.make(before)).word(reads)
        #expect(old.letters.map(\.code) == new.letters.map(\.code), "“\(reads)” was glyphs \(old.letters.map(\.code)) and is \(new.letters.map(\.code))")
    }

    // MARK: Spacing the page made without a space

    /// TeX writes no spaces: the gap between two words is a number in a `TJ`.
    @Test("Words spaced by their TJ don’t run together", arguments: Edit.allCases)
    fileprivate func texGaps(_ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), gapsByMoving: true))
        let old = try Reading(before)
        #expect(old.words.map(\.text).joined(separator: " ").contains("committee met on Monday"))
        let problems = lost(old, try Reading(edit.make(before)), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    /// A bullet or a number, and the text of the item starting further along,
    /// over the lines below it.
    @Test("The text after a bullet stays lined up", arguments: ["\\225", "1."], Edit.allCases)
    fileprivate func bullets(_ bullet: String, _ edit: Edit) throws {
        let item = Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)), origin: CGPoint(x: 58, y: 340), column: 342).operators()
        let before = Sheet.page("BT /F1 12 Tf 1 0 0 1 40 340 Tm (\(bullet)) Tj ET\n" + item + Sheet.noteOperators)
        let old = try Reading(before)
        #expect(try abs(old.word("The").left - 58) < 0.1)
        let new = try Reading(try edit.make(before))
        let shift = edit == .moving ? Edit.drop.x : 0
        let first = try new.word("The")
        #expect(abs(first.left - 58 - shift) < 0.5, "the item's text starts at \(short(first.left)), not \(short(58 + shift))")
        let below = try #require(new.words.first { $0.line == first.line + 1 })
        #expect(abs(below.left - 58 - shift) < 0.5, "the line under it starts at \(short(below.left))")
    }

    // MARK: Several styles, and how the file holds them

    /// Every stretch in a `q … Q` and text object of its own, as Word and Quartz
    /// write them, so none of the state is in force where the next one starts.
    @Test("Styles survive however the file groups them", arguments: [false, true], Edit.allCases)
    fileprivate func grouping(_ separately: Bool, _ edit: Edit) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed, separately: separately))
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
    }

    /// macOS draws every page it prints through a form.
    @Test("Styles survive inside a form", arguments: Edit.allCases)
    fileprivate func form(_ edit: Edit) throws {
        let before = Sheet.page("q /Fm Do Q", form: Setting(pieces: Sheet.mixed).operators() + Sheet.noteOperators)
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
    }

    /// Each line clipped to itself, as programs that draw a box at a time do. No
    /// line can be drawn through another's clip, so this goes out by the same
    /// door — on a plain retype, which the app sends the same way.
    @Test("Styles survive when every line has a clip of its own", arguments: [true, false])
    func clippedLines(_ typing: Bool) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed, separately: true, clipped: true))
        let after = typing
            ? try reframing(before, saying: ("Monday", "another Monday")) : try reframing(before, by: Edit.drop)
        let old = try Reading(before), new = try Reading(after)
        let problems = lost(old, new)
        #expect(problems.isEmpty, summary(problems))
        let page = try rendered(after)
        for word in ["committee", "budget", "quarter", "them."] {
            #expect(try !agrees(ink(of: new.word(word), in: page), [255, 255, 255], within: 90), "“\(word)” isn't drawn")
        }
    }

    /// A form's box clips it, so a paragraph dragged past the edge is redrawn by
    /// the page. That is a different route through the engine, with its own way
    /// of forgetting.
    @Test("Styles survive being dragged out of a form")
    func outOfForm() throws {
        let before = Sheet.page("q /Fm Do Q\n" + Sheet.noteOperators, form: Setting(pieces: Sheet.mixed).operators(), box: "30 270 430 360")
        let after = try reframing(before, by: Edit.drop)
        let problems = try lost(Reading(before), Reading(after))
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
    }

    @Test("Letter spacing, width and fading survive being dragged out of a form", arguments: ["1.2 Tc", "80 Tz", "/Faded gs"])
    func stateOutOfForm(_ state: String) throws {
        let phrase = Piece(text: Sheet.phrase, on: state, off: "0 Tc 100 Tz /Solid gs", letterSpacing: state == "1.2 Tc" ? 1.2 : 0, stretch: state == "80 Tz" ? 80 : 100)
        let before = Sheet.page("q /Fm Do Q", form: Setting(pieces: Sheet.pieces(phrase)).operators(), box: "30 270 430 360")
        let after = try reframing(before, by: Edit.drop)
        let moved = try misplaced(before, after, by: Edit.drop, in: Sheet.paragraph)
        #expect(moved.count < moved.ink / 1000, "\(moved.count) of \(moved.ink) pixels aren't where the drag put them")
    }

    // MARK: Where typed text gets its style

    fileprivate struct Typing: CustomTestStringConvertible {
        var testDescription: String
        var old: String, new: String
        /// A word of the result, and what it should look like: a word that was
        /// there before.
        var typed: String, like: String
        var removed: Set<String> = []
    }

    /// In a paragraph that goes plain, bold, plain, red, plain.
    fileprivate static let typings: [Typing] = [
        .init(testDescription: "at the end of a bold word", old: "region", new: "regions", typed: "regions", like: "region", removed: ["region"]),
        .init(testDescription: "between two bold words", old: "northern region", new: "northern coastal region", typed: "coastal", like: "northern"),
        .init(testDescription: "over the whole bold phrase", old: "northern region", new: "western district", typed: "district", like: "region", removed: ["northern", "region"]),
        .init(testDescription: "in the plain words after it", old: "should", new: "should still", typed: "still", like: "should"),
        .init(testDescription: "at the end of the red word", old: "budget", new: "budgets", typed: "budgets", like: "budget", removed: ["budget"]),
        .init(testDescription: "at the very start", old: "The committee", new: "When the committee", typed: "When", like: "committee", removed: ["The"]),
    ]

    @Test("Typed text takes the style it was typed into, and nothing else changes", arguments: typings)
    fileprivate func typing(_ typing: Typing) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let old = try Reading(before), new = try Reading(retyping(before, typing.old, as: typing.new))
        let like = try #require(old.word(typing.like).letters.last).look
        for letter in try new.word(typing.typed).letters {
            let changes = like.changes(to: letter.look)
            #expect(changes.isEmpty, "the “\(letter.text)” of “\(typing.typed)”: \(changes.joined(separator: ", "))")
        }
        let problems = lost(old, new, removed: typing.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("Typing before a bold opening is bold")
    func typingAtStart() throws {
        let before = Sheet.of(Setting(pieces: [
            Piece(text: "Decision:", face: .bold),
            Piece(text: " the committee met on Monday and the northern region should keep its budget for the coming year."),
        ]))
        let old = try Reading(before), new = try Reading(retyping(before, "Decision:", as: "Final Decision:"))
        #expect(try new.word("Final").letters.allSatisfy { $0.look.changes(to: Look(font: "Helvetica-Bold", size: 12, color: .black, lift: 0, mode: 0, stretch: 1, lean: 0)).isEmpty })
        let problems = lost(old, new)
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("Deleting up to a style boundary leaves the other side alone", arguments: [
        ("northern region ", ["northern", "region"]), (" should keep its", ["should", "keep", "its"]), ("budget ", ["budget"]),
    ])
    func deleting(_ words: String, _ removed: [String]) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let old = try Reading(before), new = try Reading(retyping(before, words, as: ""))
        #expect(!new.words.contains { removed.contains($0.text) })
        let problems = lost(old, new, removed: Set(removed))
        #expect(problems.isEmpty, summary(problems))
    }

    // MARK: A change of style asked for

    /// The bar changes one thing about a paragraph. The others are not its to
    /// change.
    @Test("Recolouring a paragraph changes only its colour")
    func recolouring() throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let old = try Reading(before)
        let block = try old.paragraph(), blue = PDFColor(red: 0.1, green: 0.2, blue: 0.8)
        let new = try Reading(retyping(block, on: old.page, as: block.text, color: blue))
        for word in ["committee", "northern", "budget", "members"] {
            #expect(try new.word(word).letters.allSatisfy { $0.look.color.matches(blue) }, "“\(word)” isn't blue")
            var was = try old.word(word).letters[0].look
            was.color = blue
            let changes = try was.changes(to: new.word(word).letters[0].look)
            #expect(changes.isEmpty, "“\(word)”: \(changes.joined(separator: ", "))")
        }
    }

    @Test("Resizing a paragraph’s text leaves its faces and colours")
    func resizing() throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let old = try Reading(before)
        let block = try old.paragraph()
        let new = try Reading(retyping(block, on: old.page, as: block.text, size: 13))
        for word in ["committee", "northern", "budget", "members"] {
            var was = try old.word(word).letters[0].look
            was.size = 13
            let changes = try was.changes(to: new.word(word).letters[0].look)
            #expect(changes.isEmpty, "“\(word)”: \(changes.joined(separator: ", "))")
        }
    }

    // MARK: One edit after another

    @Test("Styles survive a second edit and a third", arguments: [
        [Edit.typingBefore, .typingAfter, .moving], [.moving, .typingBefore, .typingAfter], [.narrowing, .typingAfter, .typingBefore],
    ])
    fileprivate func again(_ edits: [Edit]) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        var data = before
        for edit in edits { data = try edit.make(data) }
        let problems = try lost(Reading(before), Reading(data), removed: Edit.typingAfter.removed)
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, data) == 0)
    }

    // MARK: Find and replace

    @Test("Replacing a word leaves the styles round it", arguments: [
        ("Monday", "Tuesday", ["Monday"]), ("region should", "region must", ["should"]), ("the northern", "every northern", []),
    ])
    func replacing(_ query: String, _ replacement: String, _ removed: [String]) throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let outcome = try PDFReplace.all(of: query, with: replacement, matchingCase: true, in: PDFFile(data: before))
        let after = try #require(outcome.data)
        let problems = try lost(Reading(before), Reading(after), removed: Set(removed + ["the", "The"]))
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("A bold phrase replaced is still bold")
    func replacingBold() throws {
        let before = Sheet.of(Setting(pieces: Sheet.mixed))
        let outcome = try PDFReplace.all(of: "northern region", with: "western district", matchingCase: true, in: PDFFile(data: before))
        let new = try Reading(#require(outcome.data))
        for word in ["western", "district"] { #expect(try new.word(word).letters.allSatisfy(\.fontIsBold), "“\(word)” isn't bold") }
        #expect(try new.word("should").letters.allSatisfy { !$0.fontIsBold })
        let problems = lost(try Reading(before), new, removed: ["northern", "region"])
        #expect(problems.isEmpty, summary(problems))
    }
}

// MARK: - Moving, and nothing else

/// A drag changes where a paragraph is. So the page afterwards is the page
/// before, slid — and that can be asked of the pixels directly, which finds the
/// losses nobody thought to list.
@Suite("Style preservation: moving")
struct MovingStyleTests {
    /// Each can be drawn anywhere, so that what a drag should have made can be
    /// drawn as well as what it did make.
    fileprivate static let subjects: [(name: String, drawn: (CGPoint) -> Data)] = {
        func set(_ setting: Setting) -> (CGPoint) -> Data {
            { delta in
                var setting = setting
                setting.origin.x += delta.x
                setting.origin.y += delta.y
                return Sheet.of(setting, then: "")
            }
        }
        /// Lines placed by hand, each with what comes before it.
        func show(_ lines: [(on: String, x: CGFloat, y: CGFloat, text: String)]) -> (CGPoint) -> Data {
            { delta in
                Sheet.page("BT\n" + lines.map {
                    "\($0.on) 1 0 0 1 \(n($0.x + delta.x)) \(n($0.y + delta.y)) Tm (\($0.text)) Tj\n"
                }.joined() + "ET\n")
            }
        }
        let plain = Sheet.pieces(Piece(text: Sheet.phrase))
        return [
            ("mixed styles", set(Setting(pieces: Sheet.mixed))),
            ("justified", set(Setting(pieces: plain, justified: true))),
            ("kerned", set(Setting(pieces: plain, kerned: true))),
            ("words spaced by TJ", set(Setting(pieces: plain, gapsByMoving: true))),
            ("lines unevenly spaced", set(Setting(pieces: plain, leading: [16, 19, 15]))),
            ("alternate glyphs", set(Setting(pieces: Sheet.pieces(Piece(text: "ofﬁce cåtålogue", face: .mapped))))),
            ("a line struck twice for weight", show([
                ("/F1 12 Tf", 40, 340, "Report of Monday"), ("", 40.4, 340, "Report of Monday"),
            ])),
            ("a drop shadow", show([
                ("/F2 14 Tf 0.7 g", 41, 339, "Report of Monday"), ("0 g", 40, 340, "Report of Monday"),
            ])),
            ("a gap made by moving along", show([
                ("/F1 12 Tf", 40, 340, "Due on Monday"), ("", 142, 340, "in full"),
            ])),
        ]
    }()

    private func compare(_ before: Data, _ after: Data) throws {
        let moved = try misplaced(before, after, by: Edit.drop, in: Sheet.paragraph)
        #expect(moved.ink > 1000)
        #expect(moved.count < moved.ink / 1000, "\(moved.count) of \(moved.ink) pixels are out of place")
    }

    /// CONTROL. The comparison has to be able to say yes.
    @Test("Control: a plain paragraph slides without a pixel out of place")
    func plain() throws {
        let before = Sheet.of(Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase))), then: "")
        try compare(before, reframing(before, by: Edit.drop))
    }

    /// CONTROL. And to say it about every one of these.
    @Test("Control: a perfect drag passes", arguments: subjects.map(\.name))
    func ideal(_ name: String) throws {
        let drawn = try #require(Self.subjects.first { $0.name == name }).drawn
        try compare(drawn(.zero), drawn(Edit.drop))
    }

    @Test("A drag changes where a paragraph is and nothing else", arguments: subjects.map(\.name))
    func moving(_ name: String) throws {
        let before = try #require(Self.subjects.first { $0.name == name }).drawn(.zero)
        try compare(before, reframing(before, by: Edit.drop))
    }
}

// MARK: - The rest of the page

@Suite("Style preservation: the rest of the page")
struct StyleLeakTests {
    fileprivate static let states: [(name: String, on: String)] = [
        ("font", ""), ("colour", "0.8 0.1 0.1 rg"), ("spot colour", "/Spot cs 1 scn"), ("letter spacing", "1.2 Tc"),
        ("word spacing", "4 Tw"), ("width", "80 Tz"), ("rise", "3 Ts"), ("render mode", "1 Tr 0.4 w"), ("fading", "/Faded gs"),
        ("leading", "30 TL"),
    ]

    /// GUARD. State set inside the paragraph and never taken off carries on into
    /// the text below it, which was drawn relying on that.
    @Test("Guard: text below keeps what the paragraph left set", arguments: states.map(\.name), Edit.allCases)
    fileprivate func inherited(_ name: String, _ edit: Edit) throws {
        let on = try #require(Self.states.first { $0.name == name }).on
        // The last words of the paragraph set it, and the note states nothing.
        var pieces = Sheet.pieces(Piece(text: Sheet.phrase, face: .bold))
        pieces[2].text = pieces[2].text.replacingOccurrences(of: " follow them.", with: "")
        pieces.append(Piece(text: " follow them.", face: name == "font" ? .bold : .regular, on: on))
        let before = Sheet.page(
            Setting(pieces: pieces).operators().replacingOccurrences(of: "ET\n", with: "")
                + "1 0 0 1 40 60 Tm (A separate note) Tj T* (at the foot) Tj ET\n"
        )
        #expect(try Reading(before).paragraph().text.contains("follow them"))
        #expect(try disturbed(before, edit.make(before)) == 0)
    }

    /// Recolouring puts the old colour back afterwards, and puts it back as RGB:
    /// what was a spot colour, a palette entry or CMYK is a different colour for
    /// everything that goes on using it.
    @Test("Recolouring a paragraph doesn’t recolour the text below it", arguments: ["/Spot cs 1 scn", "/Listed cs 1 sc", "0 0.9 0.8 0 k", "/Pattern cs /Blend scn", "/Lab cs 50 60 40 sc"])
    func recolouring(_ colour: String) throws {
        let body = Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase))).operators()
        let before = Sheet.page("\(colour)\n" + body.replacingOccurrences(of: "ET\n", with: "") + "1 0 0 1 40 60 Tm (\(note)) Tj ET\n")
        let reading = try Reading(before)
        let block = try reading.paragraph()
        let after = try retyping(block, on: reading.page, as: block.text, color: PDFColor(red: 0.1, green: 0.7, blue: 0.2))
        #expect(try disturbed(before, after) == 0)
    }

    /// `'` moves down a line and then shows. Replaced by an operator that only
    /// shows, the move goes with it, and everything after it rides up the page.
    /// Ghostscript writes these for every line it can.
    @Test("Text below doesn’t move when the lines were shown with '", arguments: Edit.allCases)
    fileprivate func apostrophe(_ edit: Edit) throws {
        let before = Sheet.page("""
        BT /F1 12 Tf 16 TL 1 0 0 1 40 356 Tm
        (The committee met on Monday and the northern region should keep) '
        (its budget for the coming year, with every number published each) '
        (quarter so that all members can follow them.) '
        248 TL (\(note)) ' ET
        """)
        let after = try edit.make(before)
        #expect(try disturbed(before, after) == 0)
        let old = try Reading(before), new = try Reading(after)
        #expect(try abs(new.word("foot").baseline - old.word("foot").baseline) < 0.05, "the note has moved")
    }

    /// The same for a paragraph of one line, which is written another way. `"`
    /// also sets the spacing for everything after it.
    @Test("A single line shown with ' or \" stays on its own line", arguments: ["(Minutes of Monday) '", "3 0.6 (Minutes of Monday) \""])
    func quote(_ shown: String) throws {
        let before = Sheet.page("""
        BT /F1 12 Tf 60 TL 1 0 0 1 40 400 Tm \(shown)
        220 TL (\(note)) ' ET
        """)
        let old = try Reading(before)
        let new = try Reading(retyping(before, "Minutes", as: "Minute"))
        let was = try old.word("Monday"), now = try new.word("Monday")
        #expect(abs(was.baseline - now.baseline) < 0.05, "the line has moved by \(short(now.baseline - was.baseline))")
        #expect(zip(was.spacing, now.spacing).allSatisfy { abs($0 - $1) < 0.06 }, "its letters are spaced differently")
        #expect(try disturbed(old.page.data, new.page.data) == 0)
    }

    /// GUARD. Type filled with a gradient is type used as a clip, and then a
    /// gradient poured over the page. A clip left with no letters in it could let
    /// the whole of that through.
    @Test("Guard: emptying gradient type doesn’t flood the page", arguments: [true, false])
    func gradient(_ deleting: Bool) throws {
        func word(_ text: String, _ x: Int) -> String { "q BT 7 Tr /F2 24 Tf 1 0 0 1 \(x) 340 Tm (\(text)) Tj ET /Sunset sh Q\n" }
        let before = Sheet.page(word("Monday ", 40) + word("Programme", 145) + Sheet.noteOperators)
        let area = CGRect(x: 30, y: 325, width: 380, height: 45)
        let reading = try Reading(before)
        let block = try reading.paragraph()
        #expect(try rendered(before).ink(in: area) > 1000)
        let after: Data
        if deleting {
            guard case let .delete(runs)? = PDFReflow.deletion(of: block) else { Issue.record("nothing to delete"); return }
            after = try PDFTextRewriter.apply(removing: runs, page: reading.page.page, model: reading.page.model, file: reading.page.file).data
        } else {
            after = try retyping(block, on: reading.page, as: block.text.replacingOccurrences(of: "Monday", with: "Mondays"))
        }
        let changed = try disturbed(before, after, outside: area)
        #expect(changed == 0, "\(changed) pixels away from the words have been painted")
    }
}

// MARK: - Files other programs wrote

@Suite("Style preservation: real writers")
struct WriterStyleTests {
    // MARK: Core Text

    /// A justified paragraph with bold, italic, colour, a raised figure and a
    /// kerned word, drawn by the system: subset fonts, a size in the matrix, and
    /// the spaces of each line widened in its `TJ`.
    fileprivate static func coreText(opening: String = "") -> Data {
        func font(_ name: String, _ size: CGFloat = 12) -> CTFont { CTFontCreateWithName(name as CFString, size, nil) }
        func colour(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        var alignment = CTTextAlignment.justified
        let style = withUnsafePointer(to: &alignment) { pointer in
            CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer)], 1)
        }
        let text = NSMutableAttributedString()
        func add(_ string: String, _ face: CTFont = font("Helvetica"), _ ink: CGColor = colour(0, 0, 0), lift: CGFloat = 0) {
            var attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): face, .init(kCTForegroundColorAttributeName as String): ink,
                .init(kCTParagraphStyleAttributeName as String): style,
            ]
            if lift != 0 { attributes[.init(kCTBaselineOffsetAttributeName as String)] = lift }
            text.append(NSAttributedString(string: string, attributes: attributes))
        }
        if !opening.isEmpty { add(opening, font("Helvetica-Bold")); add(" ") }
        add("The committee met on Monday and the ")
        add("northern region", font("Helvetica-Bold"))
        add(" should keep its ")
        add("budget", font("Helvetica"), colour(0.8, 0.1, 0.1))
        add(" for the coming ")
        add("year", font("Times-Italic", 13))
        add("7", font("Helvetica", 7), lift: 4)
        add(" with every number also published each quarter, so that another member can follow them.")

        func draw(_ size: CGSize, _ body: (CGContext) -> Void) -> Data {
            let sink = NSMutableData()
            var media = CGRect(origin: .zero, size: size)
            guard let consumer = CGDataConsumer(data: sink), let context = CGContext(consumer: consumer, mediaBox: &media, nil) else { return Data() }
            context.beginPDFPage(nil)
            body(context)
            context.endPDFPage()
            context.closePDF()
            return sink as Data
        }
        return draw(Sheet.size) { context in
            for (string, rect) in [(text, CGRect(x: 40, y: 200, width: 360, height: 160)), (NSMutableAttributedString(string: note, attributes: [.init(kCTFontAttributeName as String): font("Helvetica")]), CGRect(x: 40, y: 40, width: 360, height: 30))] {
                let setter = CTFramesetterCreateWithAttributedString(string)
                CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil), context)
            }
        }
    }

    /// CONTROL.
    @Test("Control: Core Text wrote what it was asked to")
    func coreTextFixture() throws {
        let reading = try Reading(Self.coreText())
        #expect(try reading.paragraph().lines.count >= 3)
        #expect(try reading.word("northern").letters.allSatisfy(\.fontIsBold))
    }

    @Test("A paragraph Core Text drew keeps its styles", arguments: Edit.allCases)
    fileprivate func coreText(_ edit: Edit) throws {
        let before = Self.coreText()
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
        #expect(try disturbed(before, after) == 0)
    }

    /// The bold subset holds the letters of the bold words and no others, so a
    /// paragraph that opens with one cannot be set in its first run's font at
    /// all. A drag, which types nothing, is turned down for a missing letter; a
    /// retype puts the whole of it in a replacement.
    @Test("A bold opening doesn’t stop the paragraph being edited", arguments: Edit.allCases)
    fileprivate func boldOpening(_ edit: Edit) throws {
        let before = Self.coreText(opening: "Decision:")
        let after = try edit.make(before)
        let problems = try lost(Reading(before), Reading(after), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    /// The second opinion: what PDFKit says a word is set in, which owes nothing
    /// to this engine's reader.
    @Test("PDFKit agrees the styles are still there", arguments: Edit.allCases)
    fileprivate func secondOpinion(_ edit: Edit) throws {
        func look(_ word: String, _ data: Data) throws -> String {
            let document = try #require(PDFDocument(data: data))
            let found = try #require(document.findString(word, withOptions: []).first?.attributedString, "PDFKit can't find “\(word)”")
            let font = try #require(found.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            let colour = (found.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB)
            let traits = font.fontDescriptor.symbolicTraits
            return "\(traits.contains(.bold) ? "bold " : "")\(traits.contains(.italic) ? "italic " : "")\(short(font.pointSize)) red \(Int((colour?.redComponent ?? 0) * 10))"
        }
        let before = Self.coreText()
        #expect(try look("northern", before).contains("bold"))
        let red = try look("budget", before)
        #expect(red.contains("red 7") || red.contains("red 8"))
        let after = try edit.make(before)
        for word in ["committee", "northern", "budget", "year", "quarter"] {
            let was = try look(word, before), now = try look(word, after)
            #expect(was == now, "“\(word)” was \(was) and is \(now)")
        }
    }

    // MARK: Ghostscript

    /// Four justified lines and a note, out of Ghostscript 10.05's `pdfwrite`:
    /// bold, italic, red and a raised figure, every font an embedded subset of a
    /// face no Mac has. `'` shows the last line and the note.
    fileprivate static let ghostscript = Data(base64Encoded: """
    JVBERi0xLjUKJb/3ov4KMSAwIG9iago8PCAvVHlwZSAvT2JqU3RtIC9MZW5ndGggNjkyIC9GaWx0ZXIgL0ZsYXRlRGVjb2RlIC9OIDEwIC9GaXJzdCA2
    MiA+PgpzdHJlYW0KeJzNld1P2zAQwN/3V9zjpgldnDRfEqrUlhUQ69YVGIipDyb1Wos0Lokr4L/f2WnSb0Z5mCbLUuz77N3PVxcc8MBrQAPCCHxwWQgB
    BK4LIcQsgAiYG0UQA/O9EJgDLHYYMEaKPvtwfAzY52NRkA8HBoBXLzMB2OGap2oMzabV6Kh5poEBXshRAb8olNEdVtqlg1o30yLTBYUtPfbESPK2eiY7
    h1bDKffQ2OWkWUUeiELN84Q8GTddZSKyUtTPVXIpNHnA/kmXwopnTQ6aTbJSmmtBaiu5VKm0eSGsH7xud04vzj+3c548iAzwS5aokczGgDcya2WFXF50
    ZV7ozoTn4LllGieiSHI50yqnwtp8vvKFCnOpKJfze21jmwzofKWuM0nuBLC1opap3MiRnpgiutQuZ+cqJUu57wd7NMsVBOEeSeR565q2oruXiWK3s/w2
    OdTfrmmokZov47m2WGzP3DlObeVAWNsMq6a0isQ0PTTV7fDZmZDjCR3dmI5UUtPmj9jCHl4hx3tMMFHTKccRCvyNY5ygxAdMcYoZKpzhTORSjfARcyyw
    mPFEoEb9pHCOT/jyCdB0zwQ8cllEPUj5uKg7266wtMIwcG1aw1LYlanwgJWs25tvfCq2WTqnpyKTVjZOLYY9WRQEkm2zrQReajH9SSw3VkFYgQpvF0Xw
    vXgb3bvz7u3daRXuqK3S0fv5jQ7k138Xv/9uVS/DcF0RuMr4eo5eFG+8AmOzRaZFcR+ZSxJTg5wFbr4JWvwaaDH4Dd+6XQct2ARtZ+ffSFvE/gpbYwds
    1+3e2emPOuT3+1Q+zsX7eWPOJnD0M18DLvzPgVsHb300LiUVlp4dvybvwyATi0FnRlwFmT5olgX0H7+NWLSJ2L5+v5Gy2DlgpA3o1cVlAoMQFpNlEEPZ
    clL6A5y5RXUKZW5kc3RyZWFtCmVuZG9iagoxMiAwIG9iago8PCAvTGVuZ3RoIDQxMyAvRmlsdGVyIC9GbGF0ZURlY29kZSA+PgpzdHJlYW0KeJyVksuO
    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
    Hkj2UweX2p0CkczZ0upsSXwPPq7Ny6FF2QeuC+LwiDnCpM4St2+SDI97vZ4awckCOaVjkwU51G6F4Cdq4wOqy9HdDA4JVBwwn2we6BzoGgA/fOny9nxx
    NaG6tQsawQpN/R2ebhc4wQUuZ6+zb4EhE1ao1XywIoLTo8SNRxF9jxvFgwuuIBylb2+YZ1HGBpVie9LOvEpWAG+CMlhyovK49oz9ImAh3J0fwYiWU5ot
    pRoF0Bs/mlgacu7r8UoPRsSH/5j/4RqE4VS1u3CPw+kAB7R0t3bZae5P1hDB4kiJjymIcq3Pc6ULmSHOXkOmZbwuWD4oEWX02htcDYlZkKneka9UVLIk
    vA6ZxwvCBlp0uTl4uD2UeAlmQlPTHdYEA7umVCkD+p2K0FlpX8xeeUy3rdsBnaA8tXPGHmwLdR6BRZgLnj09eT4UDmHRn8zWBFEJ25IvHoMTdV5Nv7Xn
    YbP5ts3G96sLitSFQCvKJxYn90/4z0uDF746djow7PH1HgH6P1Zxlo9gbCskttzXi9m0f/SPUA1i3tyV30EydUy7vQmgvUa6mb31FKhuCYSrz5V57Kug
    ZsMH9VuLLuJAQhyuW8Xkzl0CD3I5yKnHmOA0Tl9OWZK5mYMhzhxg/F68zf3pIHUtduXZBZdQiNC/zWv+9gplbmRzdHJlYW0KZW5kb2JqCjE5IDAgb2Jq
    Cjw8IC9UeXBlIC9YUmVmIC9MZW5ndGggNTQgL0ZpbHRlciAvRmxhdGVEZWNvZGUgL0RlY29kZVBhcm1zIDw8IC9Db2x1bW5zIDQgL1ByZWRpY3RvciAx
    MiA+PiAvVyBbIDEgMiAxIF0gL1Jvb3QgMiAwIFIgL1NpemUgMjAgL0lEIFs8Y2FmOGE3NDQwZDI2YjFkYWFhYWUxOGFmNzEzMWY2ZDI+PDdhOGE4Yzcy
    ZGMzZmNjZGJmM2RhNDE5MWMxZjYxOWM3Pl0gPj4Kc3RyZWFtCnicY2IAAiZGBn4Q8YmBCchjJJr4z6zxnYmB6RlQG+McIMGZBmKpAgkWXRBLGsTyYwAA
    8E4GDwplbmRzdHJlYW0KZW5kb2JqCnN0YXJ0eHJlZgo2NjA0CiUlRU9GCg==
    """, options: .ignoreUnknownCharacters) ?? Data()

    /// CONTROL.
    @Test("Control: the Ghostscript file reads as it was set")
    func ghostscriptFixture() throws {
        let reading = try Reading(Self.ghostscript)
        #expect(try reading.paragraph().lines.count == 4)
        #expect(try reading.word("northern").letters[0].look.font == "Bracken-Oblique")
        #expect(try reading.word("agreed").letters[0].look.font == "Bracken-Bold")
        #expect(try reading.word("budget").letters[0].look.color.red > 0.7)
        #expect(!PDFFontEmbedder.availableFonts().contains { $0.familyName == "Bracken" })
    }

    @Test("A paragraph Ghostscript wrote keeps its styles", arguments: Edit.allCases)
    fileprivate func ghostscriptStyles(_ edit: Edit) throws {
        let problems = try lost(Reading(Self.ghostscript), Reading(edit.make(Self.ghostscript)), removed: edit.removed)
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("The note under a paragraph Ghostscript wrote stays put", arguments: Edit.allCases)
    fileprivate func ghostscriptNote(_ edit: Edit) throws {
        let after = try edit.make(Self.ghostscript)
        let was = try Reading(Self.ghostscript).word("foot").baseline, now = try Reading(after).word("foot").baseline
        #expect(abs(was - now) < 0.05, "the note has moved by \(short(now - was)) points")
        let area = CGRect(x: 0, y: edit == .moving ? 125 : 200, width: 400, height: 275)
        #expect(try disturbed(Self.ghostscript, after, outside: area) == 0)
    }

    @Test("A paragraph Ghostscript justified stays justified", arguments: [Edit.typingBefore, .moving])
    fileprivate func ghostscriptJustified(_ edit: Edit) throws {
        let new = try Reading(edit.make(Self.ghostscript))
        let lines = new.lines(of: new.words.filter { $0.baseline > 125 }).dropLast()
        let right: CGFloat = 340 + (edit == .moving ? Edit.drop.x : 0)
        let ends = lines.compactMap(\.last?.right)
        #expect(ends.count >= 3 && ends.allSatisfy { abs($0 - right) < 1 }, "the lines end at \(ends.map(short)), and the column at \(short(right))")
    }

    // MARK: A letter the font hasn’t got

    /// The file's subset has no “z”. The word typed needs another face; nothing
    /// else on the page does.
    @Test("One missing letter doesn’t change the font of the rest")
    func missingLetter() throws {
        let after = try retyping(Self.ghostscript, "Monday", as: "Monday, zero")
        let old = try Reading(Self.ghostscript), new = try Reading(after)
        #expect(new.words.contains { $0.text == "zero" }, "the typed word isn't there")
        let problems = lost(old, new, removed: ["Monday"])
        #expect(problems.isEmpty, summary(problems))
    }

    @Test("A missing letter typed into bold is bold")
    func missingBoldLetter() throws {
        let after = try retyping(Self.ghostscript, "agreed fully", as: "agreed zero fully")
        let new = try Reading(after)
        #expect(try new.word("zero").letters.allSatisfy(\.fontIsBold), "“zero” isn't bold")
        let problems = lost(try Reading(Self.ghostscript), new)
        #expect(problems.isEmpty, summary(problems))
    }
}

// MARK: - Marks that belong to words

/// Lines, tints and annotations that are not text but were put where they are
/// because of a word. A PDF does not say they belong together.
///
/// What an edit owes them is a judgement rather than a rule, so they are in a
/// suite of their own: the word moves, and the mark that was under it is now
/// under something else.
@Suite("Style preservation: marks on words")
struct WordMarkTests {
    fileprivate enum Mark: String, CaseIterable, CustomTestStringConvertible {
        case underline, strikethrough, tint, link, highlight
        var testDescription: String { rawValue }
    }

    @Test("A mark stays with the word it was put on", arguments: Mark.allCases, [Edit.typingBefore, .moving])
    fileprivate func marks(_ mark: Mark, _ edit: Edit) throws {
        let setting = Setting(pieces: Sheet.pieces(Piece(text: Sheet.phrase)))
        let plain = try Reading(Sheet.of(setting))
        let first = try plain.word("northern"), last = try plain.word("region")
        let box = CGRect(x: first.left, y: first.baseline - 3, width: last.right - first.left, height: 13)
        func line(_ y: CGFloat) -> String { "q 0.9 0.1 0.1 RG 1 w \(n(box.minX)) \(n(y)) m \(n(box.maxX)) \(n(y)) l S Q\n" }
        let drawn = switch mark {
        case .underline: line(first.baseline - 2)
        case .strikethrough: line(first.baseline + 3.5)
        case .tint: "q 1 0.9 0.2 rg \(n(box.minX)) \(n(box.minY)) \(n(box.width)) \(n(box.height)) re f Q\n"
        default: ""
        }
        let rect = "[\(n(box.minX)) \(n(box.minY)) \(n(box.maxX)) \(n(box.maxY))]"
        let quad = [box.minX, box.maxY, box.maxX, box.maxY, box.minX, box.minY, box.maxX, box.minY].map(n).joined(separator: " ")
        let annotation = switch mark {
        case .link: "<< /Type /Annot /Subtype /Link /Rect \(rect) /Border [0 0 0] /A << /S /URI /URI (https://example.com) >> >>"
        case .highlight: "<< /Type /Annot /Subtype /Highlight /Rect \(rect) /QuadPoints [\(quad)] /C [1 0.9 0.2] >>"
        default: ""
        }
        let before = Sheet.page(drawn + setting.operators() + Sheet.noteOperators, annotations: annotation)
        let after = try edit.make(before)
        let now = try Reading(after)
        let target = try now.word("northern").box.union(now.word("region").box)

        if annotation.isEmpty {
            // Where the mark's own colour is on the page.
            let page = try rendered(after)
            var found = CGRect.null
            forEachPixel(of: page, in: CGRect(origin: .zero, size: Sheet.size)) { index in
                let (r, g, b) = (page.pixels[index], page.pixels[index + 1], page.pixels[index + 2])
                guard r > 200, b < 80 else { return }
                _ = g
                found = found.union(CGRect(
                    x: CGFloat(index / 4 % page.width) / page.scale,
                    y: CGFloat(page.height - 1 - index / 4 / page.width) / page.scale, width: 0.25, height: 0.25
                ))
            }
            #expect(abs(found.minX - target.minX) < 1.5 && abs(found.midY - target.midY) < 8, "the mark is at \(found), and the words are at \(target)")
        } else {
            let found = try #require(PDFDocument(data: after)?.page(at: 0)?.annotations.first).bounds
            #expect(abs(found.minX - target.minX) < 3 && abs(found.midY - target.midY) < 8, "the mark is at \(found), and the words are at \(target)")
        }
    }
}
