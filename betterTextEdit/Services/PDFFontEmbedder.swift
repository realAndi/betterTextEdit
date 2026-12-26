import AppKit
import CoreGraphics
import CoreText
import Foundation

/// Puts a font the user picked into the file, so edited text has glyphs to
/// draw with.
///
/// The fonts already in a PDF are almost always *subsets*: a page that says
/// "Invoice" carries glyphs for `I n v o c e` and nothing else. Type a `z` and
/// there is no glyph to point at. Acrobat meets the same wall and answers it
/// the same way — substitute a font and say so.
///
/// Everything embedded here goes in as a composite font with Identity-H
/// encoding, which sounds like the complicated option and is the simple one:
/// the character code *is* the glyph id, so there is no encoding table to get
/// wrong, no `/Differences` to reconcile, and no 256-glyph ceiling. Latin,
/// Greek, Cyrillic, and CJK all take the same path.
enum PDFFontEmbedder {
    // MARK: - Choosing a font

    /// A font that can legally and technically be embedded.
    ///
    /// Codable so a decoration preset can name the face it was made in. What is
    /// written down is what was picked, not a face resolved afresh: a preset
    /// carried to a Mac without that font is one this cannot honour, and saying
    /// so is better than quietly setting a header in something else.
    struct Choice: Identifiable, Hashable, Codable {
        var id: String { postScriptName }
        var postScriptName: String
        var displayName: String
        var familyName: String
        var isBold: Bool
        var isItalic: Bool
        var isFixedPitch: Bool
    }

    /// The fonts offered in the picker.
    ///
    /// Two are left out. A font whose `OS/2` table forbids embedding is a
    /// licence we would be breaking on the user's behalf, and a bitmap-only
    /// face has nothing to embed that a PDF can scale.
    private static let cache = FontListCache()

    private final class FontListCache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Choice]?

        func fonts(_ build: () -> [Choice]) -> [Choice] {
            lock.lock()
            defer { lock.unlock() }
            if let stored { return stored }
            let built = build()
            stored = built
            return built
        }
    }

    /// Cached, because the scan asks every installed face for its `OS/2` table
    /// and there can be thousands of them.
    static func availableFonts() -> [Choice] {
        cache.fonts { scanFonts() }
    }

    private static func scanFonts() -> [Choice] {
        var out: [Choice] = []
        var seen = Set<String>()

        for family in NSFontManager.shared.availableFontFamilies.sorted() {
            let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
            for member in members {
                guard member.count >= 4,
                      let postScriptName = member[0] as? String,
                      let traits = member[3] as? UInt
                else { continue }
                guard seen.insert(postScriptName).inserted else { continue }

                let font = CTFontCreateWithName(postScriptName as CFString, 1000, nil)
                guard canEmbed(font) else { continue }

                let mask = NSFontTraitMask(rawValue: traits)
                out.append(Choice(
                    postScriptName: postScriptName,
                    displayName: (member[1] as? String).map { "\(family) \($0)" } ?? family,
                    familyName: family,
                    isBold: mask.contains(.boldFontMask),
                    isItalic: mask.contains(.italicFontMask),
                    isFixedPitch: mask.contains(.fixedPitchFontMask)
                ))
            }
        }
        return out
    }

    /// Picks the font on this Mac that most resembles one already in the file,
    /// so the default offered is the one that changes least.
    ///
    /// Weight and slant count for more than the family does. A Mac commonly has
    /// one member of a family and not the rest — Calibri, and no Calibri Bold —
    /// and the one it has is the wrong answer for a bold word: everybody sees a
    /// word that has gone light, and next to nobody sees one in a near relation.
    /// So the member that is really wanted is looked for everywhere it might be
    /// first, then the same shapes under another name.
    ///
    /// What comes back can still be the wrong weight, where a family is all
    /// there is to go on. `Emphasis` says what has to be done about it.
    static func closestMatch(to font: PDFFontInfo, among choices: [Choice]) -> Choice? {
        let base = PDFFontMetrics.systemName(for: font.baseFont).replacingOccurrences(of: ",", with: "-")
        if let exact = choices.first(where: { $0.postScriptName == base }) { return exact }
        if let exact = PDFBorrowedFonts.face(named: base) { return exact }

        // The family name a subset tag was hiding, minus its style suffix, and
        // the families drawn to the same measurements.
        let family = plain(String(base.split(separator: "-").first ?? ""))
        let families = [family] + (twins.first { $0.contains(family) } ?? []).filter { $0 != family }
        for name in families where !name.isEmpty {
            if let match = member(of: name, bold: font.isBold, italic: font.isItalic, among: choices) { return match }
        }
        let own = choices.filter { plain($0.familyName) == family }
        if let match = own.first(where: { !$0.isBold && !$0.isItalic }) ?? own.first { return match }

        // Nothing of the same name: fall back on what the descriptor says the
        // font *is*.
        let fallback = font.looksFixed ? "menlo" : (font.looksSerif ? "timesnewroman" : "helvetica")
        return member(of: fallback, bold: font.isBold, italic: font.isItalic, among: choices)
            ?? choices.first { plain($0.familyName) == fallback }
    }

    /// The member of a family with this weight and this slant, installed or in
    /// an application that brought its own.
    static func member(of family: String, bold: Bool, italic: Bool, among choices: [Choice]) -> Choice? {
        let family = plain(family)
        return choices.first { plain($0.familyName) == family && $0.isBold == bold && $0.isItalic == italic }
            ?? PDFBorrowedFonts.face(inFamily: family, bold: bold, italic: italic)
    }

    /// A family's name without what different programs put round it:
    /// `TimesNewRomanPSMT`, `Times New Roman` and `TimesNewRomanPS` are one.
    static func plain(_ family: String) -> String {
        var out = family.replacingOccurrences(of: " ", with: "").lowercased()
        for suffix in ["psmt", "mt", "ps"] where out.hasSuffix(suffix) && out.count > suffix.count + 3 {
            out.removeLast(suffix.count)
            break
        }
        return out
    }

    /// Families drawn to each other's widths, so that one stands in for another
    /// without moving a letter.
    private static let twins: [[String]] = [
        ["calibri", "carlito"],
        ["cambria", "caladea"],
        ["arial", "liberationsans", "arimo", "helvetica", "nimbussanl", "nimbussans", "texgyreheros"],
        ["timesnewroman", "liberationserif", "tinos", "times", "nimbusromno9l", "nimbusroman", "texgyretermes"],
        ["couriernew", "liberationmono", "cousine", "courier", "nimbusmonl", "texgyrecursor"],
    ]

    /// What a face has to have done to it to pass for the bold or the italic it
    /// is standing in for, when the family has no such member to be found.
    ///
    /// Thickened by outlining each letter in its own colour, and slanted by the
    /// matrix, which is how word processors have always filled the same gap.
    struct Emphasis: Equatable {
        var isThickened = false
        var isSlanted = false

        static let none = Emphasis()

        /// How wide the outline is, and how far the top of a letter leans, as
        /// fractions of the size.
        static let weight: CGFloat = 0.03
        static let slant: CGFloat = 0.21

        init(isThickened: Bool = false, isSlanted: Bool = false) {
            self.isThickened = isThickened
            self.isSlanted = isSlanted
        }

        init(for font: PDFFontInfo, in choice: Choice) {
            // The very face it is standing in for is right as it is, whatever
            // the file says about it.
            let own = PDFFontMetrics.systemName(for: font.baseFont).replacingOccurrences(of: ",", with: "-")
            guard own != choice.postScriptName else { return }
            isThickened = font.isBold && !choice.isBold
            isSlanted = font.isItalic && !choice.isItalic
        }
    }

    // MARK: - Encoding text

    struct Encoded {
        /// Two bytes per glyph, which is what Identity-H expects.
        var bytes: Data
        var glyphs: [CGGlyph]
        /// Total advance in thousandths of the font size.
        var width: CGFloat
        /// Every glyph paired with the text it stands for, for `/ToUnicode`.
        var mapping: [CGGlyph: String]
    }

    /// Turns text into glyphs. Nil when the font has no glyph for some
    /// character, which is a thing to tell the user rather than draw a box for.
    static func encode(_ text: String, in font: CTFont) -> Encoded? {
        guard !text.isEmpty else {
            return Encoded(bytes: Data(), glyphs: [], width: 0, mapping: [:])
        }

        var bytes = Data()
        var glyphs: [CGGlyph] = []
        var mapping: [CGGlyph: String] = [:]
        var width: CGFloat = 0

        // Per character cluster, so a combining pair or an emoji keeps its
        // glyphs together and maps back to the right text.
        for character in text {
            var units = Array(String(character).utf16)
            var found = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, &units, &found, units.count) else { return nil }

            let real = found.filter { $0 != 0 }
            guard !real.isEmpty else { return nil }

            for glyph in real {
                bytes.append(UInt8(truncatingIfNeeded: glyph >> 8))
                bytes.append(UInt8(truncatingIfNeeded: glyph))
                glyphs.append(glyph)
            }
            mapping[real[0]] = String(character)
            for extra in real.dropFirst() { mapping[extra] = "" }

            var measured = real
            width += CTFontGetAdvancesForGlyphs(font, .horizontal, &measured, nil, measured.count)
        }

        return Encoded(bytes: bytes, glyphs: glyphs, width: width, mapping: mapping)
    }

    // MARK: - Building the font objects

    /// Writes a font into the document and hands back the reference to put in
    /// `/Resources /Font`.
    ///
    /// What goes in is a subset: the glyphs in `usedGlyphs`, the ones they
    /// are built from, and empty slots for the rest, so the glyph ids the
    /// text strings and `/W` already name stay true. The name is tagged
    /// `ABCDEF+Helvetica` the way Acrobat tags its own subsets, which is how
    /// a reader tells a subset from a full font and keeps two subsets of one
    /// face apart. A program the subsetter will not vouch for is embedded
    /// whole and left untagged — a bigger file rather than a broken one.
    static func embed(
        postScriptName: String,
        usedGlyphs: [CGGlyph: String],
        into writer: inout PDFIncrementalWriter
    ) -> PDFValue? {
        let font = CTFontCreateWithName(postScriptName as CFString, 1000, nil)
        guard let full = sfnt(for: font) else { return nil }

        let baseName = (CTFontCopyPostScriptName(font) as String?) ?? postScriptName
        let subset = PDFFontSubsetter.subset(full.data, name: baseName, glyphs: Set(usedGlyphs.keys))
        let program = Program(data: subset?.data ?? full.data, isCFF: full.isCFF)
        let name = subset.map { "\($0.tag)+\(baseName)" } ?? baseName

        let descriptorRef = writer.add(.dictionary(descriptor(
            for: font,
            name: name,
            program: program,
            into: &writer
        )))

        let descendant: [String: PDFValue] = [
            "Type": .name("Font"),
            "Subtype": .name(program.isCFF ? "CIDFontType0" : "CIDFontType2"),
            "BaseFont": .name(name),
            "CIDSystemInfo": .dictionary([
                "Registry": .string(Data("Adobe".utf8)),
                "Ordering": .string(Data("Identity".utf8)),
                "Supplement": .integer(0),
            ]),
            "FontDescriptor": descriptorRef,
            "DW": .integer(1000),
            "W": .array(widthArray(for: font, glyphs: usedGlyphs.keys.sorted())),
            // With Identity-H the code is the glyph id, and this says so.
            "CIDToGIDMap": .name("Identity"),
        ]

        let toUnicode = writer.add(.stream(PDFObjectWriter.stream(unicodeCMap(usedGlyphs))))

        return writer.add(.dictionary([
            "Type": .name("Font"),
            "Subtype": .name("Type0"),
            "BaseFont": .name(name),
            "Encoding": .name("Identity-H"),
            "DescendantFonts": .array([writer.add(.dictionary(descendant))]),
            "ToUnicode": toUnicode,
        ]))
    }

    private static func descriptor(
        for font: CTFont,
        name: String,
        program: Program,
        into writer: inout PDFIncrementalWriter
    ) -> [String: PDFValue] {
        let box = CTFontGetBoundingBox(font)
        let symbolic = CTFontGetSymbolicTraits(font)

        var flags = 32 // non-symbolic: the character set is the standard one
        if symbolic.contains(.traitMonoSpace) { flags |= 1 }
        if CTFontGetSlantAngle(font) != 0 { flags |= 64 }
        if symbolic.contains(.traitBold) { flags |= 1 << 18 }

        let file = writer.add(.stream(PDFObjectWriter.stream(
            program.data,
            extra: program.isCFF
                ? ["Subtype": .name("OpenType")]
                : ["Length1": .integer(program.data.count)]
        )))

        return [
            "Type": .name("FontDescriptor"),
            "FontName": .name(name),
            "Flags": .integer(flags),
            "FontBBox": .array([box.minX, box.minY, box.maxX, box.maxY].map { .integer(Int($0)) }),
            "ItalicAngle": .integer(Int(-CTFontGetSlantAngle(font))),
            "Ascent": .integer(Int(CTFontGetAscent(font))),
            "Descent": .integer(Int(-CTFontGetDescent(font))),
            "CapHeight": .integer(Int(CTFontGetCapHeight(font))),
            // There is no API for stem width, and every tool in this position
            // estimates it from the weight. Nothing reads it but a substituting
            // renderer, which by definition is not showing this font anyway.
            "StemV": .integer(symbolic.contains(.traitBold) ? 160 : 80),
            program.isCFF ? "FontFile3" : "FontFile2": file,
        ]
    }

    /// `/W` in its compact form: a starting CID followed by the widths that run
    /// on from it.
    private static func widthArray(for font: CTFont, glyphs: [CGGlyph]) -> [PDFValue] {
        guard !glyphs.isEmpty else { return [] }

        var out: [PDFValue] = []
        var run: [PDFValue] = []
        var start = glyphs[0]
        var previous: CGGlyph?

        func flush() {
            guard !run.isEmpty else { return }
            out.append(.integer(Int(start)))
            out.append(.array(run))
            run.removeAll()
        }

        for glyph in glyphs {
            if let previous, glyph != previous + 1 {
                flush()
                start = glyph
            }
            var single = [glyph]
            let width = CTFontGetAdvancesForGlyphs(font, .horizontal, &single, nil, 1)
            run.append(.integer(Int(width.rounded())))
            previous = glyph
        }
        flush()
        return out
    }

    /// The `/ToUnicode` CMap, which is what keeps edited text selectable,
    /// searchable, and copyable rather than a picture of words.
    private static func unicodeCMap(_ mapping: [CGGlyph: String]) -> Data {
        var body = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <0000> <FFFF>
        endcodespacerange

        """

        let entries = mapping
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }

        // A CMap may not declare more than a hundred at a time.
        for chunk in stride(from: 0, to: entries.count, by: 100).map({
            Array(entries[$0 ..< min($0 + 100, entries.count)])
        }) {
            body += "\(chunk.count) beginbfchar\n"
            for (glyph, text) in chunk {
                let units = Array(text.utf16).map { String(format: "%04X", $0) }.joined()
                body += String(format: "<%04X> <%@>\n", glyph, units)
            }
            body += "endbfchar\n"
        }

        body += """
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
        return Data(body.utf8)
    }

    // MARK: - The font program

    struct Program {
        var data: Data
        var isCFF: Bool
    }

    /// Whether a font may be embedded, and can be.
    ///
    /// Deliberately cheap: it reads one table and lists the rest, rather than
    /// assembling the font, because it runs once per installed face.
    static func canEmbed(_ font: CTFont) -> Bool {
        // No OS/2 table means no stated restriction. The base-14 faces are in
        // that position and are embeddable by definition.
        if let os2 = table(0x4F532F32, in: font), os2.count >= 10 {
            let fsType = UInt16(os2[8]) << 8 | UInt16(os2[9])
            // Bit 1 forbids embedding outright; bit 9 permits only a bitmap,
            // which is not something a PDF can scale.
            guard fsType & 0x0002 == 0, fsType & 0x0200 == 0 else { return false }
        }
        return outlineFormat(of: font) != nil
    }

    /// Which kind of outlines a face carries, or nil if it has none to embed.
    private static func outlineFormat(of font: CTFont) -> Bool? {
        guard let tags = CTFontCopyAvailableTables(font, []) else { return nil }
        var isCFF: Bool?
        for index in 0 ..< CFArrayGetCount(tags) {
            let raw = unsafeBitCast(CFArrayGetValueAtIndex(tags, index), to: UInt.self)
            switch UInt32(CTFontTableTag(truncatingIfNeeded: raw)) {
            case 0x676C7966: return false // 'glyf' — TrueType outlines
            case 0x43464620: isCFF = true // 'CFF ' — PostScript outlines
            default: break
            }
        }
        return isCFF
    }

    private static func table(_ tag: CTFontTableTag, in font: CTFont) -> Data? {
        CTFontCopyTable(font, tag, []) as Data?
    }

    /// Reassembles a complete font file from the tables Core Text will hand over.
    ///
    /// The font's own file is not usable directly: system fonts live in `.ttc`
    /// collections holding several faces, and a PDF wants one. Rebuilding the
    /// `sfnt` from its tables gets exactly the face asked for, and works the
    /// same whether it came from a collection or a plain file.
    static func sfnt(for font: CTFont) -> Program? {
        guard let tags = CTFontCopyAvailableTables(font, []) else { return nil }
        let count = CFArrayGetCount(tags)
        guard count > 0 else { return nil }

        var tables: [(tag: UInt32, data: Data)] = []
        for index in 0 ..< count {
            // The array holds the tags themselves in the pointer slots rather
            // than boxed numbers.
            let raw = unsafeBitCast(CFArrayGetValueAtIndex(tags, index), to: UInt.self)
            let tag = CTFontTableTag(truncatingIfNeeded: raw)
            guard let data = table(tag, in: font) else { continue }
            tables.append((UInt32(tag), data))
        }

        let hasGlyf = tables.contains { $0.tag == PDFFontSubsetter.Tag.glyf }
        let hasCFF = tables.contains { $0.tag == PDFFontSubsetter.Tag.cff }
        guard hasGlyf || hasCFF else { return nil }

        // Assembled by the subsetter's writer, so the full program and the
        // subset are padded and checksummed by the same code.
        let isCFF = hasCFF && !hasGlyf
        return Program(data: PDFFontSubsetter.assemble(tables, isCFF: isCFF), isCFF: isCFF)
    }
}

// MARK: - Fonts other applications brought with them

/// Faces that are on this Mac inside an application rather than installed.
///
/// Office and LibreOffice carry their own copies of the fonts documents are
/// most often set in, and don't install them. A document set in Calibri was
/// very likely written in Word, on a Mac that has Word, and so has the whole of
/// Calibri — one folder away from anywhere a font picker looks.
///
/// Only asked for by name, for a face a document already uses. They are made
/// available to this process and nothing else, they aren't offered in the
/// picker, and one that forbids embedding is refused like any other.
enum PDFBorrowedFonts {
    private static let folders = [
        "/Applications/Microsoft Word.app/Contents/Resources/DFonts",
        "/Applications/Microsoft Excel.app/Contents/Resources/DFonts",
        "/Applications/Microsoft PowerPoint.app/Contents/Resources/DFonts",
        "/Applications/LibreOffice.app/Contents/Resources/fonts/truetype",
    ]

    private struct Entry {
        var url: URL
        var choice: PDFFontEmbedder.Choice
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var index: [Entry]?
    private nonisolated(unsafe) static var answers: [String: PDFFontEmbedder.Choice?] = [:]

    static func face(named postScriptName: String) -> PDFFontEmbedder.Choice? {
        find("=" + postScriptName) { $0.postScriptName == postScriptName }
    }

    static func face(inFamily family: String, bold: Bool, italic: Bool) -> PDFFontEmbedder.Choice? {
        find("\(family) \(bold) \(italic)") {
            PDFFontEmbedder.plain($0.familyName) == family && $0.isBold == bold && $0.isItalic == italic
        }
    }

    private static func find(
        _ key: String, _ isWanted: (PDFFontEmbedder.Choice) -> Bool
    ) -> PDFFontEmbedder.Choice? {
        lock.lock()
        defer { lock.unlock() }
        if let known = answers[key] { return known }
        let entries = index ?? scan()
        index = entries

        var found: PDFFontEmbedder.Choice?
        for entry in entries where isWanted(entry.choice) {
            // Already registered is as good as registered: what matters is that
            // the name now leads to the face.
            CTFontManagerRegisterFontsForURL(entry.url as CFURL, .process, nil)
            let font = CTFontCreateWithName(entry.choice.postScriptName as CFString, 1000, nil)
            guard CTFontCopyPostScriptName(font) as String == entry.choice.postScriptName,
                  PDFFontEmbedder.canEmbed(font)
            else { continue }
            found = entry.choice
            break
        }
        answers[key] = found
        return found
    }

    private static func scan() -> [Entry] {
        var out: [Entry] = []
        var seen = Set<String>()
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for file in files.sorted() where ["ttf", "otf", "ttc"].contains((file as NSString).pathExtension.lowercased()) {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(file)
                let faces = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
                for face in faces {
                    guard let name = CTFontDescriptorCopyAttribute(face, kCTFontNameAttribute) as? String,
                          let family = CTFontDescriptorCopyAttribute(face, kCTFontFamilyNameAttribute) as? String,
                          seen.insert(name).inserted
                    else { continue }
                    let traits = CTFontDescriptorCopyAttribute(face, kCTFontTraitsAttribute) as? [CFString: Any]
                    let symbolic = CTFontSymbolicTraits(rawValue: (traits?[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0)
                    let style = CTFontDescriptorCopyAttribute(face, kCTFontStyleNameAttribute) as? String
                    out.append(Entry(url: url, choice: .init(
                        postScriptName: name, displayName: style.map { "\(family) \($0)" } ?? family, familyName: family,
                        isBold: symbolic.contains(.traitBold), isItalic: symbolic.contains(.traitItalic),
                        isFixedPitch: symbolic.contains(.traitMonoSpace)
                    )))
                }
            }
        }
        return out
    }
}
