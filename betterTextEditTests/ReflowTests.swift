import CoreGraphics
import Foundation
import Testing

/// The wrap, and the plan it feeds.
///
/// These run against real pages rather than a synthetic font, because the whole
/// difficulty of wrapping a PDF's text is that the widths come from the file
/// rather than from the system. A test with a made-up metric would agree with
/// itself and prove nothing.
@Suite("Reflow")
struct ReflowTests {
    /// A page with a paragraph on it, and the pieces needed to wrap against it.
    private struct Fixture {
        let block: PDFTextBlock
        let setter: PDFTextSetter
        let page: PageUnderTest

        init?(_ subject: CorpusFile) {
            guard let page = PageUnderTest.pages(of: subject.data).first,
                  let block = page.tallestBlock, block.lines.count > 1,
                  let setter = PDFTextSetter(font: nil, original: block.font)
            else { return nil }
            self.page = page
            self.block = block
            self.setter = setter
        }

        func advance(_ text: some StringProtocol) -> CGFloat? {
            PDFReflow.advance(of: text, setter: setter, size: block.declaredSize, run: block.anchor)
        }

        func wrap(_ text: String) -> [String]? {
            PDFReflow.wrap(
                text, setter: setter, size: block.declaredSize, run: block.anchor,
                columnWidth: block.columnWidth, firstLineIndent: block.firstLineIndent
            )
        }
    }

    private static var fixtures: [(CorpusFile, Bool)] {
        Corpus.editable.map { ($0, Fixture($0) != nil) }
    }

    @Test("At least one paragraph is wrappable")
    func haveSomethingToWrapAgainst() {
        #expect(Corpus.editable.contains { Fixture($0) != nil })
    }

    // MARK: - What a wrap must never do

    @Test("Wrapping keeps every word, in order", arguments: Corpus.editable)
    func wrapPreservesWords(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let source = fixture.block.text
        let wrapped = try #require(fixture.wrap(source), "\(subject.name): would not wrap")

        // Hyphens are break opportunities, so a word split at one comes back as
        // two lines whose join is seamless — which is why the comparison is of
        // words in a joined string rather than of the lines themselves.
        let before = source.split(whereSeparator: \.isWhitespace)
        let after = wrapped.joined(separator: " ").split(whereSeparator: \.isWhitespace)
        #expect(before == after, "\(subject.name): wrapping changed the words")
    }

    @Test("Every wrapped line fits the column", arguments: Corpus.editable)
    func wrappedLinesFit(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let wrapped = try #require(fixture.wrap(fixture.block.text))
        let column = fixture.block.columnWidth

        for (index, line) in wrapped.enumerated() {
            // A word longer than the column has nowhere to go, and a line of
            // one word is allowed to overhang rather than be left empty.
            guard line.split(separator: " ").count > 1 else { continue }
            let indent = index == 0 ? max(0, fixture.block.firstLineIndent) : 0
            let width = try #require(fixture.advance(line))
            #expect(
                width <= column - indent + 0.5,
                "\(subject.name) line \(index): \(width) wide in a \(column - indent) column"
            )
        }
    }

    @Test("A line break the user typed survives the wrap", arguments: Corpus.editable)
    func hardBreaksSurvive(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let wrapped = try #require(fixture.wrap("one\ntwo\nthree"))
        #expect(wrapped.count >= 3, "\(subject.name): typed breaks were swallowed")
        #expect(wrapped.prefix(3) == ["one", "two", "three"])
    }

    @Test("Empty text still occupies a line", arguments: Corpus.editable.prefix(1))
    func emptyWraps(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        #expect(fixture.wrap("") == [""])
    }

    @Test("More words never means fewer lines", arguments: Corpus.editable)
    func growingNeverShrinks(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let short = try #require(fixture.wrap(fixture.block.text))
        guard let longer = Retyping.longer(fixture.block.text),
              let grown = fixture.wrap(longer)
        else { return }
        #expect(grown.count >= short.count, "\(subject.name): adding a word lost a line")
    }

    // MARK: - What a plan must say

    @Test("A plan places one line per wrapped line, at the paragraph's leading", arguments: Corpus.editable)
    func planPlacesLines(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let fixture = Fixture(subject) else { return }
        let block = fixture.block
        guard let replacement = Retyping.longer(block.text),
              fixture.setter.canSet(replacement.replacingOccurrences(of: "\n", with: ""))
        else { return }

        let planned = try PDFReflow.plan(
            for: block, replacement: replacement, font: nil, size: nil, color: nil
        )
        let plan = try #require(planned, "\(subject.name): a longer paragraph planned nothing")

        #expect(!plan.placements.isEmpty)
        #expect(plan.anchor.container == block.container)

        // Consecutive placements step down by the same amount, and downwards.
        //
        // Deliberately not compared against `block.leading`: that is the number
        // the placement was computed from, so the two agree by construction and
        // would go on agreeing if it were wrong. Whether the spacing is *right*
        // is settled by reading it back off the finished page, in
        // `CorpusTests.editKeepsLineSpacing`.
        let steps = zip(plan.placements, plan.placements.dropFirst())
            .map { $0.lineMatrix.ty - $1.lineMatrix.ty }
        for step in steps {
            #expect(step > 0, "\(subject.name): a rewritten line was placed above the one before it")
            #expect(
                abs(step - steps[0]) < 0.001,
                "\(subject.name): the rewritten lines are not evenly spaced"
            )
        }

        // The anchor is never blanked — it is what carries the new text.
        #expect(!plan.emptied.contains { $0.id == plan.anchor.id })
    }

    /// Editing only the last line of a paragraph must leave the lines above it
    /// untouched — not rewritten identically, but not written at all. Those
    /// lines keep the per-pair kerning the original writer chose, which a
    /// rewrite from font metrics alone can never put back.
    @Test("An edit confined to the last line rewrites only the last line", arguments: Corpus.editable)
    func lastLineEditKeepsThePrefix(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let fixture = Fixture(subject) else { return }
        let block = fixture.block
        guard block.lines.count > 1,
              let replacement = Retyping.lastLineReversed(block),
              fixture.setter.canSet(replacement.replacingOccurrences(of: "\n", with: ""))
        else { return }

        let planned = try PDFReflow.plan(
            for: block, replacement: replacement, font: nil, size: nil, color: nil
        )
        let plan = try #require(planned)
        #expect(
            plan.placements.count == 1,
            "\(subject.name): \(plan.placements.count) lines rewritten for a one-line change"
        )
        #expect(plan.overflow == 0, "\(subject.name): a same-width change grew the paragraph")
    }

    // MARK: - The column a single line never had

    /// A page with a paragraph of one line on it, and a sentence far too long
    /// for the room that line takes up.
    ///
    /// The sentence is the line's own words several times over. A font in a PDF
    /// is nearly always a subset of what its page already used, so an invented
    /// one would be refused for a missing glyph — correct behaviour, and
    /// nothing to do with wrapping.
    private struct Single {
        let page: PageUnderTest
        let block: PDFTextBlock
        let longer: String

        init?(_ subject: CorpusFile) {
            guard !subject.isDamaged else { return nil }
            for page in PageUnderTest.pages(of: subject.data) {
                for block in page.blocks
                where !block.isMultiline && abs(block.anchor.angle) < 0.02 {
                    let longer = Array(repeating: block.text, count: 6).joined(separator: " ")
                    guard PDFTextSetter(font: nil, original: block.font)?.canSet(longer) == true
                    else { continue }
                    self.page = page
                    self.block = block
                    self.longer = longer
                    return
                }
            }
            return nil
        }
    }

    @Test("Somewhere in the corpus is a paragraph of one line")
    func haveASingleLineToRetype() {
        #expect(Corpus.editable.contains { Single($0) != nil })
    }

    /// The failure this exists for: a short line retyped into a long sentence
    /// used to come back as one line running off the page, because a paragraph
    /// of one line states no column for the wrap to break against.
    @Test("A sentence too long for a single line wraps into an inferred column", arguments: Corpus.editable)
    func singleLineGainsAColumn(_ subject: CorpusFile) throws {
        guard let fixture = Single(subject) else { return }
        let block = fixture.block

        let frame = try #require(
            fixture.page.frame(for: block, typing: fixture.longer),
            "\(subject.name): a sentence six times too long for the line was given no column"
        )
        #expect(frame.width > block.frame.width, "\(subject.name): the column did not widen")
        #expect(
            frame.origin.x + frame.width <= fixture.page.model.cropBox.maxX + 0.5,
            "\(subject.name): the inferred column runs off the page"
        )

        let plan = try #require(try PDFReflow.plan(
            for: block, replacement: fixture.longer, frame: frame, font: nil, size: nil, color: nil
        ))
        #expect(
            plan.placements.count > 1,
            "\(subject.name): six times the text was still set as one line"
        )

        let setter = try #require(PDFTextSetter(font: nil, original: block.font))
        let column = frame.width / block.scale
        for placement in plan.placements where placement.text.split(separator: " ").count > 1 {
            let width = try #require(PDFReflow.advance(
                of: placement.text, setter: setter, size: block.declaredSize, run: block.anchor
            ))
            #expect(
                width <= column + 0.5,
                "\(subject.name): a line came back \(width) wide in a \(column) column"
            )
        }
    }

    /// Inferring a width is inventing a frame the user never asked for, so it
    /// must not happen to text that fits the line it is already on. Otherwise
    /// retyping a paragraph into itself would be a move, and a move is a
    /// revision written into the file for a change nobody made.
    @Test("Retyping a single line into itself infers nothing", arguments: Corpus.editable)
    func identicalRetypeInfersNothing(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }
        for page in PageUnderTest.pages(of: subject.data) {
            for block in page.blocks where !block.isMultiline {
                let frame = page.frame(for: block, typing: block.text)
                #expect(frame == nil, "\(subject.name): retyping a line into itself widened its column")
                #expect(
                    try PDFReflow.change(
                        for: block, replacement: block.text, frame: frame,
                        font: nil, size: nil, color: nil
                    ) == nil,
                    "\(subject.name): retyping a line into itself wrote a revision"
                )
            }
        }
    }

    /// A paragraph of more than one line was wrapped to a real column and says
    /// so itself. Guessing at one for it would rewrap the page's prose to a
    /// width its writer never chose.
    @Test("A paragraph of more than one line keeps the width it states", arguments: Corpus.editable)
    func multilineWidthIsNotSecondGuessed(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }
        for page in PageUnderTest.pages(of: subject.data) {
            for block in page.blocks where block.isMultiline {
                let longer = Array(repeating: block.text, count: 4).joined(separator: " ")
                #expect(
                    page.frame(for: block, typing: longer) == nil,
                    "\(subject.name): a paragraph with a column of its own had another inferred for it"
                )
            }
        }
    }

    @Test("A paragraph rewritten shorter blanks the lines it no longer needs", arguments: Corpus.editable)
    func shrinkingBlanksTheRest(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let fixture = Fixture(subject) else { return }
        let block = fixture.block
        guard block.lines.count > 1,
              let first = block.text.split(separator: " ").first,
              fixture.setter.canSet(first)
        else { return }

        let planned = try PDFReflow.plan(
            for: block, replacement: String(first), font: nil, size: nil, color: nil
        )
        let plan = try #require(planned)
        #expect(plan.placements.count == 1)
        // Every run of every line after the anchor has to be emptied, or the
        // words that used to be there are still on the page.
        let expected = block.lines.flatMap(\.runs).count - 1
        #expect(plan.emptied.count == expected, "\(subject.name): \(plan.emptied.count) of \(expected) blanked")
    }
}
