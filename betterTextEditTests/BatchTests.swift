import CoreGraphics
import Foundation
import Testing

/// Rewriting more than one paragraph in a single write.
///
/// The reason this is not a loop: each pass splices bytes into a container and
/// hands the result to the writer, so a second pass would aim its ranges at
/// bytes the first had already moved. Everything below is really one question —
/// do the splices still land where they were measured when there are several of
/// them.
@Suite("Batches")
struct BatchTests {
    /// A page with at least two paragraphs worth rewriting, and somewhere clear
    /// to send them.
    private struct Fixture {
        let subject: CorpusFile
        let page: PageUnderTest
        let index: Int
        let blocks: [PDFTextBlock]

        init?(_ subject: CorpusFile) {
            guard !subject.isDamaged else { return nil }
            for (index, page) in PageUnderTest.pages(of: subject.data).enumerated() {
                let usable = page.blocks.filter { block in
                    block.lines.count > 1
                        && PDFTextSetter(font: nil, original: block.font)?.canSet(
                            block.text.replacingOccurrences(of: "\n", with: "")
                        ) == true
                }
                guard usable.count >= 2 else { continue }
                self.subject = subject
                self.page = page
                self.index = index
                blocks = Array(usable.prefix(2))
                return
            }
            return nil
        }
    }

    private static var fixtures: [CorpusFile] { Corpus.editable }

    @Test("Something in the corpus has two paragraphs to rewrite at once")
    func haveAPageWithTwo() {
        #expect(Self.fixtures.contains { Fixture($0) != nil })
    }

    /// Both paragraphs are rewritten, and each says what it was given. If the
    /// second plan's ranges were measured against bytes the first had already
    /// replaced, this is where it shows.
    @Test("Two paragraphs rewritten in one write both take", arguments: fixtures)
    func twoAtOnce(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }

        var plans: [PDFReflowPlan] = []
        var wanted: [String] = []
        for block in fixture.blocks {
            guard let replacement = Retyping.longer(block.text),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let plan = try PDFReflow.plan(
                      for: block, replacement: replacement, font: nil, size: nil, color: nil
                  )
            else { continue }
            plans.append(plan)
            wanted.append(replacement.split(separator: " ").prefix(6).joined(separator: " "))
        }
        guard plans.count == 2 else { return }

        let edited = try PDFTextRewriter.apply(
            plans, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(
            PageUnderTest(data: edited, page: fixture.index),
            "\(subject.name): the file would not reparse after two edits"
        )

        let words = after.blocks.map(\.text).joined(separator: " ")
        for phrase in wanted {
            #expect(words.contains(phrase), "\(subject.name): “\(phrase)” is not on the page")
        }
    }

    /// One write, however many paragraphs. Two separate writes would append two
    /// revisions to the file and embed anything they had in common twice.
    @Test("A batch appends one revision, not one per paragraph", arguments: fixtures)
    func oneRevision(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }

        var plans: [PDFReflowPlan] = []
        for block in fixture.blocks {
            guard let replacement = Retyping.lastLineReversed(block),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let plan = try PDFReflow.plan(
                      for: block, replacement: replacement, font: nil, size: nil, color: nil
                  )
            else { continue }
            plans.append(plan)
        }
        guard plans.count == 2 else { return }

        let batched = try PDFTextRewriter.apply(
            plans, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data

        // One appended cross-reference section past the original's, not two.
        let original = String(decoding: fixture.subject.data, as: UTF8.self)
            .components(separatedBy: "startxref").count
        let after = String(decoding: batched, as: UTF8.self)
            .components(separatedBy: "startxref").count
        #expect(
            after == original + 1,
            "\(subject.name): the batch appended \(after - original) revisions"
        )
    }

    /// Rewriting the same paragraph twice in one batch is not a case to merge —
    /// it means something upstream handed the same block over twice, and
    /// splicing one edit into the middle of another would produce bytes that
    /// are not a content stream at all.
    @Test("The same paragraph twice in one batch is refused", arguments: fixtures.prefix(4))
    func conflictsAreRefused(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        let block = fixture.blocks[0]
        guard let replacement = Retyping.longer(block.text),
              PDFTextSetter(font: nil, original: block.font)?.canSet(
                  replacement.replacingOccurrences(of: "\n", with: "")
              ) == true,
              let plan = try PDFReflow.plan(
                  for: block, replacement: replacement, font: nil, size: nil, color: nil
              )
        else { return }

        #expect(throws: PDFTextRewriter.RewriteError.self) {
            try PDFTextRewriter.apply(
                [plan, plan], page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
            )
        }
    }

    @Test("A batch of nothing is refused", arguments: fixtures.prefix(1))
    func emptyBatchRefused(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }
        #expect(throws: (any Error).self) {
            try PDFTextRewriter.apply(
                [], page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
            )
        }
    }

    /// Moving two paragraphs together must leave every other run where it was —
    /// the same promise a single move makes, which is the one a shared writer
    /// is most likely to break.
    @Test("A batch disturbs no run outside the paragraphs in it", arguments: fixtures)
    func batchDisturbsNothingElse(_ subject: CorpusFile) throws {
        guard let fixture = Fixture(subject) else { return }

        var plans: [PDFReflowPlan] = []
        for block in fixture.blocks {
            guard let replacement = Retyping.lastLineReversed(block),
                  PDFTextSetter(font: nil, original: block.font)?.canSet(
                      replacement.replacingOccurrences(of: "\n", with: "")
                  ) == true,
                  let plan = try PDFReflow.plan(
                      for: block, replacement: replacement, font: nil, size: nil, color: nil
                  )
            else { continue }
            plans.append(plan)
        }
        guard plans.count == 2 else { return }

        let edited = try PDFTextRewriter.apply(
            plans, page: fixture.page.page, model: fixture.page.model, file: fixture.page.file
        ).data
        let after = try #require(PageUnderTest(data: edited, page: fixture.index))

        let touched = Set(fixture.blocks.flatMap(\.lines).flatMap(\.runs).map(\.id))
        let untouched = fixture.page.model.runs.filter { !touched.contains($0.id) }
        let landed = Set(after.model.runs.map { String(format: "%@|%.2f|%.2f", $0.text, $0.origin.x, $0.origin.y) })

        for run in untouched {
            let key = String(format: "%@|%.2f|%.2f", run.text, run.origin.x, run.origin.y)
            #expect(
                landed.contains(key),
                "\(subject.name): a batch of two moved “\(run.text.prefix(24))” as well"
            )
        }
    }
}
