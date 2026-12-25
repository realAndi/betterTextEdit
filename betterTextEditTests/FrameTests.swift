import CoreGraphics
import Foundation
import Testing

/// Moving and resizing a paragraph.
///
/// The write path could always place a line anywhere — a placement carries an
/// absolute matrix and the rewriter emits a `Tm` for it. What it could not do
/// was be told where: every number came off the block being rewritten, so a
/// paragraph could only be put back exactly where it was found. These are the
/// tests for being told.
@Suite("Frames")
struct FrameTests {
    private struct Fixture {
        let subject: CorpusFile
        let page: PageUnderTest
        let block: PDFTextBlock
        let index: Int

        init?(_ subject: CorpusFile) {
            guard !subject.isDamaged else { return nil }
            for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
                guard let block = page.tallestBlock, block.lines.count > 1,
                      PDFTextSetter(font: nil, original: block.font)?.canSet(
                          block.text.replacingOccurrences(of: "\n", with: "")
                      ) == true
                else { continue }
                self.subject = subject
                self.page = page
                self.block = block
                self.index = index
                return
            }
            return nil
        }
    }

    private static var fixtures: [CorpusFile] { Corpus.editable }

    /// Somewhere on the page with nothing already on it, far enough below the
    /// last line to fit the paragraph.
    ///
    /// Moving text on top of other text is a perfectly legal thing to ask for
    /// and a hopeless thing to assert about: two paragraphs sharing a patch of
    /// page cannot be told apart afterwards, because their lines interleave and
    /// grouping has nothing left to separate them by. That is a limit of
    /// reading a page back, not of placing text on one, so these tests move
    /// into open space and check the landing.
    private static func clearSpace(below page: PageUnderTest, for block: PDFTextBlock) -> CGPoint? {
        let lowest = page.model.runs.map(\.bounds.minY).min() ?? 0
        let needed = block.frame.leading * CGFloat(block.lines.count + 2)
        let y = lowest - block.frame.leading * 2
        guard y - needed > 20 else { return nil }
        return CGPoint(x: block.frame.origin.x, y: y)
    }

    /// The same paragraph, found again on the rewritten page.
    ///
    /// By its opening words, not by its size: a two-column page has two
    /// paragraphs of the same height, and picking the tallest would compare one
    /// column against the other and call the difference a bug.
    private static func again(_ block: PDFTextBlock, in page: PageUnderTest) -> PDFTextBlock? {
        let opening = block.text.split(separator: " ").prefix(4).joined(separator: " ")
        guard !opening.isEmpty else { return nil }
        return page.blocks.first { $0.text.hasPrefix(opening) }
    }

    /// Line texts without the trailing space the line reader puts back where the
    /// writer positioned a gap rather than spacing one. A rewrite never emits
    /// one, so comparing raw would flag every paragraph as changed.
    private static func trimmed(_ block: PDFTextBlock) -> [String] {
        block.lines.map { $0.text.trimmingCharacters(in: .whitespaces) }
    }

    @Test("Something in the corpus can be moved")
    func haveSomethingToMove() {
        #expect(Self.fixtures.contains { Fixture($0) != nil })
    }

    /// A frame handed back exactly as it was found must not move anything. The
    /// round trip through page units and back has to land on the same matrices,
    /// or opening a paragraph would nudge it.
    @Test("The paragraph's own frame is a no-op", arguments: fixtures)
    func ownFrameChangesNothing(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let planned = try PDFReflow.plan(
            for: fixture.block, replacement: fixture.block.text,
            frame: fixture.block.frame, font: nil, size: nil, color: nil
        )
        #expect(planned == nil, "\(subject.name): handing a paragraph its own frame moved it")
    }

    /// The whole point: the paragraph lands where it was told to, to within a
    /// fraction of a point, measured off the finished file.
    @Test("A moved paragraph lands where it was sent", arguments: fixtures)
    func movingLandsOnTarget(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        guard let destination = Self.clearSpace(below: fixture.page, for: block) else { return }
        var frame = block.frame
        frame.origin = destination

        let planned = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        )
        let plan = try #require(planned, "\(subject.name): moving planned nothing")
        #expect(plan.placements.count == block.lines.count, "\(subject.name): the line count changed")

        let edited = try #require(
            try PDFTextRewriter.apply(plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file).data
        )
        let after = try #require(
            PageUnderTest(data: edited, page: fixture.index),
            "\(subject.name): the moved file would not reparse"
        )

        let moved = try #require(
            Self.again(block, in: after), "\(subject.name): the paragraph is not there any more"
        )
        // Which edge a paragraph is anchored by is what its alignment *means*.
        //
        // A left-aligned paragraph lands on its left edge exactly. A centred
        // one is centred in the frame it was given, and a right-aligned one
        // ends at that frame's right — and neither of those pins the left edge,
        // because where the left edge falls depends on how wide the text turns
        // out to be. Re-setting text from a font's own metrics does not
        // reproduce the per-pair kerning the original writer chose, so the
        // width moves by a point or so and a centred paragraph's left edge
        // moves by half of that. Its centre does not move at all, which is the
        // thing centring actually promises.
        func anchoredEdge(of paragraph: PDFTextBlock) -> CGFloat {
            let left = paragraph.lines.map(\.penLeft).min() ?? 0
            let right = paragraph.lines.map(\.penRight).max() ?? 0
            return switch paragraph.alignment {
            case .left: left
            case .centred: (left + right) / 2
            case .right: right
            }
        }
        let expected: CGFloat = switch block.alignment {
        case .left: frame.origin.x
        case .centred: frame.origin.x + frame.width / 2
        case .right: frame.origin.x + frame.width
        }

        #expect(
            abs(anchoredEdge(of: moved) - expected) < 0.1,
            "\(subject.name): a \(block.alignment) paragraph was sent to \(expected) and its anchored edge landed at \(anchoredEdge(of: moved))"
        )
        #expect(
            abs(moved.frame.origin.y - frame.origin.y) < 0.1,
            "\(subject.name): sent to y \(frame.origin.y) and landed at \(moved.frame.origin.y)"
        )
    }

    /// Moving must not change how the paragraph is set — only where it is. Its
    /// line count, its spacing and its words all come back the same.
    @Test("Moving changes where a paragraph is and nothing else", arguments: fixtures)
    func movingPreservesEverythingElse(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        guard let destination = Self.clearSpace(below: fixture.page, for: block) else { return }
        var frame = block.frame
        frame.origin = destination

        guard let plan = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ) else { return }
        let edited = try PDFTextRewriter.apply(
            plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))
        let moved = try #require(Self.again(block, in: after))

        #expect(moved.lines.count == block.lines.count, "\(subject.name): the line count changed")
        #expect(
            abs(moved.frame.leading - block.frame.leading) < 0.05,
            "\(subject.name): the leading changed on the way"
        )
        #expect(
            Self.trimmed(moved) == Self.trimmed(block),
            "\(subject.name): the words changed on the way"
        )
    }

    /// Narrowing the column is what makes a paragraph rewrap, and it has to
    /// rewrap to the width it was given rather than the one it had.
    @Test("A narrowed paragraph rewraps into more lines", arguments: fixtures)
    func narrowingRewraps(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        var frame = block.frame
        frame.width *= 0.6

        let planned = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        )
        let plan = try #require(planned, "\(subject.name): narrowing planned nothing")
        #expect(
            plan.placements.count > block.lines.count,
            "\(subject.name): a column 40% narrower produced \(plan.placements.count) lines, was \(block.lines.count)"
        )

        // Measured on the plan rather than on the page read back: a narrower
        // paragraph is a taller one, and it grows down into whatever was under
        // it, after which the two cannot be told apart again.
        let setter = try #require(PDFTextSetter(font: nil, original: block.font))
        let columnWidth = frame.width / block.scale
        for placement in plan.placements {
            guard placement.text.split(separator: " ").count > 1 else { continue }
            let width = try #require(
                PDFReflow.advance(
                    of: placement.text, setter: setter,
                    size: block.declaredSize, run: block.anchor
                )
            )
            #expect(
                width <= columnWidth + 0.5,
                "\(subject.name): a line came back \(width) wide in a \(columnWidth) column"
            )
        }

        // And it is still a real file that says the same words.
        let edited = try PDFTextRewriter.apply(
            plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))
        let opening = block.text.split(separator: " ").prefix(5).joined(separator: " ")
        #expect(
            after.blocks.contains { $0.text.contains(opening) },
            "\(subject.name): the narrowed paragraph lost its opening"
        )
    }

    /// A wider column takes lines away. The paragraph's words are unchanged, so
    /// this is the same operation as narrowing read backwards.
    @Test("A widened paragraph rewraps into fewer lines", arguments: fixtures)
    func wideningRewraps(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block
        guard block.lines.count > 2 else { return }

        var frame = block.frame
        frame.width *= 1.6

        guard let plan = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ) else { return }
        #expect(
            plan.placements.count < block.lines.count,
            """
            \(subject.name): a column 60% wider produced \(plan.placements.count) lines, was \(block.lines.count). \
            If the paragraph holds a break the writer meant — shown here as [BREAK] — no width will merge across it.
            text: \(block.text.replacingOccurrences(of: "\n", with: " [BREAK] "))
            """
        )
    }

    /// Spreading the lines apart moves every line but the first, and by a
    /// multiple of how far down the paragraph it sits.
    @Test("Leading can be set from the frame", arguments: fixtures)
    func leadingFollowsTheFrame(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        // Modestly. Lines spread much further than this stop reading as one
        // paragraph — the gap between them passes what separates a paragraph
        // from the next one — so a larger figure would be measuring the
        // grouping's tolerance rather than whether the leading was applied.
        var frame = block.frame
        frame.leading *= 1.15

        guard let plan = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ) else { return }
        let edited = try PDFTextRewriter.apply(
            plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))
        let spread = try #require(Self.again(block, in: after))

        #expect(
            abs(spread.frame.leading - frame.leading) < 0.05,
            "\(subject.name): asked for \(frame.leading) of leading and got \(spread.frame.leading)"
        )
    }

    /// A move rewrites the paragraph and nothing else, however far it travels.
    @Test("Moving disturbs no other run on the page", arguments: fixtures)
    func movingDisturbsNothingElse(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        guard let destination = Self.clearSpace(below: fixture.page, for: block) else { return }
        var frame = block.frame
        frame.origin = destination

        guard let plan = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ) else { return }
        let edited = try PDFTextRewriter.apply(
            plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))

        let touched = Set(block.lines.flatMap(\.runs).map(\.id))
        let untouched = fixture.page.model.runs.filter { !touched.contains($0.id) }
        let landed = Set(after.model.runs.map { String(format: "%@|%.2f|%.2f", $0.text, $0.origin.x, $0.origin.y) })

        for run in untouched {
            let key = String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
            #expect(
                landed.contains(key),
                "\(subject.name): moving one paragraph moved “\(run.text.prefix(24))” as well"
            )
        }
    }

    // MARK: - A frame change on its own

    /// A change written into the file, whichever kind it turned out to be —
    /// the switch `PDFEditSession.apply` makes, with no view model in the way.
    private static func applied(_ change: PDFTextChange, to page: PageUnderTest) throws -> Data {
        switch change {
        case let .rewrite(plan):
            return try PDFTextRewriter.apply(
                plan, page: page.page, model: page.model, file: page.file
            ).data
        case let .promote(insertion):
            return try PDFTextRewriter.apply(
                insertion, page: page.page, model: page.model, file: page.file
            ).data
        case let .delete(runs):
            return try PDFTextRewriter.apply(
                removing: runs, page: page.page, model: page.model, file: page.file
            ).data
        }
    }

    /// A drag commits through the same door a retype does, with the words it
    /// already had. What comes back has to be a file that opens again — the
    /// check the session makes before it puts anything on screen — with the
    /// paragraph still in it.
    @Test("A frame change on its own is a change the file can take", arguments: fixtures)
    func frameAloneCommits(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        guard let destination = Self.clearSpace(below: fixture.page, for: block) else { return }
        var frame = block.frame
        frame.origin = destination

        let change = try #require(
            try PDFReflow.change(
                for: block, replacement: block.text, frame: frame,
                font: nil, size: nil, color: nil
            ),
            "\(subject.name): moving a paragraph and changing nothing else planned nothing"
        )

        let edited = try Self.applied(change, to: fixture.page)
        #expect(
            PageUnderTest.reopens(edited, pages: PageUnderTest.pageCount(of: subject.data)),
            "\(subject.name): the moved file would not have been adopted"
        )
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))
        let moved = try #require(
            Self.again(block, in: after), "\(subject.name): the paragraph is not there any more"
        )
        #expect(
            abs(moved.frame.origin.y - frame.origin.y) < 0.1,
            "\(subject.name): sent to y \(frame.origin.y) and landed at \(moved.frame.origin.y)"
        )
        #expect(
            Self.trimmed(moved) == Self.trimmed(block),
            "\(subject.name): the words changed on the way"
        )
    }

    /// The no-op the tolerance exists for, asked of the door the session
    /// actually knocks on. A drag that wanders and comes back is a frame that
    /// differs in the ninth decimal place, and it must not put a revision in
    /// the file or a step on the undo stack.
    @Test("A drag that lands where it started is not a change", arguments: fixtures)
    func unmovedFrameIsNoChange(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        var frame = fixture.block.frame
        frame.origin.x += 0.001
        frame.width -= 0.001

        #expect(
            try PDFReflow.change(
                for: fixture.block, replacement: fixture.block.text, frame: frame,
                font: nil, size: nil, color: nil
            ) == nil,
            "\(subject.name): a drag of a thousandth of a point wrote a revision"
        )
    }

    /// Re-aligning is a frame change like any other: the same words in the same
    /// column, set against a different edge of it.
    ///
    /// Measured on the plan rather than on the page read back, because the
    /// question is about every line and reading back answers about the block —
    /// a centred paragraph's own left edge is wherever its widest line happens
    /// to start, which is not what centring promises about the rest of them.
    @Test("Re-aligning sets every line against the column's other edge", arguments: fixtures)
    func aligningResetsEveryLine(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        var frame = block.frame
        frame.alignment = block.alignment == .left ? .centred : .left

        let planned = try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        )
        let plan = try #require(planned, "\(subject.name): re-aligning planned nothing")

        let setter = try #require(PDFTextSetter(font: nil, original: block.font))
        for (index, placement) in plan.placements.enumerated() {
            let matrix = placement.lineMatrix.concatenating(block.anchor.ctm)
            let width = try #require(
                PDFReflow.advance(
                    of: placement.text, setter: setter,
                    size: block.declaredSize, run: block.anchor
                )
            ) * block.scale

            let expected: CGFloat
            let landed: CGFloat
            switch frame.alignment {
            case .left:
                // The body's edge, which the first line is allowed to be
                // indented away from.
                expected = frame.origin.x + (index == 0 ? frame.firstLineIndent : 0)
                landed = matrix.tx
            case .centred, .right:
                expected = frame.origin.x + frame.width / 2
                landed = matrix.tx + width / 2
            }
            #expect(
                abs(landed - expected) < 0.1,
                "\(subject.name): line \(index) of a \(frame.alignment) paragraph sits at \(landed), not \(expected)"
            )
        }

        // And it is still a file that opens and says the same words.
        let edited = try PDFTextRewriter.apply(
            plan, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))
        let opening = block.text.split(separator: " ").prefix(5).joined(separator: " ")
        #expect(
            after.blocks.contains { $0.text.contains(opening) },
            "\(subject.name): the re-aligned paragraph lost its opening"
        )
    }

    /// A drag and a retype in one commit.
    ///
    /// They arrive together because they are one edit — a paragraph is dragged
    /// with a word half typed into it — and writing them as two would replace
    /// the paragraph the second was still holding.
    @Test("A move and a retype commit as one change", arguments: fixtures)
    func movingAndRetypingAtOnce(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.block

        guard let destination = Self.clearSpace(below: fixture.page, for: block),
              let replacement = Retyping.lastLineReversed(block),
              let tail = block.lines.last?.text.trimmingCharacters(in: .whitespaces),
              PDFTextSetter(font: nil, original: block.font)?.canSet(
                  replacement.replacingOccurrences(of: "\n", with: "")
              ) == true
        else { return }

        var frame = block.frame
        frame.origin = destination

        let change = try #require(
            try PDFReflow.change(
                for: block, replacement: replacement, frame: frame,
                font: nil, size: nil, color: nil
            ),
            "\(subject.name): moving and retyping at once planned nothing"
        )

        let edited = try Self.applied(change, to: fixture.page)
        let after = try #require(
            PageUnderTest(data: edited, page: fixture.index),
            "\(subject.name): the file would not reparse"
        )
        let moved = try #require(
            Self.again(block, in: after), "\(subject.name): the paragraph is not there any more"
        )

        // Both halves of the one edit: the new words, at the new place.
        #expect(
            moved.text.contains(String(tail.reversed())),
            "\(subject.name): the retyped line is not on the page"
        )
        #expect(
            abs(moved.frame.origin.y - frame.origin.y) < 0.1,
            "\(subject.name): sent to y \(frame.origin.y) and landed at \(moved.frame.origin.y)"
        )
    }

    // MARK: - The column a paragraph of one line never stated

    private static func named(_ name: String) throws -> PageUnderTest {
        let subject = try #require(
            Corpus.files.first { $0.name == name }, "the \(name) fixture is missing"
        )
        return try #require(PageUnderTest(data: subject.data, page: 0), "\(name) would not read")
    }

    /// A form's `/BBox` clips everything drawn through it, so a column inferred
    /// past that edge is a column whose text is written into the file and never
    /// seen. Where the page states a box, the box is the column.
    @Test("A stated box is the column, not the page")
    func inferredColumnStopsAtTheBox() throws {
        let page = try Self.named("boxed-form")
        let block = try #require(page.tallestBlock)
        let bounds = try #require(block.anchor.containerBounds)

        let widened = block.frame.widened(
            toColumnOf: block, among: page.blocks, on: page.model.cropBox
        )
        #expect(widened.width > block.frame.width, "the column did not widen at all")
        #expect(
            abs(widened.origin.x + widened.width - bounds.maxX) < 0.5,
            "the column runs to \(widened.origin.x + widened.width), and the box ends at \(bounds.maxX)"
        )
    }

    /// What the rest of the column does beats what the page does. A heading
    /// over a narrow column has the whole width of the page to its right and
    /// belongs to none of it.
    @Test("The column its neighbours were wrapped to beats the page's margin")
    func inferredColumnFollowsItsNeighbours() throws {
        let page = try Self.named("narrow-column")
        let heading = try #require(
            page.blocks.first { $0.text.hasPrefix("Field Notes") }, "the heading is missing"
        )
        #expect(!heading.isMultiline, "the heading is supposed to be one line")

        let edge = try #require(page.blocks.filter(\.isMultiline).map(\.penRight).max())
        let widened = heading.frame.widened(
            toColumnOf: heading, among: page.blocks, on: page.model.cropBox
        )
        #expect(
            abs(widened.origin.x + widened.width - edge) < 1,
            "the heading's column runs to \(widened.origin.x + widened.width), the column under it to \(edge)"
        )
        #expect(
            widened.origin.x + widened.width < page.model.cropBox.maxX - 100,
            "the page's own margin was taken in place of the column standing right underneath"
        )
    }

    /// Centring promises that the line stays over its own centre. A column
    /// inferred outwards from the left edge alone would slide every centred
    /// line to the right the moment it gained one.
    @Test("A centred single line keeps its centre when it gains a column")
    func centredLineWrapsAroundItsCentre() throws {
        let page = try Self.named("report")
        let block = try #require(
            page.blocks.first { $0.text.contains("Prepared for the board") },
            "the centred line is missing"
        )
        #expect(!block.isMultiline, "the centred line is supposed to be one line")

        // A single line agrees with itself about every edge, so nothing about
        // it says it is centred; the bar is what says so, and the frame is what
        // carries it.
        var centred = block.frame
        centred.alignment = .centred
        let longer = Array(repeating: block.text, count: 8).joined(separator: " ")

        let frame = try #require(
            page.frame(for: block, typing: longer, dragged: centred),
            "a centred line eight times too long was given no column"
        )
        #expect(frame.width > centred.width)
        #expect(
            abs(frame.origin.x + frame.width / 2 - (centred.origin.x + centred.width / 2)) < 0.01,
            "the column was inferred off the line's centre"
        )

        // And every line it wraps into is set against that same centre.
        let plan = try #require(try PDFReflow.plan(
            for: block, replacement: longer, frame: frame, font: nil, size: nil, color: nil
        ))
        #expect(plan.placements.count > 1, "a centred line eight times too long was set as one")

        let setter = try #require(PDFTextSetter(font: nil, original: block.font))
        for placement in plan.placements {
            let width = try #require(PDFReflow.advance(
                of: placement.text, setter: setter, size: block.declaredSize, run: block.anchor
            )) * block.scale
            let matrix = placement.lineMatrix.concatenating(block.anchor.ctm)
            #expect(
                abs(matrix.tx + width / 2 - (frame.origin.x + frame.width / 2)) < 0.1,
                "a wrapped line is centred on \(matrix.tx + width / 2), the column on \(frame.origin.x + frame.width / 2)"
            )
        }
    }

    /// Centring a heading has to have something to centre it in. Its own frame
    /// is the width of the words, so a line set against the middle of that is
    /// set exactly where it already was — a control that promised a change,
    /// wrote a revision, and moved nothing.
    @Test("Re-aligning a single line gives it the column to be aligned in")
    func aligningASingleLineGivesItTheColumn() throws {
        let page = try Self.named("narrow-column")
        let block = try #require(page.blocks.first { $0.text.hasPrefix("Field Notes") })
        #expect(!block.isMultiline, "the heading is supposed to be one line")

        var centred = block.frame
        centred.alignment = .centred
        let frame = try #require(
            page.frame(for: block, typing: block.text, dragged: centred),
            "a heading asked to be centred was given nothing to centre it in"
        )
        #expect(frame.width > block.frame.width + 1, "the heading was centred in its own width")

        // And the line lands on that column's centre rather than its own.
        let plan = try #require(try PDFReflow.plan(
            for: block, replacement: block.text, frame: frame, font: nil, size: nil, color: nil
        ))
        let placement = try #require(plan.placements.first)
        let setter = try #require(PDFTextSetter(font: nil, original: block.font))
        let width = try #require(PDFReflow.advance(
            of: placement.text, setter: setter, size: block.declaredSize, run: block.anchor
        )) * block.scale
        let matrix = placement.lineMatrix.concatenating(block.anchor.ctm)
        #expect(
            abs(matrix.tx + width / 2 - (frame.origin.x + frame.width / 2)) < 0.5,
            "the line is centred on \(matrix.tx + width / 2), the column on \(frame.origin.x + frame.width / 2)"
        )
        #expect(matrix.tx > block.penLeft + 1, "the line did not move at all")

        // A line asked for the alignment it already has is left where it is,
        // so opening a heading and closing it again writes nothing.
        var same = block.frame
        same.alignment = .left
        let unchanged = try #require(page.frame(for: block, typing: block.text, dragged: same))
        #expect(unchanged.matches(block.frame), "a heading left alone was given a column anyway")
    }

    /// The whole of it, written: a heading retyped into a sentence far too long
    /// for its line comes back as a paragraph of several, inside the column the
    /// page said it was in.
    @Test("A retyped single line is written back as a wrapped paragraph")
    func retypedSingleLineIsWrittenWrapped() throws {
        let page = try Self.named("narrow-column")
        let block = try #require(page.blocks.first { $0.text.hasPrefix("Field Notes") })
        let longer = Array(repeating: block.text, count: 6).joined(separator: " ")

        let frame = try #require(page.frame(for: block, typing: longer))
        let change = try #require(try PDFReflow.change(
            for: block, replacement: longer, frame: frame, font: nil, size: nil, color: nil
        ))
        let edited = try Self.applied(change, to: page)
        #expect(PageUnderTest.reopens(edited, pages: 1), "the wrapped file would not have been adopted")

        let after = try #require(PageUnderTest(data: edited, page: 0))
        let wrapped = try #require(
            after.blocks.first { $0.text.hasPrefix("Field Notes") },
            "the retyped heading is not on the page"
        )
        #expect(wrapped.lines.count > 1, "the sentence came back as one line after all")
        for line in wrapped.lines {
            #expect(
                line.penRight <= frame.origin.x + frame.width + 1,
                "a line reaches \(line.penRight), past the column's \(frame.origin.x + frame.width)"
            )
        }
    }

    // MARK: - A frame from a box drawn on the page

    /// The page the Add Text tool draws on, for the arithmetic that turns a
    /// dragged rectangle into a frame. No file is involved: the box arrives in
    /// page coordinates and the page is a rectangle.
    private static let letter = CGRect(x: 0, y: 0, width: 612, height: 792)

    @Test("A box dragged out is the column the text wraps to")
    func drawnBoxKeepsItsWidth() {
        let box = CGRect(x: 100, y: 400, width: 300, height: 80)
        let frame = PDFTextFrame.drawn(in: box, on: Self.letter, size: 12, ascent: 0.75)

        #expect(abs(frame.width - box.width) < 0.001)
        #expect(abs(frame.origin.x - box.minX) < 0.001)
        // The first baseline hangs an ascent below the top edge, so the line
        // sits in the box rather than above it.
        #expect(abs(frame.origin.y - (box.maxY - 9)) < 0.001)
        #expect(abs(frame.leading - 14.4) < 0.001)
        #expect(abs(frame.firstLineIndent) < 0.001)
    }

    /// A click is a box of no size at all, and no size is not a column anyone
    /// could type into.
    @Test("A click with no drag behind it gets a column to the page's margin")
    func clickedBoxRunsToTheMargin() {
        let click = CGPoint(x: 100, y: 500)
        let frame = PDFTextFrame.drawn(
            in: CGRect(origin: click, size: .zero), on: Self.letter, size: 12
        )
        #expect(abs(frame.origin.x - click.x) < 0.001)
        // To the half inch every page leaves at its right edge.
        #expect(abs(frame.width - (Self.letter.maxX - 36 - click.x)) < 0.001)

        // A drag too narrow to set a word in is answered the same way, rather
        // than by a column every line overflows.
        let pinched = PDFTextFrame.drawn(
            in: CGRect(x: click.x, y: click.y, width: 8, height: 40), on: Self.letter, size: 12
        )
        #expect(abs(pinched.width - frame.width) < 0.001)
    }

    /// Clicking at the very edge of the page still has to produce a column with
    /// a width, since everything downstream divides the text into it.
    @Test("A box at the page's edge still gets a width")
    func boxAtTheEdgeHasAWidth() {
        let frame = PDFTextFrame.drawn(
            in: CGRect(x: Self.letter.maxX - 12, y: 500, width: 0, height: 0),
            on: Self.letter, size: 12
        )
        #expect(frame.width >= 36)
        // And it is a width of page rather than of air: a column hanging off
        // the right edge is text written into the file and never seen.
        #expect(
            frame.origin.x + frame.width <= Self.letter.maxX,
            "the column runs \(frame.origin.x + frame.width - Self.letter.maxX) points past the paper"
        )
    }
}
