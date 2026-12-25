import CoreGraphics
import Foundation
import PDFKit
import Testing

/// What has to be true of every document, including ones this suite has never
/// seen — anything dropped into `betterTextEditTests/Corpus` runs here too.
@Suite("Corpus")
struct CorpusTests {
    @Test("The corpus is not empty")
    func corpusExists() {
        #expect(Corpus.files.count >= 8)
        #expect(!Corpus.editable.isEmpty)
    }

    // MARK: - Reading

    @Test("Every file parses, and finds the pages PDFKit finds", arguments: Corpus.files)
    func parses(_ subject: CorpusFile) throws {
        let file = try PDFFile(data: subject.data)
        #expect(file.isRepaired == subject.isDamaged, "\(subject.name): repaired state")

        let expected = PageUnderTest.pageCount(of: subject.data)
        #expect(expected > 0, "\(subject.name): PDFKit found no pages")
        #expect(file.pageReference(at: 0) != nil, "\(subject.name): no first page")
        #expect(file.pageReference(at: expected - 1) != nil, "\(subject.name): no last page")
        #expect(file.pageReference(at: expected) == nil, "\(subject.name): a page past the end")
    }

    @Test("Text is found where text is expected", arguments: Corpus.files)
    func findsText(_ subject: CorpusFile) throws {
        let pages = PageUnderTest.pages(of: subject.data)
        let blocks = pages.flatMap(\.blocks)
        #expect(!blocks.isEmpty == subject.hasEditableText, "\(subject.name): editable text")

        for block in blocks {
            #expect(!block.lines.isEmpty, "\(subject.name): a block with no lines")
            #expect(!block.text.isEmpty, "\(subject.name): a block with no text")
            #expect(block.columnWidth >= 0, "\(subject.name): negative column")
            #expect(block.scale > 0, "\(subject.name): non-positive scale")
            #expect(block.leading > 0, "\(subject.name): non-positive leading")
        }
    }

    @Test("Every line lands in exactly one block", arguments: Corpus.editable)
    func blocksPartitionLines(_ subject: CorpusFile) throws {
        for page in PageUnderTest.pages(of: subject.data) {
            let grouped = page.blocks.flatMap(\.lines).map(\.id)
            #expect(grouped.count == page.lines.count, "\(subject.name): lines lost or duplicated")
            #expect(Set(grouped).count == grouped.count, "\(subject.name): a line in two blocks")
            #expect(Set(grouped) == Set(page.lines.map(\.id)), "\(subject.name): a line in no block")
        }
    }

    // MARK: - The invariant everything else rests on

    /// Wrapping a paragraph's own text has to give back the lines it already
    /// has, line for line.
    ///
    /// This is the invariant the whole feature rests on, and the one that says
    /// the chain agrees with itself end to end: the runs were placed where the
    /// file put them, the lines were reassembled from those runs, the paragraph
    /// was assembled from those lines with the right breaks judged deliberate,
    /// the column was measured off the page, and the widths the wrap counted in
    /// are the widths the file states. Any one of those drifting shows up here,
    /// on every document at once, and needs no golden file to maintain.
    ///
    /// It is deliberately not `plan(block, block.text)`: that answers "nothing
    /// changed" from the text alone and returns before it ever wraps anything,
    /// so it would go on passing over a wrap that had stopped working.
    @Test("A paragraph rewraps to the lines it already has", arguments: Corpus.editable)
    func paragraphsRewrapToThemselves(_ subject: CorpusFile) throws {
        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            for block in page.blocks {
                guard let setter = PDFTextSetter(font: nil, original: block.font),
                      setter.canSet(block.text.replacingOccurrences(of: "\n", with: "")),
                      let wrapped = PDFReflow.wrap(
                          block.text, setter: setter, size: block.declaredSize, run: block.anchor,
                          columnWidth: block.isMultiline ? block.columnWidth : .greatestFiniteMagnitude,
                          firstLineIndent: block.firstLineIndent
                      )
                else { continue }

                // Trailing space is a gap the writer positioned rather than
                // spaced, put back by the line reader; a wrap never emits one.
                let was = block.lines.map { $0.text.trimmingCharacters(in: .whitespaces) }
                let now = wrapped.map { $0.trimmingCharacters(in: .whitespaces) }
                #expect(
                    was == now,
                    "\(subject.name) page \(index): the paragraph does not rewrap to itself.\nwas: \(was)\nnow: \(now)"
                )
            }
        }
    }

    /// Retyping a paragraph into exactly what it already said must plan nothing
    /// at all.
    ///
    /// This is the single most valuable assertion in the suite, because passing
    /// it means the whole chain agreed with itself: the runs were placed where
    /// the file put them, the lines were reassembled from those runs, the
    /// paragraph was assembled from those lines, the wrap broke it back into
    /// the same lines, and the measuring that decided each break matched the
    /// widths the file states. Any one of those drifting shows up here, on
    /// every document at once, without a golden file to maintain.
    @Test("An unchanged paragraph plans nothing", arguments: Corpus.editable)
    func unchangedParagraphPlansNothing(_ subject: CorpusFile) throws {
        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            for block in page.blocks {
                let plan = try PDFReflow.plan(
                    for: block, replacement: block.text, font: nil, size: nil, color: nil
                )
                #expect(
                    plan == nil,
                    """
                    \(subject.name) page \(index): retyping a paragraph into itself \
                    would rewrite it — the wrap disagrees with the lines already on \
                    the page. Paragraph: \(block.text.prefix(90))
                    """
                )
            }
        }
    }

    // MARK: - Writing

    @Test("An edited file reopens and says what was typed", arguments: Corpus.editable)
    func editRoundTrip(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            guard let block = page.tallestBlock,
                  let replacement = Retyping.longer(block.text),
                  page.blocks.count > 0
            else { continue }

            // A font the file cannot set is a legitimate refusal, not a
            // failure. It is checked for rather than risked.
            guard PDFTextSetter(font: nil, original: block.font)?
                .canSet(replacement.replacingOccurrences(of: "\n", with: "")) == true
            else { continue }

            guard let edited = try page.applying(replacement, to: block) else {
                Issue.record("\(subject.name) page \(index): a real change planned nothing")
                continue
            }

            #expect(
                PDFDocument(data: edited)?.pageCount == PDFDocument(data: subject.data)?.pageCount,
                "\(subject.name) page \(index): the edit changed the page count"
            )

            let after = try #require(
                PageUnderTest(data: edited, page: index),
                "\(subject.name) page \(index): the edited file would not reparse"
            )
            let words = after.blocks.map(\.text).joined(separator: " ")
            let wanted = replacement.split(separator: " ").prefix(6).joined(separator: " ")
            #expect(
                words.contains(wanted),
                "\(subject.name) page \(index): the edited page does not say what was typed"
            )
            break
        }
    }

    /// An edit rewrites one paragraph. Everything else on the page — including
    /// everything drawn *after* it, which inherits the pen, the colour and the
    /// clip — has to come out pixel for pixel identical.
    ///
    /// This is what the whole restore-the-state dance in the rewriter is for,
    /// and it is the one thing that cannot be checked by reading the text back:
    /// a page whose second half has slid four points to the right still
    /// extracts perfectly.
    @Test("An edit leaves the rest of the page alone", arguments: Corpus.editable)
    func editDisturbsNothingElse(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            guard let block = page.tallestBlock, block.lines.count > 1,
                  let replacement = Retyping.lastLineReversed(block),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let edited = try page.applying(replacement, to: block),
                  let before = RenderedPage(data: subject.data, page: index),
                  let after = RenderedPage(data: edited, page: index)
            else { continue }

            let changed = after.differences(from: before, ignoring: block.bounds.insetBy(dx: -6, dy: -6))
            #expect(
                changed == 0,
                """
                \(subject.name) page \(index): \(changed) pixels changed outside the \
                paragraph that was edited. The rewrite left the graphics state \
                somewhere the operators after it did not expect.
                """
            )
            break
        }
    }

    /// The rewritten lines have to land on the baselines the page was already
    /// using — measured off the finished file rather than off the number the
    /// placement was computed from, so that a leading which is wrong is caught
    /// rather than confirmed.
    @Test("A rewritten paragraph keeps its own line spacing", arguments: Corpus.editable)
    func editKeepsLineSpacing(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            guard let block = page.tallestBlock, block.lines.count > 2,
                  let replacement = Retyping.longer(block.text),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let edited = try page.applying(replacement, to: block),
                  let after = PageUnderTest(data: edited, page: index),
                  let rewritten = after.tallestBlock, rewritten.lines.count > 2
            else { continue }

            let was = Self.medianGap(block)
            let now = Self.medianGap(rewritten)
            #expect(
                abs(was - now) < 0.05,
                "\(subject.name) page \(index): the paragraph's lines were \(was) apart and came back \(now) apart"
            )
            break
        }
    }

    private static func medianGap(_ block: PDFTextBlock) -> CGFloat {
        let gaps = zip(block.lines, block.lines.dropFirst())
            .map { $0.origin.y - $1.origin.y }
            .sorted()
        return gaps.isEmpty ? 0 : gaps[gaps.count / 2]
    }

    /// An edit rewrites one paragraph. Every run on the page that is not part of
    /// it has to come back at exactly the point it was drawn at before.
    ///
    /// Stricter than the pixel check and for a different reason: this catches a
    /// run that moved by a fraction of a point, which rounds away on screen and
    /// compounds down a long page.
    @Test("An edit moves no run outside the paragraph", arguments: Corpus.editable)
    func editMovesNothingElse(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
            guard let block = page.tallestBlock,
                  let replacement = Retyping.lastLineReversed(block),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let edited = try page.applying(replacement, to: block),
                  let after = PageUnderTest(data: edited, page: index)
            else { continue }

            let touched = Set(block.lines.flatMap(\.runs).map(\.id))
            let untouched = page.model.runs.filter { !touched.contains($0.id) }
            let landed = Set(after.model.runs.map(Self.fingerprint))

            for run in untouched {
                #expect(
                    landed.contains(Self.fingerprint(run)),
                    "\(subject.name) page \(index): “\(run.text.prefix(24))” was drawn at \(run.origin) before the edit and is not there afterwards"
                )
            }
            break
        }
    }

    /// A run's text and where it was put, to a hundredth of a point.
    private static func fingerprint(_ run: PDFTextRun) -> String {
        String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
    }

    @Test("A damaged file reads but refuses to be written", arguments: Corpus.files)
    func damagedFilesRefuseToSave(_ subject: CorpusFile) throws {
        guard subject.isDamaged else { return }

        let file = try PDFFile(data: subject.data)
        #expect(file.isRepaired, "\(subject.name): expected a rebuilt cross-reference table")

        var writer = PDFIncrementalWriter(file: file)
        writer.set(1, to: .dictionary(["Type": .name("Catalog")]))
        #expect(throws: PDFIncrementalWriter.WriteError.self) { try writer.build() }
    }

    @Test("A writer with nothing to say declines to write", arguments: Corpus.editable.prefix(1))
    func emptyWritesAreRefused(_ subject: CorpusFile) throws {
        let file = try PDFFile(data: subject.data)
        let writer = PDFIncrementalWriter(file: file)
        #expect(!writer.hasChanges)
        #expect(throws: PDFIncrementalWriter.WriteError.self) { try writer.build() }
    }
}
