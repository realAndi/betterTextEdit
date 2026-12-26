import CoreGraphics
import Foundation
import Testing

/// Paragraph grouping, against the fixtures built to catch it out.
///
/// Grouping is a guess — a PDF has show-text operators, not paragraphs — so
/// these are the cases where the guess is known to be hard, and each one names
/// what it would mean to get it wrong.
@Suite("Blocks")
struct BlockTests {
    private static func page(_ name: String) throws -> PageUnderTest {
        let subject = try #require(
            Corpus.files.first { $0.name == name }, "the \(name) fixture is missing"
        )
        return try #require(PageUnderTest(data: subject.data, page: 0), "\(name) would not read")
    }

    /// Two columns can share a size, a leading, and a baseline and have nothing
    /// whatever to do with each other. Merging them turns a rewrap into a
    /// shredder.
    @Test("Columns side by side are not one paragraph")
    func columnsStayApart() throws {
        let page = try Self.page("columns")
        #expect(page.blocks.count >= 2, "the two columns were merged into one paragraph")

        // And each column is a paragraph, not a pile of loose lines. Two
        // columns share every baseline, so their lines arrive interleaved —
        // and a grouper that only ever looks at the line it saw last gives up
        // on both of them.
        let paragraphs = page.blocks.filter { $0.lines.count > 1 }
        #expect(
            paragraphs.count == 2,
            "the columns came apart into \(page.blocks.count) blocks, only \(paragraphs.count) of them paragraphs"
        )

        for block in page.blocks {
            let words = block.text.split(separator: " ")
            #expect(
                !(words.contains("first") && words.contains("second")),
                "a paragraph spans both columns: \(block.text.prefix(80))"
            )
        }
    }

    @Test("A centred paragraph is recognised as centred")
    func centredIsFound() throws {
        let page = try Self.page("aligned")
        let centred = page.blocks.first { $0.text.contains("centred") }
        #expect(centred?.alignment == .centred, "centring was read as \(centred?.alignment as Any)")
        #expect(centred?.lines.count ?? 0 > 1)
    }

    @Test("A right-aligned paragraph is recognised as right-aligned")
    func rightIsFound() throws {
        let page = try Self.page("aligned")
        let right = page.blocks.first { $0.text.contains("right margin") }
        #expect(right?.alignment == .right, "right alignment was read as \(right?.alignment as Any)")
    }

    /// An indent belongs to the first line, not to the paragraph. Reading it as
    /// the body's left edge would pull every following line 24 points right.
    @Test("A first-line indent is measured, and only on the first line")
    func indentIsMeasured() throws {
        let page = try Self.page("report")
        let indented = try #require(
            page.blocks.first { $0.text.contains("Costs rose") }, "the indented paragraph is missing"
        )
        #expect(indented.lines.count > 1)
        #expect(indented.firstLineIndent * indented.scale > 10, "the indent was not seen")

        // The body lines agree with each other, and the first one does not.
        let body = indented.lines.dropFirst().map(\.penLeft)
        for left in body.dropFirst() {
            #expect(abs(left - body[0]) < 1, "the body lines do not share a left edge")
        }
        #expect(indented.lines[0].penLeft > body[0] + 10, "the first line is not the indented one")
    }

    @Test("Rotated text is never stacked into a paragraph")
    func rotatedStaysSingle() throws {
        let subject = try #require(Corpus.files.first { $0.name == "rotated" })
        guard let page = PageUnderTest(data: subject.data, page: 0) else { return }
        for block in page.blocks {
            #expect(block.lines.count == 1, "rotated lines were grouped")
        }
    }

    /// Text drawn through a form XObject has to be found at all — a reader that
    /// only looks at a page's own content stream comes back empty on every file
    /// macOS ever printed.
    @Test("Text inside a form XObject is found, and knows where it lives")
    func formNestedTextIsReachable() throws {
        let page = try Self.page("form-nested")
        #expect(!page.blocks.isEmpty, "nothing was found inside the form")

        let block = try #require(page.tallestBlock)
        #expect(block.lines.count == 3, "the form's three lines did not group")
        guard case .form = block.container else {
            Issue.record("the text was attributed to the page rather than to the form")
            return
        }
    }

    /// Text set under a transform has to be measured through it. Six-point type
    /// under a doubled matrix is twelve-point type on the page, and a paragraph
    /// that forgot the `cm` would measure its column at half the width it has.
    @Test("A paragraph under a transform is measured through it")
    func transformedTextIsMeasured() throws {
        let page = try Self.page("scaled")
        let block = try #require(page.tallestBlock)
        #expect(block.lines.count == 3, "the three lines did not group")
        #expect(abs(block.scale - 2) < 0.001, "the transform was read as \(block.scale), not 2")
        #expect(abs(block.verticalScale - 2) < 0.001)
        #expect(abs(block.declaredSize - 6) < 0.001, "the declared size should be 6")
        #expect(abs(block.renderedSize - 12) < 0.001, "six-point type doubled renders at twelve")

        // The leading is 7 in text space and 14 on the page, and the frame
        // speaks in page units.
        #expect(abs(block.leading - 7) < 0.01, "the leading in text space")
        #expect(abs(block.frame.leading - 14) < 0.01, "the leading on the page")
        #expect(abs(block.frame.origin.x - 72) < 0.01, "the body's left edge on the page")
        #expect(abs(block.frame.origin.y - 700) < 0.01, "the first baseline on the page")
    }

    /// A form XObject's `/BBox` clips everything drawn through it. Text moved
    /// past that edge stays in the file, spelled correctly, and is never drawn
    /// again — which is the worst shape a bug can take, because nothing about
    /// it looks like a failure.
    @Test("A form's box is read, and is the form's box rather than the page's")
    func formBoxIsRead() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)
        let bounds = try #require(
            block.anchor.containerBounds, "the form's /BBox was not picked up at all"
        )
        #expect(bounds == CGRect(x: 60, y: 650, width: 490, height: 70), "read \(bounds)")
        #expect(bounds.contains(block.bounds), "the paragraph should start inside its own form")
    }

    @Test("Page content is confined by nothing")
    func pageContentIsUnbounded() throws {
        let page = try Self.page("report")
        let block = try #require(page.tallestBlock)
        #expect(block.anchor.containerBounds == nil, "the page's own content should not be confined")
    }

    /// A paragraph that stays inside its form is not flagged; one sent outside
    /// it is. Without this the app has no way to tell a move that works from a
    /// move that deletes the text.
    @Test("A move out of the form is seen; a move within it is not")
    func escapingIsDetected() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)

        // A few points down, still well inside the box.
        var inside = block.frame
        inside.origin.y -= 6
        let stays = try #require(
            try PDFReflow.plan(for: block, replacement: block.text, frame: inside,
                               font: nil, size: nil, color: nil)
        )
        #expect(!stays.escapes, "a move of six points inside the box was called an escape")

        // Below the box entirely.
        var outside = block.frame
        outside.origin.y -= 200
        let leaves = try #require(
            try PDFReflow.plan(for: block, replacement: block.text, frame: outside,
                               font: nil, size: nil, color: nil)
        )
        #expect(leaves.escapes, "a move 200 points below the form's box was not seen")

        // And sideways, which the vertical test would miss.
        var sideways = block.frame
        sideways.origin.x += 300
        let across = try #require(
            try PDFReflow.plan(for: block, replacement: block.text, frame: sideways,
                               font: nil, size: nil, color: nil)
        )
        #expect(across.escapes, "a move 300 points to the right of the form's box was not seen")
    }

    /// Growing a paragraph pushes its last line down. Inside a tight box that
    /// is just as capable of pushing text out of sight as moving it is, and the
    /// flag has to come from where the lines actually land rather than from the
    /// frame they were given.
    @Test("A paragraph that grows out of its form is seen")
    func growingOutIsDetected() throws {
        let page = try Self.page("boxed-form")
        let block = try #require(page.tallestBlock)
        guard let setter = PDFTextSetter(font: nil, original: block.font) else { return }

        // Far enough to matter. One extra line still fits inside this box —
        // the point is the line after that, so the paragraph is grown well past
        // where the form ends rather than just past where it used to.
        var text = block.text
        for _ in 0 ..< 30 {
            guard let longer = Retyping.longer(text), setter.canSet(longer) else { break }
            text = longer
        }
        guard text != block.text else { return }

        let plan = try #require(
            try PDFReflow.plan(for: block, replacement: text, font: nil, size: nil, color: nil)
        )
        #expect(
            plan.placements.count >= block.lines.count + 2,
            "the paragraph grew to \(plan.placements.count) lines from \(block.lines.count) — not past the box"
        )
        #expect(plan.escapes, "a paragraph grown past the bottom of its form was not seen")
    }

    @Test("Nothing in the ordinary corpus is flagged as escaping", arguments: Corpus.editable)
    func ordinaryEditsDoNotEscape(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }
        for page in PageUnderTest.pages(of: subject.data) {
            for block in page.blocks {
                guard let replacement = Retyping.lastLineReversed(block),
                      PDFTextSetter(font: nil, original: block.font)?.canSet(
                          replacement.replacingOccurrences(of: "\n", with: "")
                      ) == true,
                      let plan = try PDFReflow.plan(
                          for: block, replacement: replacement, font: nil, size: nil, color: nil
                      )
                else { continue }
                #expect(
                    !plan.escapes,
                    "\(subject.name): retyping a line in place was called an escape"
                )
            }
        }
    }

    /// `q ... re W n ... Q` is how every clip in every PDF is written, and the
    /// reader used to walk past all four operators without seeing any of them.
    @Test("A clip is read, and is restored by Q")
    func clipIsTracked() throws {
        let page = try Self.page("clipped")
        let inside = try #require(
            page.blocks.first { $0.text.contains("Everything on this page") },
            "the clipped paragraph is missing"
        )
        let outside = try #require(
            page.blocks.first { $0.text.contains("This second paragraph") },
            "the unclipped paragraph is missing"
        )

        let bounds = try #require(
            inside.anchor.containerBounds, "the clip was not picked up at all"
        )
        #expect(bounds == CGRect(x: 60, y: 640, width: 490, height: 80), "read \(bounds)")
        #expect(
            outside.anchor.containerBounds == nil,
            "the clip outlived its Q — text after it is confined to \(outside.anchor.containerBounds as Any)"
        )

        // Two clips at once give the tighter of the two, not the wider. Taking
        // the wider would let text be moved somewhere it is not drawn, which is
        // the one direction that must never happen.
        let nested = try #require(
            page.blocks.first { $0.text.contains("A third paragraph") },
            "the doubly-clipped paragraph is missing"
        )
        let both = try #require(nested.anchor.containerBounds, "the nested clip was not picked up")
        #expect(
            both == CGRect(x: 100, y: 300, width: 200, height: 120),
            "two clips gave \(both) rather than their intersection"
        )
    }

    /// Text inside a clip cannot be moved out of it, and the engine knows —
    /// which is the same promise the form box makes, through the same field.
    @Test("A move out of the clip is promoted; the same move outside it is not")
    func clippedTextIsPromoted() throws {
        let page = try Self.page("clipped")
        let inside = try #require(page.blocks.first { $0.text.contains("Everything on this page") })
        let outside = try #require(page.blocks.first { $0.text.contains("This second paragraph") })

        var away = inside.frame
        away.origin.y -= 300
        let clipped = try #require(try PDFReflow.change(
            for: inside, replacement: inside.text, frame: away, font: nil, size: nil, color: nil
        ))
        guard case .promote = clipped else {
            Issue.record("a move out of the clip was rewritten in place, where it would not be drawn")
            return
        }

        var elsewhere = outside.frame
        elsewhere.origin.y -= 300
        let free = try #require(try PDFReflow.change(
            for: outside, replacement: outside.text, frame: elsewhere, font: nil, size: nil, color: nil
        ))
        guard case .rewrite = free else {
            Issue.record("text with no clip over it was promoted for no reason")
            return
        }
    }

    /// And the promotion actually draws it, which is the only thing that
    /// distinguishes this from doing nothing.
    @Test("A paragraph promoted out of a clip is drawn where it was sent")
    func promotedOutOfClipIsDrawn() throws {
        let page = try Self.page("clipped")
        let block = try #require(page.blocks.first { $0.text.contains("Everything on this page") })

        var away = block.frame
        away.origin.y -= 300
        guard case let .promote(insertion) = try #require(try PDFReflow.change(
            for: block, replacement: block.text, frame: away, font: nil, size: nil, color: nil
        )) else { return }

        let edited = try PDFTextRewriter.apply(
            insertion, page: page.page, model: page.model, file: page.file
        ).data
        let before = try #require(RenderedPage(data: page.data, page: 0))
        let now = try #require(RenderedPage(data: edited, page: 0))

        let arrived = block.bounds.offsetBy(dx: 0, dy: -300).insetBy(dx: -10, dy: -10)
        #expect(now.ink(in: arrived) > 0, "nothing is drawn where the clipped text was sent")
        #expect(
            now.ink(in: block.bounds) < before.ink(in: block.bounds) / 4,
            "the paragraph is still drawn where it was"
        )
    }

    /// A base-14 font carries no `/Widths`, so every measurement has to come
    /// from the system's own copy of the face. If that path is wrong, this
    /// paragraph's lines will not rewrap to themselves.
    @Test("A paragraph set in an unembedded font groups and rewraps")
    func base14Groups() throws {
        let page = try Self.page("base14")
        let block = try #require(page.tallestBlock)
        #expect(block.lines.count == 3, "the three lines did not group")
        #expect(!block.font.isEmbedded, "the fixture's font should not be embedded")
        #expect(block.font.widths.isEmpty, "the fixture's font should carry no /Widths")

        let plan = try PDFReflow.plan(
            for: block, replacement: block.text, font: nil, size: nil, color: nil
        )
        #expect(plan == nil, "an unchanged base-14 paragraph would be rewritten")
    }

    /// A line that stops short because the writer ended it is a break to keep;
    /// one that stops because it ran out of room is a break to make again. The
    /// centred fixture is the test, since its lines are all short of both
    /// margins and only measurement can tell the two apart.
    @Test("Deliberate breaks are kept and wraps are not")
    func breaksAreClassified() throws {
        let page = try Self.page("report")
        let paragraph = try #require(page.blocks.first { $0.text.contains("committee") })
        #expect(
            !paragraph.text.contains("\n"),
            "a wrapped paragraph came back with a hard break in it: \(paragraph.text)"
        )
    }

    @Test("A scan yields no paragraphs rather than nonsense")
    func scansAreEmpty() throws {
        let subject = try #require(Corpus.files.first { $0.name == "scanned" })
        let page = try #require(PageUnderTest(data: subject.data, page: 0))
        #expect(page.blocks.isEmpty)
    }
}
