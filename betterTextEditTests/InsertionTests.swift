import CoreGraphics
import Foundation
import Testing

/// Text the page draws itself: words added to a document that never had them,
/// and words lifted out of a form because they were moved past its edge.
///
/// These are checked by looking at the page as well as by reading it back.
/// Extraction alone is not enough here and never was — the whole failure this
/// work exists to prevent is text that is perfectly present in the file and
/// never drawn, which extracts beautifully.
@Suite("Insertions")
struct InsertionTests {
    private static var subject: CorpusFile? {
        Corpus.editable.first { $0.name == "report" }
    }

    private static func page(_ name: String) throws -> PageUnderTest {
        let subject = try #require(Corpus.files.first { $0.name == name }, "no \(name) fixture")
        return try #require(PageUnderTest(data: subject.data, page: 0))
    }

    /// A rectangle of empty page, well below anything the fixtures draw.
    private static let clearArea = CGRect(x: 100, y: 200, width: 400, height: 100)

    // MARK: - Text that was never there

    @Test("Text can be added to a page that never had it")
    func insertingNewText() throws {
        let page = try Self.page("report")
        let face = try #require(
            PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
                ?? PDFFontEmbedder.availableFonts().first
        )

        let said = "This sentence was never in this document"
        let plan = try #require(
            try PDFReflow.insertion(
                text: said,
                frame: PDFTextFrame(
                    origin: CGPoint(x: Self.clearArea.minX, y: Self.clearArea.maxY),
                    width: Self.clearArea.width, leading: 14,
                    firstLineIndent: 0, alignment: .left
                ),
                size: 12, font: face
            ),
            "laying out new text produced nothing"
        )

        let edited = try PDFTextRewriter.apply(
            plan, page: page.page, model: page.model, file: page.file
        ).data

        let after = try #require(PageUnderTest(data: edited, page: 0), "the file would not reparse")
        let words = after.blocks.map(\.text).joined(separator: " ")
        #expect(words.contains(said), "the added text is not in the page's text")

        // And it is actually drawn, at the point it was put.
        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))
        #expect(
            now.differences(from: before, ignoring: Self.clearArea.insetBy(dx: -20, dy: -20)) == 0,
            "adding text changed part of the page it was not put on"
        )
        #expect(
            now.ink(in: Self.clearArea) > before.ink(in: Self.clearArea),
            "nothing was actually drawn where the text was added"
        )
    }

    @Test("Added text keeps everything the page already drew")
    func insertingKeepsExistingContent() throws {
        let page = try Self.page("report")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let plan = try #require(try PDFReflow.insertion(
            text: "An addition",
            frame: PDFTextFrame(
                origin: CGPoint(x: 100, y: 260), width: 400, leading: 14,
                firstLineIndent: 0, alignment: .left
            ),
            size: 12, font: face
        ))
        let edited = try PDFTextRewriter.apply(
            plan, page: page.page, model: page.model, file: page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: 0))

        // Every run the page had is still drawn at the same point.
        let landed = Set(after.model.runs.map { String(format: "%@|%.2f|%.2f", $0.text, $0.origin.x, $0.origin.y) })
        for run in page.model.runs {
            let key = String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
            #expect(landed.contains(key), "adding text disturbed “\(run.text.prefix(24))”")
        }
    }

    @Test("Added text wraps to the width it was given")
    func insertedTextWraps() throws {
        let page = try Self.page("report")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let long = String(repeating: "wrapping is the whole point here ", count: 6)

        let plan = try #require(try PDFReflow.insertion(
            text: long,
            frame: PDFTextFrame(
                origin: CGPoint(x: 100, y: 300), width: 200, leading: 14,
                firstLineIndent: 0, alignment: .left
            ),
            size: 12, font: face
        ))
        #expect(plan.lines.count > 4, "a 200-point column took \(plan.lines.count) lines")

        // Each line steps down by the leading it was given, and none of them
        // starts left of the frame.
        for (above, below) in zip(plan.lines, plan.lines.dropFirst()) {
            #expect(abs((above.origin.y - below.origin.y) - 14) < 0.001)
            #expect(abs(below.origin.x - 100) < 0.001)
        }

        let edited = try PDFTextRewriter.apply(plan, page: page.page, model: page.model, file: page.file).data
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let added = try #require(
            after.blocks.first { $0.text.contains("wrapping is the whole point") },
            "the wrapped text is not on the page"
        )
        for line in added.lines {
            #expect(line.penRight - 100 <= 201, "a line came back \(line.penRight - 100) wide in 200")
        }
    }

    /// The page a scan actually is. An OCR layer leaves `3 Tr` — invisible text
    /// — in force at the outermost level, and a stream appended after it starts
    /// in the state the page was left in: the added words are in the file,
    /// spelled correctly, and never drawn. That is the exact failure this file
    /// exists to catch, so it is asked of the pixels rather than of the text.
    @Test("Text added to a page with a dirty text state is still drawn")
    func insertingOverAnOCRLayer() throws {
        let page = try Self.page("ocr-layer")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let frame = PDFTextFrame.drawn(in: Self.clearArea, on: page.model.mediaBox, size: 12)

        let edited = try #require(
            try page.adding("Added over the scan", in: frame, font: face, size: 12),
            "a box with words in it planned nothing to write"
        )
        let after = try #require(PageUnderTest(data: edited, page: 0), "the file would not reparse")
        #expect(after.blocks.map(\.text).joined(separator: " ").contains("Added over the scan"))

        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))
        #expect(
            now.ink(in: Self.clearArea) > before.ink(in: Self.clearArea),
            "the added text inherited the page's own text state and was never drawn"
        )
    }

    /// The other half of the same question, asked of the coordinates rather
    /// than of the text state: a page that transforms its space and never puts
    /// it back leaves that transform in force for whatever is appended to it,
    /// and the added words land wherever it sends them.
    @Test("Text added to a page with a dirty transform lands where it was put")
    func insertingUnderAnUnrestoredTransform() throws {
        let page = try Self.page("unwrapped-transform")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let frame = PDFTextFrame.drawn(in: Self.clearArea, on: page.model.mediaBox, size: 12)

        let edited = try #require(
            try page.adding("Added under the transform", in: frame, font: face, size: 12),
            "a box with words in it planned nothing to write"
        )
        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))
        #expect(
            now.ink(in: Self.clearArea) > before.ink(in: Self.clearArea),
            "nothing was drawn in the box the text was typed into"
        )
        #expect(
            now.differences(from: before, ignoring: Self.clearArea.insetBy(dx: -20, dy: -20)) == 0,
            "the added text landed somewhere other than the box it was typed into"
        )
    }

    /// Twice on the same page, which is what the pair around the page's own
    /// content has to survive: the second `q` goes in front of the first, and
    /// each `Q` pops the append after it, so both bodies are drawn in the state
    /// the page opened in rather than one of them inside the other.
    @Test("A second addition to the same page is drawn as well as the first")
    func addingTwiceToOnePage() throws {
        let page = try Self.page("unwrapped-transform")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let second = CGRect(x: 100, y: 340, width: 400, height: 60)

        let once = try #require(try page.adding(
            "The first thing added",
            in: PDFTextFrame.drawn(in: Self.clearArea, on: page.model.mediaBox, size: 12),
            font: face, size: 12
        ))
        let reopened = try #require(PageUnderTest(data: once, page: 0), "the file would not reparse")
        let twice = try #require(try reopened.adding(
            "The second thing added",
            in: PDFTextFrame.drawn(in: second, on: reopened.model.mediaBox, size: 12),
            font: face, size: 12
        ))

        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: twice, page: 0))
        #expect(now.ink(in: Self.clearArea) > before.ink(in: Self.clearArea), "the first addition is not drawn")
        #expect(now.ink(in: second) > before.ink(in: second), "the second addition is not drawn")
    }

    // MARK: - A box drawn on the page

    /// What the Add Text tool hands the engine: a rectangle the user dragged
    /// over the page, in the page's own coordinates, turned into a frame before
    /// anything is laid out in it.
    @Test("Text typed into a box drawn on the page lands inside it")
    func boxedTextLandsInsideTheBox() throws {
        let page = try Self.page("report")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let box = Self.clearArea
        let frame = PDFTextFrame.drawn(in: box, on: page.model.mediaBox, size: 12)

        // The first baseline sits inside the box rather than on its top edge,
        // which is what keeps the first line's capitals out of the air above it.
        #expect(frame.origin.y < box.maxY)
        #expect(frame.origin.y > box.minY)
        #expect(abs(frame.origin.x - box.minX) < 0.001)
        #expect(abs(frame.width - box.width) < 0.001)

        let plan = try #require(try PDFReflow.insertion(
            text: String(repeating: "a box holds what is typed into it ", count: 3),
            frame: frame, size: 12, font: face
        ))
        #expect(plan.lines.count > 1, "a \(Int(box.width))-point box took one line")

        for (index, line) in plan.lines.enumerated() {
            #expect(abs(line.origin.x - box.minX) < 0.001, "a line started outside the box")
            #expect(
                abs(line.origin.y - (frame.origin.y - frame.leading * CGFloat(index))) < 0.001,
                "line \(index) is not on the baseline the frame puts it on"
            )
        }

        // And the same is true of the lines read back off the written page.
        let edited = try #require(try page.adding("a box holds what is typed into it", in: frame, font: face, size: 12))
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let added = try #require(
            after.blocks.first { $0.text.contains("a box holds what is typed") },
            "the boxed text is not on the page"
        )
        for line in added.lines {
            #expect(line.penLeft >= box.minX - 1, "a line came back left of the box")
            #expect(line.penRight <= box.maxX + 1, "a line came back \(line.penRight - box.maxX) past the box")
        }
    }

    /// The session's own path, as far as the tests can follow it: laid out into
    /// the frame, written in one batch, and only then reopened — which is the
    /// check `adopt` makes before an edit is allowed on screen at all.
    @Test("Text added to a box survives the reopen an edit has to pass")
    func boxedTextSurvivesTheReopen() throws {
        let page = try Self.page("report")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let said = "Typed into a box drawn on the page"
        let frame = PDFTextFrame.drawn(in: Self.clearArea, on: page.model.mediaBox, size: 12)

        let edited = try #require(
            try page.adding(said, in: frame, font: face, size: 12),
            "a box with words in it planned nothing to write"
        )
        #expect(
            PageUnderTest.reopens(edited, pages: PageUnderTest.pageCount(of: page.data)),
            "the file the insertion produced would not reopen, so the session would throw it away"
        )

        let after = try #require(PageUnderTest(data: edited, page: 0), "the file would not reparse")
        #expect(
            after.blocks.map(\.text).joined(separator: " ").contains(said),
            "the added text is not in the reopened page"
        )

        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))
        #expect(
            now.ink(in: Self.clearArea) > before.ink(in: Self.clearArea),
            "nothing is drawn in the box the text was typed into"
        )
    }

    /// A box the user drew, thought better of, and closed. The session writes
    /// on a plan or on nothing, so there has to be nothing to plan.
    @Test("A box closed without a word in it writes nothing")
    func emptyBoxWritesNothing() throws {
        let page = try Self.page("report")
        let face = try #require(PDFFontEmbedder.availableFonts().first)
        let frame = PDFTextFrame.drawn(in: Self.clearArea, on: page.model.mediaBox, size: 12)

        for typed in ["", " ", "   \n \t "] {
            #expect(
                try PDFReflow.insertion(text: typed, frame: frame, size: 12, font: face) == nil,
                "a box holding only whitespace planned something to write"
            )
            #expect(try page.adding(typed, in: frame, font: face, size: 12) == nil)
        }
    }

    // MARK: - Text lifted out of a form

    /// The case the whole of item 3 exists for. A paragraph inside a tightly
    /// boxed form, moved past that box: rewritten in place it would still be in
    /// the file, still spelled correctly, and never drawn again.
    @Test("A paragraph moved out of its form is drawn by the page instead")
    func promotionDrawsTheParagraph() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)

        var frame = block.frame
        frame.origin.y -= 250

        let change = try #require(
            try PDFReflow.change(
                for: block, replacement: block.text, frame: frame,
                font: nil, size: nil, color: nil
            ),
            "moving the paragraph planned nothing"
        )
        guard case let .promote(insertion) = change else {
            Issue.record("a move out of the form's box was not promoted")
            return
        }
        #expect(insertion.replacing.count == block.lines.flatMap(\.runs).count)

        let edited = try PDFTextRewriter.apply(
            insertion, page: page.page, model: page.model, file: page.file
        ).data

        let after = try #require(PageUnderTest(data: edited, page: 0), "the file would not reparse")
        let words = after.blocks.map(\.text).joined(separator: " ")
        let opening = block.text.split(separator: " ").prefix(5).joined(separator: " ")
        #expect(words.contains(opening), "the promoted paragraph is not in the page's text")

        // Drawn at the new position, and gone from the old one.
        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))

        let arrived = CGRect(
            x: block.bounds.minX - 10, y: block.bounds.minY - 250 - 10,
            width: block.bounds.width + 20, height: block.bounds.height + 20
        )
        #expect(now.ink(in: arrived) > 0, "nothing is drawn where the paragraph was sent")
        #expect(
            now.ink(in: block.bounds) < before.ink(in: block.bounds) / 4,
            "the paragraph is still drawn where it was"
        )
    }

    /// The proof that promotion is doing something a rewrite could not: rewrite
    /// the same move in place, and the text disappears entirely.
    @Test("Rewriting the same move in place would lose the paragraph")
    func rewritingInPlaceWouldClipIt() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)

        var frame = block.frame
        frame.origin.y -= 250

        let plan = try #require(try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ))
        #expect(plan.escapes, "the move should have been flagged")

        let edited = try PDFTextRewriter.apply(
            plan, page: page.page, model: page.model, file: page.file
        ).data
        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))

        let arrived = CGRect(
            x: block.bounds.minX - 10, y: block.bounds.minY - 250 - 10,
            width: block.bounds.width + 20, height: block.bounds.height + 20
        )
        // The text is in the file — extraction finds it — and the page is blank
        // where it went. That is exactly the failure `escapes` exists to catch.
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let opening = block.text.split(separator: " ").prefix(5).joined(separator: " ")
        #expect(after.blocks.map(\.text).joined(separator: " ").contains(opening))
        #expect(now.ink(in: arrived) == 0, "the form's box did not clip the move after all")
        #expect(now.ink(in: block.bounds) < before.ink(in: block.bounds) / 4)
    }

    /// A paragraph moved *within* its box is still rewritten in place — nothing
    /// is promoted that does not have to be, because a rewrite keeps the file
    /// smaller and the paragraph in the container its author put it in.
    @Test("A move that stays inside the box is not promoted")
    func movesInsideAreNotPromoted() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)

        var frame = block.frame
        frame.origin.y -= 4

        let change = try #require(try PDFReflow.change(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ))
        guard case .rewrite = change else {
            Issue.record("a move of four points inside the box was promoted")
            return
        }
    }

    @Test("Ordinary edits are never promoted", arguments: Corpus.editable)
    func ordinaryEditsRewrite(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }
        for page in PageUnderTest.pages(of: subject.data) {
            for block in page.blocks {
                guard let replacement = Retyping.lastLineReversed(block),
                      PDFTextSetter(font: nil, original: block.font)?.canSet(
                          replacement.replacingOccurrences(of: "\n", with: "")
                      ) == true,
                      let change = try PDFReflow.change(
                          for: block, replacement: replacement, font: nil, size: nil, color: nil
                      )
                else { continue }
                guard case .rewrite = change else {
                    Issue.record("\(subject.name): retyping a line in place was promoted")
                    return
                }
            }
        }
    }
}
