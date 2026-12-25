import CoreGraphics
import Foundation
import Testing

/// Finding a phrase and writing another one in its place.
///
/// The difficulty is not the writing — the engine has been able to retype a
/// paragraph for a long time. It is knowing which of the phrases a reader can
/// see are phrases this engine may touch. A match is only replaceable where it
/// lies inside a paragraph the engine reconstructed and trusts, and everything
/// below is really one question: does what it says it did match what it did.
@Suite("Replacing")
struct ReplaceTests {
    // MARK: - Pages built to be replaced in

    /// Two paragraphs on one page and one on another, all saying the same word,
    /// so that a replace-all has to reach across paragraphs and across pages.
    ///
    /// Base-14 Helvetica, because the point here is the counting and the
    /// batching rather than what a subset font can spell.
    private static func repeated() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (The signal reached the station at dawn and the station) Tj
            T*
            (sent the signal onward to the northern relay before noon.) Tj
            ET
            BT
            /F1 12 Tf
            14 TL
            72 600 Td
            (A second paragraph also mentions the signal, and the signal) Tj
            T*
            (is what the whole document is about from beginning to end.) Tj
            ET
            """),
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (The signal arrives on the second page as well, so that a) Tj
            T*
            (replace stopping at the first page is one that missed some.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// One word three ways, so that "match case" has something to be right or
    /// wrong about.
    private static func cased() -> Data {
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
            (Signal and signal and SIGNAL are three ways of writing it.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page whose font states no way back from a code to a character: no
    /// `/ToUnicode`, no `/Encoding`, and a descriptor whose flags say symbolic.
    ///
    /// The text still reads, because the codes happen to be ASCII, which is
    /// exactly what makes it the case worth testing: a match can be found in it
    /// and must not be written into it. What went in could not be checked
    /// against what was meant.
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
            (The signal is set in a font) Tj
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

    /// Two paragraphs far enough apart that nothing groups them, with a phrase
    /// that reads across the gap between them.
    private static func apart() -> Data {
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
            (The end of the first) Tj
            ET
            BT
            /F1 12 Tf
            72 600 Td
            (paragraph is somewhere else entirely.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// Two paragraphs, each drawn as two runs with a gap between them rather
    /// than a space, and no space character anywhere on the page.
    ///
    /// The line reader puts a space back where the writer positioned one, and
    /// that space has no glyph behind it — so an occurrence made of nothing
    /// else is one the engine found and cannot place. It is the one hit a page
    /// can offer that has no position at all.
    private static func positioned() -> Data {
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
            (Northern) Tj
            57 0 Td
            (relay) Tj
            ET
            BT
            /F1 12 Tf
            72 400 Td
            (Southern) Tj
            58 0 Td
            (station) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    // MARK: - One occurrence

    @Test("The fixture has the occurrences the rest of these count on")
    func fixtureIsWhatItSaysItIs() throws {
        let data = Self.repeated()
        #expect(PageUnderTest.pageCount(of: data) == 2)

        let first = try #require(PageUnderTest(data: data, page: 0))
        #expect(first.blocks.count == 2, "the first page is meant to hold two paragraphs")

        let found = PDFReplace.occurrences(
            of: "signal", on: 0, in: first.model, matchingCase: false
        )
        #expect(found.count == 4, "the first page is meant to say it four times")
        #expect(
            found.filter(\.isReplaceable).count == found.count,
            "every one of them is meant to be rewritable"
        )
    }

    /// The one match the bar has highlighted, and nothing else on the page.
    ///
    /// Which one it is arrives as a box rather than as an index, so this is also
    /// the test that the engine can name an occurrence by where its glyphs
    /// landed — the whole basis of not going through PDFKit's idea of the page.
    @Test("Replacing one occurrence leaves the others alone")
    func replacingOne() throws {
        let data = Self.repeated()
        let file = try PDFFile(data: data)
        let page = try #require(PageUnderTest(data: data, page: 0))

        let found = PDFReplace.occurrences(of: "signal", on: 0, in: page.model, matchingCase: false)
        let wanted = try #require(found.count == 4 ? found[2] : nil, "the fixture changed under this")
        #expect(!wanted.bounds.isNull, "the occurrence could not be placed on the page")

        let outcome = try PDFReplace.one(
            of: "signal", with: "beacon", matchingCase: false,
            near: wanted.bounds, onPage: 0, in: file
        )
        #expect(outcome.replaced == 1)
        #expect(outcome.refusedCount == 0)

        let edited = try #require(outcome.data, "replacing one occurrence wrote nothing")
        #expect(PageUnderTest.reopens(edited, pages: 2))

        let after = try #require(PageUnderTest(data: edited, page: 0), "the page would not reparse")
        let words = Self.words(of: after)
        #expect(
            words.contains("mentions the beacon, and the signal"),
            "the third occurrence is not the one that changed: “\(words)”"
        )
        #expect(
            Self.count(of: "signal", in: words) == 3,
            "one replacement changed more than one occurrence"
        )
    }

    /// Two occurrences in one paragraph become one rewritten paragraph. Written
    /// as two, they would be two splices at the same operator, which the writer
    /// refuses outright — and rightly, since the second would be measured
    /// against bytes the first had moved.
    @Test("Several occurrences in one paragraph are one rewrite")
    func severalInOneParagraph() throws {
        let data = Self.repeated()
        let file = try PDFFile(data: data)

        let outcome = try PDFReplace.all(
            of: "signal", with: "beacon", matchingCase: false, in: file
        )
        #expect(outcome.replaced == 5, "the document says it five times")
        #expect(outcome.refusedCount == 0)

        let edited = try #require(outcome.data)
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let words = Self.words(of: after)
        #expect(Self.count(of: "beacon", in: words) == 4, "the first page says it four times")
        #expect(Self.count(of: "signal", in: words) == 0, "“signal” survived on the first page")
    }

    // MARK: - Everywhere at once

    /// The whole of a replace-all, and the promise that makes it one thing the
    /// user can undo: every paragraph on every page, in a single write.
    @Test("Replace all crosses paragraphs and pages in one revision")
    func replacingEverything() throws {
        let data = Self.repeated()
        let file = try PDFFile(data: data)

        let outcome = try PDFReplace.all(
            of: "signal", with: "beacon", matchingCase: false, in: file
        )
        let edited = try #require(outcome.data, "replacing everything wrote nothing")
        #expect(PageUnderTest.reopens(edited, pages: 2))

        for index in 0 ..< 2 {
            let after = try #require(
                PageUnderTest(data: edited, page: index), "page \(index + 1) would not reparse"
            )
            let words = Self.words(of: after)
            #expect(!words.contains("signal"), "“signal” survived on page \(index + 1)")
            #expect(words.contains("beacon"), "“beacon” never arrived on page \(index + 1)")
        }

        // Both paragraphs of the first page, said back in full, so that "the
        // page contains the word" cannot pass on a page that lost a line.
        let first = try #require(PageUnderTest(data: edited, page: 0))
        let words = Self.words(of: first)
        #expect(words.contains("The beacon reached the station at dawn"))
        #expect(words.contains("sent the beacon onward to the northern relay"))
        #expect(words.contains("also mentions the beacon, and the beacon"))

        // One appended cross-reference section past the original's, not one per
        // paragraph and not one per page.
        let before = String(decoding: data, as: UTF8.self).components(separatedBy: "startxref").count
        let count = String(decoding: edited, as: UTF8.self).components(separatedBy: "startxref").count
        #expect(count == before + 1, "a replace-all appended \(count - before) revisions")
    }

    @Test("A replace-all that finds nothing writes nothing")
    func nothingToReplace() throws {
        let file = try PDFFile(data: Self.repeated())
        let outcome = try PDFReplace.all(
            of: "semaphore", with: "beacon", matchingCase: false, in: file
        )
        #expect(outcome.data == nil)
        #expect(outcome.found == 0)
    }

    // MARK: - Case

    @Test("Match case is honoured", arguments: [(true, 1), (false, 3)])
    func caseSensitivity(_ matchingCase: Bool, _ expected: Int) throws {
        let data = Self.cased()
        let page = try #require(PageUnderTest(data: data, page: 0))
        let found = PDFReplace.occurrences(
            of: "Signal", on: 0, in: page.model, matchingCase: matchingCase
        )
        #expect(
            found.count == expected,
            "looking for “Signal” \(matchingCase ? "with" : "without") case found \(found.count)"
        )
    }

    /// The two spellings the case-sensitive search left alone are still on the
    /// page afterwards, which is the half a count alone would not prove.
    @Test("A case-sensitive replace touches only the spelling asked for")
    func caseSensitiveReplace() throws {
        let file = try PDFFile(data: Self.cased())
        let outcome = try PDFReplace.all(
            of: "Signal", with: "Beacon", matchingCase: true, in: file
        )
        #expect(outcome.replaced == 1)

        let edited = try #require(outcome.data)
        let after = try #require(PageUnderTest(data: edited, page: 0))
        let words = Self.words(of: after)
        #expect(words.contains("Beacon and signal and SIGNAL"), "the page now reads “\(words)”")
    }

    // MARK: - What it will not do

    /// The case the honesty is for. The phrase is on the page, a reader can see
    /// it, and the font it is set in says nothing about its own codes — so it is
    /// counted, refused, and not quietly passed over.
    @Test("An occurrence in a font that says nothing about its codes is refused")
    func refusingUntrustedText() throws {
        let data = Self.unmappedFont()
        let page = try #require(PageUnderTest(data: data, page: 0), "the fixture would not parse")
        let block = try #require(page.unfilteredBlocks.first, "the fixture has no paragraph on it")
        #expect(!block.font.hasReliableUnicode, "the fixture's font states a mapping after all")
        #expect(page.blocks.isEmpty, "the editor offers a paragraph it could not retype")

        let found = PDFReplace.occurrences(of: "signal", on: 0, in: page.model, matchingCase: false)
        #expect(found.count == 1, "the phrase was not found in text the editor does not offer")
        #expect(found.first?.refusal == .untrustedText)

        let file = try PDFFile(data: data)
        let outcome = try PDFReplace.all(
            of: "signal", with: "beacon", matchingCase: false, in: file
        )
        #expect(outcome.replaced == 0)
        #expect(outcome.refused[.untrustedText] == 1)
        #expect(outcome.data == nil, "a refused replacement wrote a revision anyway")
        #expect(outcome.found == 1, "the refused match was left out of the count")
    }

    /// A phrase that reads across the gap between two paragraphs. It is on the
    /// page and a reader would call it a match, and a rewrite is of one
    /// paragraph rewrapped to one column — so it is found, counted, and turned
    /// down, rather than left out of the search so nobody has to mention it.
    @Test("A phrase lying across two paragraphs is counted and refused")
    func refusingWhatSpansParagraphs() throws {
        let data = Self.apart()
        let page = try #require(PageUnderTest(data: data, page: 0))
        #expect(page.blocks.count == 2, "the fixture is meant to be two paragraphs")

        let found = PDFReplace.occurrences(
            of: "first paragraph", on: 0, in: page.model, matchingCase: false
        )
        #expect(found.count == 1, "the phrase was not found across the gap")
        #expect(found.first?.refusal == .spansBlocks)

        let file = try PDFFile(data: data)
        let outcome = try PDFReplace.all(
            of: "first paragraph", with: "second paragraph", matchingCase: false, in: file
        )
        #expect(outcome.replaced == 0)
        #expect(outcome.refused[.spansBlocks] == 1)
        #expect(outcome.data == nil, "a phrase across two paragraphs was written anyway")
    }

    /// A replacement the paragraph's own face has no glyph for. Nearly every
    /// font in a PDF is a subset carrying only what the page already used, so
    /// this is the ordinary way for a replace to be turned down rather than an
    /// exotic one.
    @Test("A replacement the font cannot spell is refused, not written", arguments: Corpus.editable)
    func refusingWhatTheFontCannotSpell(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0),
              let block = page.tallestBlock,
              let setter = PDFTextSetter(font: nil, original: block.font),
              let word = Self.word(in: block)
        else { return }

        guard let missing = Self.unspellable(by: setter) else { return }

        let file = try PDFFile(data: subject.data)
        let outcome = try PDFReplace.all(
            of: word, with: String(missing), matchingCase: false, in: file
        )
        #expect(outcome.replaced == 0, "\(subject.name): a glyph the font hasn’t got was written")
        #expect(outcome.refusedCount > 0, "\(subject.name): the refusal went uncounted")
        #expect(outcome.data == nil, "\(subject.name): a refused replacement wrote a revision")
    }

    /// The promise `one` makes: the occurrence it rewrites is the one the bar
    /// has highlighted, or none of them. A page where nothing can be placed is
    /// a page where the highlight names nothing, and rewriting the first
    /// occurrence instead would edit a paragraph the user never pointed at.
    @Test("An occurrence the engine cannot place is refused, not swapped for another")
    func refusingWhatItCannotPlace() throws {
        let data = Self.positioned()
        let file = try PDFFile(data: data)
        let page = try #require(PageUnderTest(data: data, page: 0))
        #expect(page.blocks.count == 2, "the fixture is meant to be two paragraphs")

        let found = PDFReplace.occurrences(of: " ", on: 0, in: page.model, matchingCase: false)
        let placed = found.filter { !$0.bounds.isNull }
        #expect(found.count > 1, "the fixture offers one hit, so naming the wrong one is impossible")
        #expect(
            placed.isEmpty,
            "the fixture's spaces were placed after all, so nothing here is being tested"
        )

        // The highlight is over the second paragraph.
        let second = try #require(page.blocks.last)
        let outcome = try PDFReplace.one(
            of: " ", with: "-", matchingCase: false, near: second.bounds, onPage: 0, in: file
        )
        #expect(outcome.replaced == 0)
        #expect(outcome.refusedCount == 1, "the refusal was never reported")
        #expect(outcome.refused[.cannotPlace] == 1, "refused, but not for the reason it was")
        #expect(outcome.data == nil, "a match that could not be placed was answered by rewriting one")

        let after = try #require(PageUnderTest(data: outcome.data ?? data, page: 0))
        #expect(
            Self.words(of: after).contains("Northern relay"),
            "a paragraph nobody pointed at was rewritten"
        )
    }

    /// A round that finds its phrase already reading the way it was going to be
    /// written. Nothing is rewritten, no bytes are produced and the undo stack
    /// does not move — so nothing may be reported as replaced either.
    @Test("An occurrence that already reads as the replacement is not counted as rewritten")
    func settledIsNotReplaced() throws {
        let file = try PDFFile(data: Self.repeated())
        let outcome = try PDFReplace.all(
            of: "SIGNAL", with: "signal", matchingCase: false, in: file
        )
        #expect(outcome.data == nil, "bytes were written for a replacement that changes nothing")
        #expect(outcome.replaced == 0, "\(outcome.replaced) occurrences were reported as rewritten")
        #expect(outcome.settled == 5, "the document says it five times")
        #expect(outcome.found == 5, "the occurrences went uncounted altogether")
        #expect(outcome.refusedCount == 0)
    }

    // MARK: - Growing

    /// A replacement longer than what it replaced, in a paragraph that was
    /// wrapped to a column. The rewrap is reflow's, not this feature's — the
    /// point is that a replace goes through it rather than around it.
    @Test("A longer replacement rewraps the paragraph it lands in")
    func rewrapping() throws {
        let data = Self.repeated()
        let file = try PDFFile(data: data)
        let page = try #require(PageUnderTest(data: data, page: 1))
        let before = try #require(page.blocks.first)
        #expect(before.lines.count == 2, "the paragraph is meant to start as two lines")

        // Built out of the page's own words, so nothing here can fail on a
        // glyph the font hasn't got.
        let longer = String(repeating: "signal ", count: 12) + "signal"
        let outcome = try PDFReplace.all(
            of: "signal", with: longer, matchingCase: false, in: file
        )
        let edited = try #require(outcome.data, "the longer replacement wrote nothing")
        #expect(PageUnderTest.reopens(edited, pages: 2))

        let after = try #require(PageUnderTest(data: edited, page: 1), "the page would not reparse")
        let block = try #require(
            after.blocks.max { $0.lines.count < $1.lines.count },
            "the page came back with no paragraph on it"
        )
        #expect(
            block.lines.count > before.lines.count,
            "the paragraph gained \(block.lines.count - before.lines.count) lines"
        )

        // And it still says what it was given, whatever the lines came out as.
        let words = Self.words(of: after)
        #expect(Self.count(of: "signal", in: words) == 13, "the replacement lost words to the rewrap")
        #expect(words.contains("arrives on the second page"), "the rest of the paragraph went missing")
    }

    /// A paragraph of one line has no column: its width is how long the text
    /// happened to be, not how much room it had. Growing one has to be given the
    /// column the page says it was always in, or it is set as a single line
    /// running off the edge.
    @Test("A single-line paragraph that outgrows itself is given a column")
    func singleLineGrowing() throws {
        let data = Self.cased()
        let file = try PDFFile(data: data)
        let page = try #require(PageUnderTest(data: data, page: 0))
        #expect(page.blocks.first?.lines.count == 1, "the fixture is meant to be one line")

        let longer = String(repeating: "signal ", count: 20) + "signal"
        let outcome = try PDFReplace.all(of: "Signal", with: longer, matchingCase: true, in: file)
        let edited = try #require(outcome.data)

        let after = try #require(PageUnderTest(data: edited, page: 0))
        let block = try #require(after.blocks.max { $0.lines.count < $1.lines.count })
        #expect(block.lines.count > 1, "the line grew without ever being broken")
        #expect(
            block.bounds.maxX <= page.model.cropBox.maxX + 1,
            "the paragraph was set past the edge of the page"
        )
    }

    // MARK: - Against everything in the corpus

    /// Without this the three tests below would pass on a corpus none of them
    /// could find anything to do with.
    @Test("The corpus has real pages to replace in")
    func haveSomethingToReplaceIn() throws {
        var replaceable = 0
        var refusable = 0
        for subject in Corpus.editable {
            guard !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0),
                  let block = page.tallestBlock, let word = Self.word(in: block),
                  let setter = PDFTextSetter(font: nil, original: block.font)
            else { continue }
            let file = try PDFFile(data: subject.data)
            if try PDFReplace.all(
                of: word, with: word + word, matchingCase: true, in: file
            ).data != nil { replaceable += 1 }
            if Self.unspellable(by: setter) != nil { refusable += 1 }
        }
        #expect(replaceable > 0, "nothing in the corpus could be replaced in at all")
        #expect(refusable > 0, "no font in the corpus refuses anything, so nothing tests refusing")
    }

    /// A word taken off a real page, replaced with itself twice over, everywhere
    /// it occurs. Nothing about the phrase is invented, so a failure here is the
    /// replacing rather than a glyph the file never had.
    @Test("Replacing a page's own word works across the corpus", arguments: Corpus.editable)
    func replacingInTheCorpus(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0),
              let block = page.tallestBlock, let word = Self.word(in: block)
        else { return }

        let pages = PageUnderTest.pageCount(of: subject.data)
        let file = try PDFFile(data: subject.data)
        let outcome = try PDFReplace.all(
            of: word, with: word + word, matchingCase: true, in: file
        )
        guard let edited = outcome.data else { return }

        #expect(outcome.replaced > 0, "\(subject.name): bytes were written for no replacement")
        #expect(
            PageUnderTest.reopens(edited, pages: pages),
            "\(subject.name): the file would not reopen after a replace-all"
        )

        let after = try #require(PageUnderTest(data: edited, page: 0))
        #expect(
            Self.words(of: after).contains(word + word),
            "\(subject.name): “\(word + word)” is not on the page"
        )
    }

    /// The count a replace-all reports is a count of everything it found, or the
    /// difference is a match nobody was told about.
    @Test("What was replaced and what was refused add up", arguments: Corpus.editable)
    func countsAddUp(_ subject: CorpusFile) throws {
        guard !subject.isDamaged, let page = PageUnderTest(data: subject.data, page: 0),
              let block = page.tallestBlock, let word = Self.word(in: block)
        else { return }

        let file = try PDFFile(data: subject.data)
        let outcome = try PDFReplace.all(
            of: word, with: word + word, matchingCase: true, in: file
        )

        var found = 0
        for index in 0 ..< PageUnderTest.pageCount(of: subject.data) {
            guard let read = PageUnderTest(data: subject.data, page: index) else { continue }
            found += PDFReplace.occurrences(
                of: word, on: index, in: read.model, matchingCase: true
            ).count
        }
        #expect(
            outcome.found == found,
            "\(subject.name): \(found) occurrences of “\(word)”, \(outcome.found) accounted for"
        )
    }

    // MARK: - Reading a page back

    /// A page's words run together, so a phrase can be looked for without the
    /// line breaks and the spacing a rewrite is free to change.
    private static func words(of page: PageUnderTest) -> String {
        page.blocks
            .flatMap { $0.text.split(whereSeparator: \.isWhitespace) }
            .joined(separator: " ")
    }

    private static func count(of phrase: String, in text: String) -> Int {
        text.components(separatedBy: phrase).count - 1
    }

    /// A word off the page long enough to be looked for on its own, and made of
    /// nothing but letters so that replacing it cannot depend on how the reader
    /// put punctuation back.
    private static func word(in block: PDFTextBlock) -> String? {
        block.text
            .split(whereSeparator: { !$0.isLetter })
            .map(String.init)
            .first { $0.count >= 6 }
    }

    /// A character the face has no glyph for, if it has one to spare. A font
    /// that can set anything at all is not the case a refusal is being tested
    /// against.
    private static func unspellable(by setter: PDFTextSetter) -> Character? {
        "\u{2603}\u{05D0}\u{4E2D}".first { !setter.canSet(String($0)) }
    }
}
