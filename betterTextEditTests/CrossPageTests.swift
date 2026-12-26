import CoreGraphics
import Foundation
import Testing

/// Taking a paragraph off one page and putting it on another.
///
/// Two edits that must both happen or neither: the words have to stop being
/// drawn where they were and start being drawn where they went. A page at a
/// time cannot do it — each pass builds a finished file and the next would have
/// to start again from that one — so the whole thing is a single write.
@Suite("Across pages")
struct CrossPageTests {
    private static var subject: CorpusFile? {
        Corpus.files.first { $0.name == "two-pages" }
    }

    private struct Move {
        let file: PDFFile
        let from: PageUnderTest
        let to: PageUnderTest
        let block: PDFTextBlock
        let landing: PDFTextFrame

        init?(_ subject: CorpusFile) {
            guard let from = PageUnderTest(data: subject.data, page: 0),
                  let to = PageUnderTest(data: subject.data, page: 1),
                  let block = from.blocks.first(where: { $0.lines.count > 1 })
            else { return nil }
            self.file = from.file
            self.from = from
            self.to = to
            self.block = block

            var frame = block.frame
            frame.origin = CGPoint(x: 100, y: 400)
            landing = frame
        }
    }

    @Test("The corpus has a document with two pages")
    func haveTwoPages() throws {
        let subject = try #require(Self.subject)
        #expect(PageUnderTest.pageCount(of: subject.data) == 2)
        #expect(Move(subject) != nil)
    }

    /// The whole thing. The paragraph leaves page one and arrives on page two,
    /// drawn — not merely present in the file — in one save.
    @Test("A paragraph can be moved from one page to another")
    func movingBetweenPages() throws {
        let subject = try #require(Self.subject)
        let move = try #require(Move(subject))

        let arriving = try #require(
            try PDFReflow.insertion(
                text: move.block.text,
                frame: move.landing,
                size: move.block.declaredSize * move.block.sizeRatio,
                color: move.block.color,
                font: nil,
                reusing: move.block.font,
                reusingFrom: move.block.container,
                reusingFromPage: move.from.page.referenceValue?.number
            ),
            "laying the paragraph out on the second page produced nothing"
        )

        let edited = try PDFTextRewriter.apply([
            .init(page: move.from.page, model: move.from.model,
                  removing: move.block.lines.flatMap(\.runs)),
            .init(page: move.to.page, model: move.to.model, insertions: [arriving]),
        ], file: move.file).data

        let opening = move.block.text.split(separator: " ").prefix(6).joined(separator: " ")

        // Gone from the first page.
        let first = try #require(PageUnderTest(data: edited, page: 0), "page one would not reparse")
        #expect(
            !first.blocks.map(\.text).joined(separator: " ").contains(opening),
            "the paragraph is still on the page it left"
        )

        // And on the second, in its text and in its ink.
        let second = try #require(PageUnderTest(data: edited, page: 1), "page two would not reparse")
        #expect(
            second.blocks.map(\.text).joined(separator: " ").contains(opening),
            "the paragraph never arrived"
        )

        let wasThere = try #require(RenderedPage(data: subject.data, page: 1))
        let nowThere = try #require(RenderedPage(data: edited, page: 1))
        let landing = CGRect(
            x: move.landing.origin.x - 10,
            y: move.landing.origin.y - move.landing.leading * CGFloat(move.block.lines.count) - 10,
            width: move.landing.width + 20,
            height: move.landing.leading * CGFloat(move.block.lines.count) + 30
        )
        #expect(
            nowThere.ink(in: landing) > wasThere.ink(in: landing),
            "nothing is drawn where the paragraph landed"
        )

        let wasHere = try #require(RenderedPage(data: subject.data, page: 0))
        let nowHere = try #require(RenderedPage(data: edited, page: 0))
        #expect(
            nowHere.ink(in: move.block.bounds) < wasHere.ink(in: move.block.bounds) / 4,
            "the paragraph is still drawn on the page it left"
        )
    }

    /// One save, not two. Two would append a revision each and embed anything
    /// they had in common twice over.
    @Test("A move between pages appends one revision")
    func oneRevisionAcrossPages() throws {
        let subject = try #require(Self.subject)
        let move = try #require(Move(subject))

        let arriving = try #require(try PDFReflow.insertion(
            text: move.block.text, frame: move.landing,
            size: move.block.declaredSize * move.block.sizeRatio,
            font: nil, reusing: move.block.font, reusingFrom: move.block.container,
            reusingFromPage: move.from.page.referenceValue?.number
        ))
        let edited = try PDFTextRewriter.apply([
            .init(page: move.from.page, model: move.from.model,
                  removing: move.block.lines.flatMap(\.runs)),
            .init(page: move.to.page, model: move.to.model, insertions: [arriving]),
        ], file: move.file).data

        let before = String(decoding: subject.data, as: UTF8.self)
            .components(separatedBy: "startxref").count
        let after = String(decoding: edited, as: UTF8.self)
            .components(separatedBy: "startxref").count
        #expect(after == before + 1, "the move appended \(after - before) revisions")
    }

    /// Neither page may disturb the other. The first keeps everything it still
    /// has; the second keeps everything it already had.
    @Test("Neither page disturbs anything else")
    func neitherPageIsDisturbed() throws {
        let subject = try #require(Self.subject)
        let move = try #require(Move(subject))

        let arriving = try #require(try PDFReflow.insertion(
            text: move.block.text, frame: move.landing,
            size: move.block.declaredSize * move.block.sizeRatio,
            font: nil, reusing: move.block.font, reusingFrom: move.block.container,
            reusingFromPage: move.from.page.referenceValue?.number
        ))
        let edited = try PDFTextRewriter.apply([
            .init(page: move.from.page, model: move.from.model,
                  removing: move.block.lines.flatMap(\.runs)),
            .init(page: move.to.page, model: move.to.model, insertions: [arriving]),
        ], file: move.file).data

        func fingerprints(_ page: PageUnderTest) -> Set<String> {
            Set(page.model.runs.map { String(format: "%@|%.2f|%.2f", $0.text, $0.origin.x, $0.origin.y) })
        }

        let moved = Set(move.block.lines.flatMap(\.runs).map(\.id))
        let staying = move.from.model.runs.filter { !moved.contains($0.id) }
        let firstAfter = fingerprints(try #require(PageUnderTest(data: edited, page: 0)))
        for run in staying {
            let key = String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
            #expect(firstAfter.contains(key), "the move disturbed “\(run.text.prefix(24))” on page one")
        }

        let secondAfter = fingerprints(try #require(PageUnderTest(data: edited, page: 1)))
        for run in move.to.model.runs {
            let key = String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
            #expect(secondAfter.contains(key), "the move disturbed “\(run.text.prefix(24))” on page two")
        }
    }

    /// A face used on two pages at once is embedded once and named on both.
    @Test("One face across two pages is embedded once")
    func oneEmbeddingAcrossPages() throws {
        let subject = try #require(Self.subject)
        let move = try #require(Move(subject))
        let face = try #require(
            PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
                ?? PDFFontEmbedder.availableFonts().first
        )

        func laid(_ frame: PDFTextFrame, _ said: String) throws -> PDFInsertionPlan {
            try #require(try PDFReflow.insertion(
                text: said, frame: frame, size: 12, font: face
            ))
        }
        let box = PDFTextFrame(
            origin: CGPoint(x: 100, y: 300), width: 300, leading: 14,
            firstLineIndent: 0, alignment: .left
        )

        let edited = try PDFTextRewriter.apply([
            .init(page: move.from.page, model: move.from.model,
                  insertions: [try laid(box, "Quartz jockeys vex the first")]),
            .init(page: move.to.page, model: move.to.model,
                  insertions: [try laid(box, "Quartz jockeys vex the second")]),
        ], file: move.file).data

        let first = try #require(PageUnderTest(data: edited, page: 0))
        let second = try #require(PageUnderTest(data: edited, page: 1))
        #expect(first.blocks.map(\.text).joined().contains("Quartz jockeys vex the first"))
        #expect(second.blocks.map(\.text).joined().contains("Quartz jockeys vex the second"))

        // One font program, not two: the file grew by roughly one embedding.
        let growth = edited.count - subject.data.count
        #expect(growth < 400_000, "two pages using one face grew the file by \(growth) bytes")
    }

    // MARK: - Pages that name their fonts differently

    private static var apart: CorpusFile? {
        Corpus.files.first { $0.name == "two-pages-apart" }
    }

    /// Page two has never heard of page one's `/FA`. Text that arrives without
    /// its font names a resource that is not there, and draws nothing — which
    /// extracts perfectly and looks, on the page, like the edit simply failed.
    @Test("A font travels with the paragraph that needs it")
    func fontIsCarriedBetweenPages() throws {
        let subject = try #require(Self.apart)
        let from = try #require(PageUnderTest(data: subject.data, page: 0))
        let to = try #require(PageUnderTest(data: subject.data, page: 1))
        let block = try #require(
            from.blocks.first { $0.text.contains("The first page names") },
            "the travelling paragraph is missing"
        )
        #expect(block.font.resourceName == "FA")

        var landing = block.frame
        landing.origin = CGPoint(x: 90, y: 420)

        let arriving = try #require(try PDFReflow.insertion(
            text: block.text, frame: landing,
            size: block.declaredSize * block.sizeRatio,
            font: nil, reusing: block.font, reusingFrom: block.container,
            reusingFromPage: from.page.referenceValue?.number
        ))
        let edited = try PDFTextRewriter.apply([
            .init(page: from.page, model: from.model, removing: block.lines.flatMap(\.runs)),
            .init(page: to.page, model: to.model, insertions: [arriving]),
        ], file: from.file).data

        let area = CGRect(
            x: 80, y: 420 - landing.leading * CGFloat(block.lines.count) - 10,
            width: landing.width + 20,
            height: landing.leading * CGFloat(block.lines.count) + 30
        )
        let was = try #require(RenderedPage(data: subject.data, page: 1))
        let now = try #require(RenderedPage(data: edited, page: 1))
        #expect(now.ink(in: area) > was.ink(in: area), "nothing was drawn where the paragraph landed")

        // Ink alone does not settle it. A `Tf` naming a resource the page does
        // not have is not an error that stops anything: readers substitute
        // something and draw on, so the paragraph appears — in the wrong face,
        // at the wrong widths, and with none of it under anyone's control.
        //
        // Reading it back does settle it. This engine's own reader takes the
        // font from the page's resources and skips any run whose `Tf` it cannot
        // resolve, so text that comes back is text whose font is genuinely
        // reachable from the page it was put on.
        let arrived = try #require(PageUnderTest(data: edited, page: 1), "page two would not reparse")
        let opening = block.text.split(separator: " ").prefix(6).joined(separator: " ")
        #expect(
            arrived.blocks.map(\.text).joined(separator: " ").contains(opening),
            "the paragraph's font is not reachable from the page it landed on"
        )

        // And the page really did gain a name for it, rather than borrowing one.
        let names = Set(arrived.model.fonts[.page].map { Array($0.keys) } ?? [])
        #expect(names.count > 1, "page two still names only \(names.sorted())")
    }

    /// A form is one object however many pages draw through it. Edited from two
    /// pages in one save, both edits have to survive — keyed per page, each
    /// would splice into its own copy of the form's bytes and whichever was
    /// written second would be the only one left.
    @Test("A form shared by two pages keeps both of their edits")
    func sharedFormKeepsBothEdits() throws {
        let subject = try #require(Self.apart)
        let first = try #require(PageUnderTest(data: subject.data, page: 0))
        let second = try #require(PageUnderTest(data: subject.data, page: 1))

        func note(_ page: PageUnderTest, saying words: String) throws -> PDFTextBlock {
            try #require(
                page.blocks.first { $0.text.contains(words) },
                "the shared \(words) is missing"
            )
        }
        // One page takes the upper note, the other the lower. Two paragraphs,
        // so two byte ranges: the same object reached from two directions
        // rather than two edits to the same words, which would rightly be
        // refused.
        let upper = try note(first, saying: "The upper note")
        let lower = try note(second, saying: "The lower note")
        guard case .form = upper.container, case .form = lower.container else {
            Issue.record("the notes are not in a form")
            return
        }

        let firstLine = upper.lines[0].text.trimmingCharacters(in: .whitespaces)
        let lastLine = lower.lines[lower.lines.count - 1].text.trimmingCharacters(in: .whitespaces)

        let onePlan = try #require(try PDFReflow.plan(
            for: upper,
            replacement: upper.text.replacingOccurrences(of: firstLine, with: String(firstLine.reversed())),
            font: nil, size: nil, color: nil
        ))
        let twoPlan = try #require(try PDFReflow.plan(
            for: lower,
            replacement: lower.text.replacingOccurrences(of: lastLine, with: String(lastLine.reversed())),
            font: nil, size: nil, color: nil
        ))

        let edited = try PDFTextRewriter.apply([
            .init(page: first.page, model: first.model, rewrites: [onePlan]),
            .init(page: second.page, model: second.model, rewrites: [twoPlan]),
        ], file: first.file).data

        let after = try #require(PageUnderTest(data: edited, page: 0), "the file would not reparse")
        let text = after.blocks.map(\.text).joined(separator: " ")
        #expect(text.contains(String(firstLine.reversed())), "page one's edit to the form was lost")
        #expect(text.contains(String(lastLine.reversed())), "page two's edit to the form was lost")
    }
}
