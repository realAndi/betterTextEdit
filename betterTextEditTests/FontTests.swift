import CoreGraphics
import Foundation
import Testing

/// Substituting a font, which until now was the one path through the rewriter
/// that no test went down.
///
/// Every other test passes `font: nil`, which takes the branch that reuses the
/// font already in the file — so `register`, `installFonts` and `addFonts` were
/// never executed by the suite at all. They are the only part of a save that
/// writes into the document's *structure* rather than into a content stream,
/// and getting them wrong produces a file that opens, renders, and says the
/// wrong thing.
@Suite("Fonts")
struct FontTests {
    /// Two faces from different families, so a mix-up between them is visible
    /// rather than a matter of a few hundredths of an em.
    private static var pair: (PDFFontEmbedder.Choice, PDFFontEmbedder.Choice)? {
        let available = PDFFontEmbedder.availableFonts()
        guard let first = available.first(where: { $0.postScriptName == "Helvetica" })
            ?? available.first,
            let second = available.first(where: { $0.familyName != first.familyName })
        else { return nil }
        return (first, second)
    }

    /// A page with two paragraphs that can each be rewritten.
    private struct Fixture {
        let page: PageUnderTest
        let blocks: [PDFTextBlock]

        init?(_ subject: CorpusFile) {
            guard !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0)
            else { return nil }
            let usable = page.blocks.filter { $0.lines.count > 1 }
            guard usable.count >= 2 else { return nil }
            self.page = page
            blocks = Array(usable.prefix(2))
        }
    }

    private static var subject: CorpusFile? {
        Corpus.editable.first { $0.name == "report" } ?? Corpus.editable.first
    }

    @Test("There are two faces to test with")
    func haveTwoFaces() {
        #expect(Self.pair != nil)
    }

    @Test("Text set in a substituted font reads back as what was typed")
    func substitutionRoundTrips() throws {
        let subject = try #require(Self.subject)
        guard let fixture = Fixture(subject), let (face, _) = Self.pair else { return }
        let block = fixture.blocks[0]

        // Something the file's own subset could not possibly say, so the test
        // is definitely exercising the embedding path rather than quietly
        // falling back on the font already there.
        let replacement = "Zephyr quickjab vex"
        let edited = try #require(
            try fixture.page.applying(replacement, to: block, font: face),
            "substituting a font planned nothing"
        )

        let after = try #require(
            PageUnderTest(data: edited, page: 0), "the file would not reparse"
        )
        let words = after.blocks.map(\.text).joined(separator: " ")
        #expect(words.contains(replacement), "the page does not say what was typed in \(face.displayName)")
    }

    /// The one that matters. Two saves, two different faces — and the second
    /// must not take the first one's name.
    ///
    /// The resource name is minted per save. If it is minted blind, both saves
    /// choose the same one, the second overwrites the first in the page's
    /// `/Font` table, and the first paragraph's glyph ids are then read against
    /// the wrong font program. Nothing errors: the file opens, the page renders,
    /// and one paragraph is now nonsense.
    @Test("A second substitution does not overwrite the first")
    func twoSubstitutionsCoexist() throws {
        let subject = try #require(Self.subject)
        guard let fixture = Fixture(subject), let (first, second) = Self.pair else { return }

        let saidFirst = "Zephyr quickjab vex"
        let onceData = try #require(
            try fixture.page.applying(saidFirst, to: fixture.blocks[0], font: first)
        )

        // The second edit is made against the *saved* file, exactly as the app
        // does it — the session adopts each rewrite before the next begins.
        let once = try #require(PageUnderTest(data: onceData, page: 0))
        let target = try #require(
            once.blocks.first { $0.lines.count > 1 && !$0.text.contains(saidFirst) },
            "the second paragraph is gone"
        )
        let saidSecond = "Waltzing brusque hymn"
        let twiceData = try #require(try once.applying(saidSecond, to: target, font: second))

        let twice = try #require(PageUnderTest(data: twiceData, page: 0))
        let words = twice.blocks.map(\.text).joined(separator: " ")

        #expect(words.contains(saidSecond), "the second edit is not on the page")
        #expect(
            words.contains(saidFirst),
            "the first edit was destroyed by the second — the two saves picked the same resource name"
        )
    }

    /// A font installed into a page must not answer to a name the page already
    /// uses for something else.
    @Test("An installed font takes a name the page was not already using")
    func namesAreUnclaimed() throws {
        let subject = try #require(Self.subject)
        guard let fixture = Fixture(subject), let (first, second) = Self.pair else { return }

        func names(_ page: PageUnderTest) -> Set<String> {
            Set(page.model.fonts[.page].map { Array($0.keys) } ?? [])
        }

        let before = names(fixture.page)

        let onceData = try #require(
            try fixture.page.applying("Zephyr quickjab vex", to: fixture.blocks[0], font: first)
        )
        let once = try #require(PageUnderTest(data: onceData, page: 0))
        let afterFirst = names(once)
        #expect(afterFirst.count == before.count + 1, "the first font did not add exactly one name")

        let target = try #require(once.blocks.first { $0.lines.count > 1 && !$0.text.contains("Zephyr") })
        let twiceData = try #require(try once.applying("Waltzing brusque hymn", to: target, font: second))
        let twice = try #require(PageUnderTest(data: twiceData, page: 0))

        #expect(
            names(twice).count == afterFirst.count + 1,
            "the second font reused a name already in the page: \(afterFirst.sorted()) then \(names(twice).sorted())"
        )
    }

    /// Reusing the same face twice within one save is not a collision — it is
    /// the same font, and it should be embedded and named once.
    @Test("One face used twice in a save is installed once")
    func oneFaceInstalledOnce() throws {
        let subject = try #require(Self.subject)
        guard let fixture = Fixture(subject), let (face, _) = Self.pair else { return }

        var plans: [PDFReflowPlan] = []
        for (index, block) in fixture.blocks.enumerated() {
            guard let plan = try PDFReflow.plan(
                for: block, replacement: index == 0 ? "Zephyr quickjab" : "Waltzing brusque",
                font: face, size: nil, color: nil
            ) else { continue }
            plans.append(plan)
        }
        guard plans.count == 2 else { return }

        let edited = try PDFTextRewriter.apply(
            plans, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: 0))

        let before = Set(fixture.page.model.fonts[.page].map { Array($0.keys) } ?? [])
        let now = Set(after.model.fonts[.page].map { Array($0.keys) } ?? [])
        #expect(
            now.count == before.count + 1,
            "one face across two paragraphs added \(now.count - before.count) resource names"
        )
    }

    // MARK: - A face the file already carries

    /// A page naming two fonts, only one of which it draws with. The other is
    /// what the format bar's "In this document" list is made of.
    private static func twoFontPage() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (The paragraph this page exists to have retyped in the other) Tj
            T*
            (face it already carries, which costs the file nothing at all.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
        ]).data()
    }

    /// Picking one of the document's own fonts has to reach the file.
    ///
    /// Offering a choice the commit then ignores is worse than not offering it
    /// at all: the file grows by an embedded subset of whatever face the picker
    /// happened to be left on, and the glyphs are not the ones chosen.
    @Test("A paragraph is set in the document font that was picked")
    func documentFontReachesTheFile() throws {
        let page = try #require(PageUnderTest(data: Self.twoFontPage(), page: 0))
        let block = try #require(page.blocks.first)
        let other = try #require(
            (page.model.fonts[block.container] ?? [:]).values
                .first { $0.displayName != block.font.displayName }
        )

        let replacement = "Retyped in the other face"
        let plan = try #require(try PDFReflow.plan(
            for: block, replacement: replacement, font: nil, reusing: other, size: nil, color: nil
        ))
        let edited = try PDFTextRewriter.apply(
            plan, page: page.page, model: page.model, file: page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let rewritten = try #require(after.blocks.first { $0.text.contains("Retyped") })

        #expect(rewritten.text == replacement)
        #expect(rewritten.font.resourceName == other.resourceName)
        #expect(rewritten.font.baseFont == other.baseFont)

        // And nothing was embedded for it: the page names exactly the fonts it
        // named before, which is the whole reason to offer its own.
        let before = Set(page.model.fonts[.page].map { Array($0.keys) } ?? [])
        let now = Set(after.model.fonts[.page].map { Array($0.keys) } ?? [])
        #expect(now == before, "picking a font already in the file added \(now.subtracting(before))")
    }

    /// The one glyph name the WinAnsi table used to answer wrongly.
    ///
    /// `bullet` stands in for every code WinAnsiEncoding leaves undefined, the
    /// lowest of which is 127 — so a table built by pairing each name with the
    /// character CP1252 gives its code had `bullet` meaning DELETE, and a
    /// /Differences array naming it decoded to an invisible control character
    /// in the editor.
    @Test("A named bullet is a bullet")
    func bulletIsABullet() {
        #expect(PDFGlyphNames.text(forGlyphName: "bullet") == "\u{2022}")
        // The names either side of it in the same table still answer.
        #expect(PDFGlyphNames.text(forGlyphName: "asciitilde") == "~")
        #expect(PDFGlyphNames.text(forGlyphName: "Euro") == "\u{20AC}")
        #expect(PDFGlyphNames.text(forGlyphName: "endash") == "\u{2013}")
    }
}
