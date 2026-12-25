import CoreGraphics
import CoreText
import Foundation
import Testing

/// Subsetting the fonts the editor embeds.
///
/// A substituted font used to go into the file whole — 0.4 MB for Helvetica,
/// 7 MB for Hiragino Sans — on every save that used it, untagged, so Acrobat's
/// font panel called it a full font while `/W` covered thirty glyphs. These
/// tests hold the subsetter to three things at once: the file gets small, the
/// glyphs that are used draw exactly as before, and the glyph ids never move,
/// because the text strings already in the file are made of them.
@Suite("Font subsetting")
struct FontSubsetTests {
    // MARK: - Faces to test with

    /// A face with TrueType outlines, taken from the ones every Mac ships.
    private static var trueTypeFace: (name: String, font: CTFont, program: Data)? {
        face(among: ["Helvetica", "Times-Roman", "ArialMT", "Georgia"], cff: false)
    }

    /// Faces with CFF outlines: one plain, one CID-keyed, because the two lay
    /// their dictionaries out differently and the subsetter walks both.
    private static var cffFaces: [(name: String, font: CTFont, program: Data)] {
        [
            face(among: ["STIXGeneral-Regular", "KohinoorDevanagari-Regular", "SignPainter-HouseScript"], cff: true),
            face(among: ["HiraginoSans-W3", "AppleSDGothicNeo-Regular"], cff: true),
        ].compactMap { $0 }
    }

    private static func face(among names: [String], cff: Bool) -> (name: String, font: CTFont, program: Data)? {
        for name in names {
            let font = CTFontCreateWithName(name as CFString, 1000, nil)
            // Core Text substitutes silently when a name is not installed, so
            // the answer has to be checked against the question.
            guard (CTFontCopyPostScriptName(font) as String) == name,
                  let program = PDFFontEmbedder.sfnt(for: font), program.isCFF == cff
            else { continue }
            return (name, font, program.data)
        }
        return nil
    }

    /// The glyph ids a string is set with, minus the notdef for anything the
    /// face cannot say.
    private static func glyphs(_ text: String, in font: CTFont) -> Set<CGGlyph> {
        Set(PDFFontEmbedder.encode(text, in: font)?.glyphs ?? []).subtracting([0])
    }

    /// Ten distinct letters, none of them accented, so the count of glyphs
    /// asked for is the count that goes in.
    private static let tenLetters = "Zephyrquick"

    private static func loaded(_ data: Data) -> CTFont? {
        guard let provider = CGDataProvider(data: data as CFData), let graphics = CGFont(provider)
        else { return nil }
        return CTFontCreateWithGraphicsFont(graphics, 1000, nil, nil)
    }

    /// A glyph's outline as the shapes it fills, for comparing two fonts'
    /// versions of one glyph.
    ///
    /// Contours of a single point are left out. Older Apple faces carry them
    /// as anchor points for accent placement, they paint nothing, and Core
    /// Text happens to hide them only when the font's private `meta` table
    /// is present — which a subset, keeping only what a PDF needs, does not
    /// carry. What is compared is what would be inked.
    private static func filledOutline(of glyph: CGGlyph, in font: CTFont) -> [String] {
        guard let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return [] }
        var subpaths: [[String]] = []
        var current: [String] = []
        func flush() {
            if current.count > 1 { subpaths.append(current) }
            current = []
        }
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                flush()
                current = ["M\(points[0])"]
            case .addLineToPoint: current.append("L\(points[0])")
            case .addQuadCurveToPoint: current.append("Q\(points[0])\(points[1])")
            case .addCurveToPoint: current.append("C\(points[0])\(points[1])\(points[2])")
            case .closeSubpath: current.append("Z")
            @unknown default: current.append("?")
            }
        }
        flush()
        return subpaths.flatMap { $0 }
    }

    // MARK: - Size

    @Test("Ten glyphs of a TrueType face embed at under a quarter of the full program")
    func trueTypeSubsetIsSmall() throws {
        let face = try #require(Self.trueTypeFace, "no TrueType face to test with")
        let used = Self.glyphs(Self.tenLetters, in: face.font)
        #expect(used.count == 10)

        let subset = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used))
        #expect(
            subset.data.count * 4 < face.program.count,
            "\(face.name): \(face.program.count) bytes became \(subset.data.count), not under a quarter"
        )
    }

    @Test("A CFF face is hollowed to under a quarter, plain and CID-keyed alike")
    func cffSubsetIsSmall() throws {
        let faces = Self.cffFaces
        guard !faces.isEmpty else { return }
        for face in faces {
            let used = Self.glyphs(Self.tenLetters, in: face.font)
            let subset = try #require(
                PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used),
                "\(face.name) was refused"
            )
            #expect(
                subset.data.count * 4 < face.program.count,
                "\(face.name): \(face.program.count) bytes became \(subset.data.count)"
            )
        }
    }

    // MARK: - Validity

    @Test("The subset parses as a font and keeps the glyph count")
    func subsetParses() throws {
        let face = try #require(Self.trueTypeFace)
        let subset = try #require(PDFFontSubsetter.subset(
            face.program, name: face.name, glyphs: Self.glyphs(Self.tenLetters, in: face.font)
        ))

        let provider = try #require(CGDataProvider(data: subset.data as CFData))
        let graphics = try #require(CGFont(provider), "CoreGraphics would not load the subset")
        #expect(graphics.numberOfGlyphs == Int(CTFontGetGlyphCount(face.font)), "the glyph count changed")
        #expect(
            CTFontManagerCreateFontDescriptorFromData(subset.data as CFData) != nil,
            "Core Text would not make a descriptor from the subset"
        )
    }

    @Test("Used glyphs keep their outlines and an unused one is empty")
    func usedGlyphsKeepOutlines() throws {
        let face = try #require(Self.trueTypeFace)
        let used = Self.glyphs(Self.tenLetters, in: face.font)
        let subset = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used))
        let loaded = try #require(Self.loaded(subset.data))

        for glyph in used.sorted() {
            let before = Self.filledOutline(of: glyph, in: face.font)
            let after = Self.filledOutline(of: glyph, in: loaded)
            #expect(!after.isEmpty, "glyph \(glyph) came out empty")
            #expect(before == after, "glyph \(glyph) draws differently in the subset")
        }

        let unused = try #require(Self.glyphs("W", in: face.font).first)
        #expect(!used.contains(unused))
        #expect(!Self.filledOutline(of: unused, in: face.font).isEmpty, "W is empty in the original")
        #expect(Self.filledOutline(of: unused, in: loaded).isEmpty, "an unused glyph kept its outline")
    }

    @Test("A composite glyph keeps its components")
    func compositeKeepsComponents() throws {
        let face = try #require(Self.trueTypeFace)
        // Whichever accented letter this face builds from pieces.
        var composite: (glyph: CGGlyph, components: [CGGlyph])?
        for letter in ["é", "ü", "ö", "à", "ñ"] {
            guard let glyph = Self.glyphs(letter, in: face.font).first else { continue }
            let components = PDFFontSubsetter.componentGlyphs(of: glyph, in: face.program)
            if !components.isEmpty {
                composite = (glyph, components)
                break
            }
        }
        let (glyph, components) = try #require(composite, "\(face.name) has no composite accented letter")

        // Ask for the composite alone: its parts must come along uninvited.
        let subset = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: [glyph]))
        let loaded = try #require(Self.loaded(subset.data))

        #expect(
            Self.filledOutline(of: glyph, in: loaded) == Self.filledOutline(of: glyph, in: face.font),
            "the composite draws differently — a component is missing"
        )
        for component in components {
            #expect(!Self.filledOutline(of: component, in: loaded).isEmpty, "component \(component) was emptied")
        }
    }

    @Test("The checksums verify")
    func checksumsVerify() throws {
        let face = try #require(Self.trueTypeFace)
        let subset = try #require(PDFFontSubsetter.subset(
            face.program, name: face.name, glyphs: Self.glyphs(Self.tenLetters, in: face.font)
        ))
        let bytes = [UInt8](subset.data)

        // With `head.checkSumAdjustment` in place the whole file sums to the
        // magic constant; that is what the field is for.
        #expect(PDFFontSubsetter.checksum(bytes) == 0xB1B0_AFBA, "the file does not sum to 0xB1B0AFBA")
        #expect(bytes.count % 4 == 0, "the file is not a whole number of words")

        // And each directory entry says what its table sums to, `head` taken
        // with the adjustment zeroed.
        func word(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }
        let count = Int(bytes[4]) << 8 | Int(bytes[5])
        #expect(count >= 6 && count <= 9, "a TrueType subset carries six to nine tables, not \(count)")
        for index in 0 ..< count {
            let entry = 12 + 16 * index
            let tag = word(entry), expected = word(entry + 4)
            let offset = Int(word(entry + 8)), length = Int(word(entry + 12))
            try #require(offset + length <= bytes.count, "table \(index) runs past the end")
            #expect(offset % 4 == 0, "table \(index) is not word-aligned")
            var table = Array(bytes[offset ..< offset + length])
            if tag == PDFFontSubsetter.Tag.head { table.replaceSubrange(8 ..< 12, with: [0, 0, 0, 0]) }
            #expect(PDFFontSubsetter.checksum(table) == expected, "table \(index)'s checksum is wrong")
        }
    }

    @Test("CFF glyphs in use draw as before and the rest are empty")
    func cffGlyphsSurvive() throws {
        let faces = Self.cffFaces
        guard !faces.isEmpty else { return }
        for face in faces {
            let used = Self.glyphs(Self.tenLetters, in: face.font)
            let subset = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used))
            let loaded = try #require(Self.loaded(subset.data), "\(face.name): CoreGraphics would not load the subset")
            #expect(CTFontGetGlyphCount(loaded) == CTFontGetGlyphCount(face.font), "\(face.name): glyph count changed")

            for glyph in used.sorted() {
                #expect(
                    Self.filledOutline(of: glyph, in: loaded) == Self.filledOutline(of: glyph, in: face.font),
                    "\(face.name): glyph \(glyph) draws differently"
                )
            }
            if let unused = Self.glyphs("W", in: face.font).first, !used.contains(unused) {
                #expect(Self.filledOutline(of: unused, in: loaded).isEmpty, "\(face.name): an unused glyph kept its outline")
            }
        }
    }

    // MARK: - The tag

    @Test("The tag is six capitals, the same for the same input and different for a different glyph set")
    func tagIsDeterministic() {
        let one = PDFFontSubsetter.tag(for: "Helvetica", glyphs: [3, 36, 72])
        #expect(one.count == 6)
        #expect(one.allSatisfy { $0.isUppercase && $0.isASCII && $0.isLetter })
        #expect(one == PDFFontSubsetter.tag(for: "Helvetica", glyphs: [72, 3, 36]), "order of the glyph set leaked in")
        #expect(one != PDFFontSubsetter.tag(for: "Helvetica", glyphs: [3, 36, 73]))
        #expect(one != PDFFontSubsetter.tag(for: "Helvetica-Bold", glyphs: [3, 36, 72]))
    }

    @Test("The same input subsets to the same bytes")
    func subsetIsDeterministic() throws {
        let face = try #require(Self.trueTypeFace)
        let used = Self.glyphs(Self.tenLetters, in: face.font)
        let first = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used))
        let second = try #require(PDFFontSubsetter.subset(face.program, name: face.name, glyphs: used))
        #expect(first.data == second.data)
        #expect(first.tag == second.tag)
    }

    // MARK: - Refusals

    @Test("A program that is not a font, or is cut short, is refused rather than mangled")
    func damagedProgramsAreRefused() throws {
        let face = try #require(Self.trueTypeFace)
        let used = Self.glyphs(Self.tenLetters, in: face.font)

        #expect(PDFFontSubsetter.subset(Data("not a font at all".utf8), name: "X", glyphs: used) == nil)
        #expect(PDFFontSubsetter.subset(Data(), name: "X", glyphs: used) == nil)
        // The directory promises tables the bytes do not hold.
        #expect(PDFFontSubsetter.subset(face.program.prefix(2000), name: face.name, glyphs: used) == nil)
    }

    // MARK: - In the file

    /// A page with a paragraph to retype, as the substitution tests use.
    private struct Fixture {
        let page: PageUnderTest
        let block: PDFTextBlock

        init?() {
            guard let subject = Corpus.editable.first(where: { $0.name == "report" }) ?? Corpus.editable.first,
                  !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0),
                  let block = page.blocks.first(where: { $0.lines.count > 1 })
            else { return nil }
            self.page = page
            self.block = block
        }
    }

    /// The font objects a save wrote: the Type0 font, its descendant, the
    /// descriptor, and the embedded program.
    private struct WrittenFont {
        var type0Name: String
        var descendantName: String
        var descriptorName: String
        var program: Data
        var declaredLength1: Int?
        var isCFF: Bool
    }

    private static func name(_ value: PDFValue) -> String? {
        if case let .name(name) = value { return name }
        return nil
    }

    private static func writtenFonts(in data: Data) throws -> [WrittenFont] {
        let file = try PDFFile(data: data)
        var out: [WrittenFont] = []
        for number in 1 ... max(1, file.maximumObjectNumber) {
            guard case let .dictionary(font) = file.object(number),
                  font["Subtype"].flatMap(name) == "Type0",
                  let type0Name = font["BaseFont"].flatMap(name),
                  case let .array(descendants) = file.resolve(font["DescendantFonts"]),
                  case let .dictionary(descendant) = file.resolve(descendants.first),
                  let descendantName = descendant["BaseFont"].flatMap(name),
                  case let .dictionary(descriptor) = file.resolve(descendant["FontDescriptor"]),
                  let descriptorName = descriptor["FontName"].flatMap(name)
            else { continue }
            let isCFF = descriptor["FontFile3"] != nil
            guard case let .stream(stream) = file.resolve(descriptor[isCFF ? "FontFile3" : "FontFile2"]),
                  let program = file.decode(stream)
            else { continue }
            out.append(WrittenFont(
                type0Name: type0Name, descendantName: descendantName, descriptorName: descriptorName,
                program: program, declaredLength1: stream.dictionary["Length1"]?.intValue, isCFF: isCFF
            ))
        }
        return out
    }

    @Test("The font dictionaries carry the tag and the program they point at is the subset")
    func fontDictionariesCarryTheTag() throws {
        let face = try #require(PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
            ?? PDFFontEmbedder.availableFonts().first)
        guard let fixture = Fixture() else { return }

        let typed = "Zephyr quickjab vex"
        let edited = try #require(try fixture.page.applying(typed, to: fixture.block, font: face))
        let fonts = try Self.writtenFonts(in: edited)
        let written = try #require(fonts.first { $0.type0Name.hasSuffix("+" + face.postScriptName) },
                                   "no tagged Type0 font for \(face.postScriptName) in the file: \(fonts.map(\.type0Name))")

        // One tag, on all three names.
        let tag = String(written.type0Name.prefix(6))
        #expect(tag.count == 6 && tag.allSatisfy { $0.isUppercase && $0.isASCII && $0.isLetter }, "bad tag in \(written.type0Name)")
        #expect(written.type0Name == "\(tag)+\(face.postScriptName)")
        #expect(written.descendantName == written.type0Name, "the CIDFont's /BaseFont differs from the Type0's")
        #expect(written.descriptorName == written.type0Name, "the descriptor's /FontName differs from the Type0's")

        // The stream holds the subset, and says how long it is.
        let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
        let full = try #require(PDFFontEmbedder.sfnt(for: font))
        #expect(written.program.count * 4 < full.data.count,
                "\(written.program.count) bytes embedded of a \(full.data.count) byte face")
        if !written.isCFF {
            #expect(written.declaredLength1 == written.program.count, "/Length1 does not match the program")
        }
        #expect(PDFFontSubsetter.SFNT(data: written.program) != nil, "the embedded program does not parse")

        // And the page still says, and shows, what was typed.
        let after = try #require(PageUnderTest(data: edited, page: 0))
        #expect(after.blocks.map(\.text).joined(separator: " ").contains(typed))
        let rendered = try #require(RenderedPage(data: edited, page: 0))
        #expect(rendered.ink(in: fixture.block.bounds) > 0, "the retyped paragraph left no ink")
    }

    @Test("A substituted paragraph costs kilobytes, not the whole face")
    func substitutionCostsKilobytes() throws {
        let face = try #require(PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
            ?? PDFFontEmbedder.availableFonts().first)
        guard let fixture = Fixture() else { return }

        let edited = try #require(try fixture.page.applying("Zephyr quickjab vex", to: fixture.block, font: face))
        let grew = edited.count - fixture.page.data.count
        // Helvetica went in at 205 KB compressed before this; a subset of
        // nineteen glyphs compresses to a few.
        #expect(grew < 60_000, "the file grew by \(grew) bytes for one paragraph in \(face.displayName)")
    }

    @Test("A CFF face substituted into a page is tagged, subset, and still draws")
    func cffSubstitutionReachesTheFile() throws {
        let available = PDFFontEmbedder.availableFonts()
        let candidates = ["STIXGeneral-Regular", "HiraginoSans-W3", "KohinoorDevanagari-Regular", "SignPainter-HouseScript", "AppleSDGothicNeo-Regular"]
        guard let face = candidates.lazy.compactMap({ name in available.first { $0.postScriptName == name } }).first,
              let fixture = Fixture()
        else { return }

        let typed = "Zephyr quickjab vex"
        let edited = try #require(try fixture.page.applying(typed, to: fixture.block, font: face))
        let written = try #require(try Self.writtenFonts(in: edited).first { $0.type0Name.hasSuffix("+" + face.postScriptName) })
        #expect(written.isCFF)
        #expect(written.descriptorName == written.type0Name)

        let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
        let full = try #require(PDFFontEmbedder.sfnt(for: font))
        #expect(written.program.count * 4 < full.data.count,
                "\(written.program.count) bytes embedded of a \(full.data.count) byte face")
        #expect(Self.loaded(written.program) != nil, "CoreGraphics would not load the embedded CFF")

        let after = try #require(PageUnderTest(data: edited, page: 0))
        #expect(after.blocks.map(\.text).joined(separator: " ").contains(typed))
        let rendered = try #require(RenderedPage(data: edited, page: 0))
        #expect(rendered.ink(in: fixture.block.bounds) > 0, "the retyped paragraph left no ink")
    }
}
