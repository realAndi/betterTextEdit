import CoreGraphics
import Foundation
import Testing

/// Taking a paragraph off the page.
///
/// Every other edit has to be able to *say* its replacement in some font.
/// This one says nothing: the operators that drew the paragraph are blanked
/// where they stand and nothing goes in their place. That is what makes it the
/// edit nearly every document can take — and the reason it has to be held to
/// the same promises as the rest, since an edit that asks nothing of a font
/// still asks everything of the bytes around it.
@Suite("Deletions")
struct DeletionTests {
    /// A page with a paragraph to take away and another to leave alone.
    private struct Fixture {
        let page: PageUnderTest
        let index: Int
        /// The paragraph the batch test rewrites.
        let editing: PDFTextBlock
        let deleting: PDFTextBlock
        /// What the deleted paragraph is recognised by. Only that paragraph
        /// says it, or its disappearance would prove nothing.
        let phrase: String

        init?(_ subject: CorpusFile) {
            guard !subject.isDamaged else { return nil }
            for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
                let usable = page.blocks.filter { block in
                    block.lines.count > 1
                        && PDFTextSetter(font: nil, original: block.font)?.canSet(
                            block.text.replacingOccurrences(of: "\n", with: "")
                        ) == true
                }
                guard usable.count >= 2,
                      let phrase = DeletionTests.phrase(of: usable[1]),
                      DeletionTests.words(of: page).components(separatedBy: phrase).count == 2
                else { continue }

                self.page = page
                self.index = index
                editing = usable[0]
                deleting = usable[1]
                self.phrase = phrase
                return
            }
            return nil
        }
    }

    private static var fixtures: [CorpusFile] { Corpus.editable }

    @Test("Something in the corpus has a paragraph to delete")
    func haveAPageToDeleteFrom() {
        #expect(Self.fixtures.contains { Fixture($0) != nil })
    }

    /// The whole of it goes: not the anchor rewritten to nothing with the rest
    /// of the runs still drawing, which is what a paragraph deleted a line at a
    /// time would leave behind.
    @Test("A deleted paragraph is gone from the page", arguments: fixtures)
    func deletedTextIsGone(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }

        let runs = try #require(
            Self.runs(of: fixture.deleting), "\(subject.name): deleting a paragraph planned nothing"
        )
        let deleted = try PDFTextRewriter.apply(
            removing: runs, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(
            PageUnderTest(data: deleted, page: fixture.index),
            "\(subject.name): the file would not reparse after a deletion"
        )

        #expect(
            !Self.words(of: after).contains(fixture.phrase),
            "\(subject.name): “\(fixture.phrase)” is still on the page"
        )
    }

    /// The promise every edit here makes, made by the one that writes no text:
    /// the operators around the paragraph still run, so everything they drew is
    /// where it was.
    @Test("Deleting a paragraph disturbs no other run", arguments: fixtures)
    func deletionDisturbsNothingElse(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }

        let runs = try #require(Self.runs(of: fixture.deleting))
        let deleted = try PDFTextRewriter.apply(
            removing: runs, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(
            PageUnderTest(data: deleted, page: fixture.index),
            "\(subject.name): the file would not reparse after a deletion"
        )

        let taken = Set(runs.map(\.id))
        let landed = Set(after.model.runs.map(Self.placed))
        for run in fixture.page.model.runs where !taken.contains(run.id) {
            #expect(
                landed.contains(Self.placed(run)),
                "\(subject.name): deleting a paragraph moved “\(run.text.prefix(24))” as well"
            )
        }
    }

    /// A deletion is a splice like any other, so it has to survive being
    /// measured against bytes another splice in the same write is about to
    /// move — and the rewrite has to survive the deletion doing the same.
    @Test("A deletion and an edit in one write both take", arguments: fixtures)
    func deletionBatchesWithAnEdit(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        guard let replacement = Retyping.longer(fixture.editing.text),
              PDFTextSetter(font: nil, original: fixture.editing.font)?.canSet(
                  replacement.replacingOccurrences(of: "\n", with: "")
              ) == true,
              let plan = try PDFReflow.plan(
                  for: fixture.editing, replacement: replacement, font: nil, size: nil, color: nil
              )
        else { return }

        let runs = try #require(Self.runs(of: fixture.deleting))
        let batched = try PDFTextRewriter.apply(
            [PDFTextRewriter.PageEdit(
                page: fixture.page.page, model: fixture.page.model,
                rewrites: [plan], removing: runs
            )],
            file: fixture.page.file
        ).data
        let after = try #require(
            PageUnderTest(data: batched, page: fixture.index),
            "\(subject.name): the file would not reparse after a deletion and an edit"
        )

        let said = replacement.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
        let words = Self.words(of: after)
        #expect(words.contains(said), "\(subject.name): “\(said)” is not on the page")
        #expect(
            !words.contains(fixture.phrase),
            "\(subject.name): “\(fixture.phrase)” survived the batch it was deleted in"
        )
    }

    // MARK: - A font that says nothing about its own codes

    /// The case the whole feature is for.
    ///
    /// Nothing can be written in this font, so every other edit the page offers
    /// is refused before it starts — the editor will not even outline the line.
    /// Blanking asks the font for nothing, and the paragraph goes.
    @Test("A paragraph in a font that can set nothing is still deletable")
    func deletingWhatCannotBeWritten() throws {
        let page = try #require(
            PageUnderTest(data: Self.unmappedFont(), page: 0), "the fixture would not parse"
        )
        let block = try #require(page.unfilteredBlocks.first, "the fixture has no paragraph on it")

        #expect(!block.font.hasReliableUnicode, "the fixture's font states a mapping after all")
        #expect(
            PDFTextSetter(font: nil, original: block.font)?.canSet(block.text) == false,
            "the fixture's font can set text, so it is not the case being tested"
        )
        #expect(page.blocks.isEmpty, "the editor offers a paragraph it could not retype")
        #expect(block.allRuns.count == 2, "the paragraph is meant to be drawn by two operators")

        let phrase = try #require(Self.phrase(of: block))
        let runs = try #require(Self.runs(of: block))
        let deleted = try PDFTextRewriter.apply(
            removing: runs, page: page.page, model: page.model, file: page.file
        ).data

        let after = try #require(
            PageUnderTest(data: deleted, page: 0), "the file would not reparse after a deletion"
        )
        #expect(
            !after.unfilteredBlocks.map(\.text).joined(separator: " ").contains(phrase),
            "the paragraph is still on the page"
        )
    }

    /// A page whose font states no way back from a code to a character: no
    /// `/ToUnicode`, no `/Encoding`, and a descriptor whose flags say symbolic.
    /// The reverse map a setter builds off it comes out empty, so the file can
    /// be read and cannot be written into.
    ///
    /// Two show-text operators on one baseline, because the promise is that
    /// *every* run of a paragraph goes rather than the one it is anchored on.
    private static func unmappedFont() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (A paragraph set in a font) Tj
            ( that states nothing about its own codes.) Tj
            ET
            """),
            """
            << /Type /Font /Subtype /Type1 /BaseFont /AAAAAA+Unmapped /FirstChar 32 /LastChar 126 \
            /Widths [\(Array(repeating: "500", count: 95).joined(separator: " "))] /FontDescriptor 6 0 R >>
            """,
            "<< /Type /FontDescriptor /FontName /AAAAAA+Unmapped /Flags 4 /ItalicAngle 0 >>",
        ]).data()
    }

    // MARK: - Reading a page back

    /// The deletion a block plans, as the session would ask for it.
    private static func runs(of block: PDFTextBlock) -> [PDFTextRun]? {
        guard case let .delete(runs)? = PDFReflow.deletion(of: block) else { return nil }
        return runs
    }

    /// A page's words run together, so a phrase can be looked for without the
    /// line breaks and the spacing a rewrite is free to change.
    private static func words(of page: PageUnderTest) -> String {
        page.blocks
            .flatMap { $0.text.split(whereSeparator: \.isWhitespace) }
            .joined(separator: " ")
    }

    /// Enough of a paragraph to recognise it by, in those same terms.
    private static func phrase(of block: PDFTextBlock) -> String? {
        let words = block.text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 4 else { return nil }
        return words.prefix(6).joined(separator: " ")
    }

    /// What a run says and where it says it, so two readings of a page can be
    /// compared run for run.
    private static func placed(_ run: PDFTextRun) -> String {
        String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
    }
}
