import AppKit
import CoreGraphics
import Foundation
import Testing

/// Reading a PDF out as a document rather than as a wall of words.
///
/// What is being tested is a claim about geometry: that a line set larger than
/// the page's prevailing size is a heading, that a marker with the rest of the
/// item to the right of it is a list, and that everything else is a paragraph.
/// None of that is written in the file, so all of it can be wrong — and wrong
/// here is quiet, because an export that loses the outline still hands back all
/// the words in the right order and looks, at a glance, like it worked.
///
/// So the fixtures state their geometry a line at a time, and the tests hold
/// the output to the character. A heading that came out at the wrong level, a
/// list run together into a paragraph, or a page's words exported twice are all
/// differences a string comparison catches and a spot check does not.
@Suite("Structure")
struct StructureTests {
    // MARK: - Fixtures

    /// One line of a fixture page, set where it says at the size it says.
    private struct Line {
        var text: String
        var x: CGFloat
        var y: CGFloat
        var size: CGFloat = 11
    }

    private static func page(_ lines: [Line]) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body(of: lines)),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    private static func pages(_ first: [Line], _ second: [Line]) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body(of: first)),
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>
            """,
            HandBuiltPDF.stream("", body(of: second)),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// Each line in one show-text operator at the point and size given, so the
    /// page's geometry is exactly what the fixture says it is rather than
    /// whatever a layout engine decided.
    private static func body(of lines: [Line]) -> String {
        var out = "BT\n"
        for line in lines {
            out += "/F1 \(PDFObjectWriter.number(line.size)) Tf\n"
            out += "1 0 0 1 \(PDFObjectWriter.number(line.x)) \(PDFObjectWriter.number(line.y)) Tm\n"
            out += "(\(line.text)) Tj\n"
        }
        return out + "ET"
    }

    private static func read(_ data: Data) throws -> [PDFStructuredText.Block] {
        PDFStructuredText.read(try PDFFile(data: data))
    }

    /// Code 149 under the encoding a font with no `/Encoding` of its own gets,
    /// which is the bullet — written as an escape because the fixture's bytes
    /// are what the reader has to decode, and a UTF-8 bullet dropped into a
    /// simple font's string would be two characters of nothing.
    private static let bullet = "\\225"

    /// A heading, three items, and two paragraphs — the ordinary shape of a
    /// page, and the one everything else here is a variation on.
    ///
    /// The items are set tight, one line each at the body's own leading, which
    /// is the shape that has no hanging indent to be recognised by: the grouper
    /// stacks them into a single paragraph, and the markers are the only
    /// evidence left that they are a list.
    private static let notes: [Line] = [
        Line(text: "Quarterly Notes", x: 72, y: 700, size: 18),
        Line(text: "\(bullet) Revenue grew by eleven percent", x: 72, y: 660),
        Line(text: "\(bullet) Costs rose more slowly than revenue", x: 72, y: 646),
        Line(text: "\(bullet) Headcount was broadly flat", x: 72, y: 632),
        Line(text: "The committee reviewed the operating results for the quarter and found", x: 72, y: 590),
        Line(text: "them consistent with the guidance issued in March.", x: 72, y: 576),
        Line(text: "Savings from the consolidation of the two smaller offices began to show", x: 72, y: 530),
        Line(text: "in the June figures.", x: 72, y: 516),
    ]

    // MARK: - The whole of a page, to the character

    @Test("A heading, three items and two paragraphs come out as Markdown")
    func markdownOfAPage() throws {
        let blocks = try Self.read(Self.page(Self.notes))

        #expect(blocks.map(\.kind) == [
            .heading(level: 1), .bullet, .bullet, .bullet, .body, .body,
        ])
        #expect(blocks.allSatisfy { $0.page == 0 })

        // The items carry the words and not the marker: every format spells one
        // itself, and a marker left in the text is set twice.
        #expect(blocks[1].text == "Revenue grew by eleven percent")

        #expect(PDFStructuredText.markdown(blocks) == """
        # Quarterly Notes

        - Revenue grew by eleven percent
        - Costs rose more slowly than revenue
        - Headcount was broadly flat

        The committee reviewed the operating results for the quarter and found \
        them consistent with the guidance issued in March.

        Savings from the consolidation of the two smaller offices began to show \
        in the June figures.

        """)
    }

    @Test("The wrapped paragraphs arrive as paragraphs rather than as lines")
    func wrapsAreOneParagraph() throws {
        let page = try #require(PageUnderTest(data: Self.page(Self.notes), page: 0))
        let paragraph = try #require(page.blocks.first { $0.text.hasPrefix("The committee") })
        #expect(paragraph.lines.count == 2, "the fixture is about a wrap, so there has to be one")
        #expect(!paragraph.text.contains("\n"), "a wrap is not a break the writer meant")
    }

    // MARK: - Levels

    @Test("Heading levels are the rank of their size across the whole document")
    func levelsFollowSizeRank() throws {
        let blocks = try Self.read(Self.pages([
            Line(text: "Annual Report", x: 72, y: 720, size: 24),
            Line(text: "Operations", x: 72, y: 680, size: 18),
            Line(text: "The committee reviewed the operating results for the quarter.", x: 72, y: 650),
            Line(text: "Northern Region", x: 72, y: 610, size: 14),
            Line(text: "Revenue grew by eleven percent against the comparable period.", x: 72, y: 580),
            Line(text: "Costs rose more slowly than revenue for the third quarter.", x: 72, y: 550),
        ], [
            // The second page carries no title at all. Ranking the sizes a page
            // at a time would make this the largest thing on its own page and
            // therefore a first-level heading, and the outline would say the
            // report had two titles.
            Line(text: "Southern Region", x: 72, y: 720, size: 18),
            Line(text: "The southern offices were consolidated during the quarter.", x: 72, y: 690),
            Line(text: "Headcount was broadly flat across both regions this year.", x: 72, y: 660),
        ]))

        #expect(blocks.map(\.kind) == [
            .heading(level: 1), .heading(level: 2), .body, .heading(level: 3), .body, .body,
            .pageBreak,
            .heading(level: 2), .body, .body,
        ])
        #expect(blocks.map(\.text).prefix(2) == ["Annual Report", "Operations"])
        #expect(blocks[7].text == "Southern Region")

        // Which page each block came off, which is what the extraction uses to
        // put a page's pictures under its own words.
        #expect(blocks.prefix(6).allSatisfy { $0.page == 0 })
        #expect(blocks.suffix(4).allSatisfy { $0.page == 1 })

        let markdown = PDFStructuredText.markdown(blocks)
        #expect(markdown.hasPrefix("# Annual Report\n\n## Operations\n"))
        #expect(markdown.contains("\n### Northern Region\n"))
        #expect(markdown.contains("\n---\n\n## Southern Region\n"))
    }

    // MARK: - Numbers

    @Test("A numbered list keeps the numbers the page states")
    func numberedListsKeepTheirNumbers() throws {
        let blocks = try Self.read(Self.page([
            Line(text: "1. Open the file in the editor", x: 72, y: 700),
            Line(text: "2. Choose Export from the menu", x: 72, y: 686),
            Line(text: "3. Pick a folder and confirm", x: 72, y: 672),
        ]))

        #expect(blocks.map(\.kind) == [.numbered(1), .numbered(2), .numbered(3)])
        #expect(PDFStructuredText.markdown(blocks) == """
        1. Open the file in the editor
        2. Choose Export from the menu
        3. Pick a folder and confirm

        """)

        // A list that carried over from the page before starts where it says it
        // starts. Numbering the items by their position in the run would open
        // this one at 1 and quietly renumber every step in it.
        let continued = try Self.read(Self.page([
            Line(text: "7. Check the totals against the ledger", x: 72, y: 700),
            Line(text: "8. Sign the summary at the foot of it", x: 72, y: 686),
            Line(text: "9. Return the whole file to the registry", x: 72, y: 672),
        ]))
        #expect(continued.map(\.kind) == [.numbered(7), .numbered(8), .numbered(9)])
        #expect(PDFStructuredText.markdown(continued).hasPrefix("7. Check the totals"))
    }

    @Test("A dash that nothing hangs from is prose, and Markdown says so")
    func aDashWithoutAHangIsNotAList() throws {
        // Both lines flush at the same left edge: the second does not sit past
        // the marker, so there is no hanging indent and no list — which is
        // exactly what a sentence opening with a dash looks like.
        let blocks = try Self.read(Self.page([
            Line(text: "- 30 degrees is the usual reading at this depth and season,", x: 72, y: 700),
            Line(text: "which the survey confirmed again in June.", x: 72, y: 686),
        ]))

        #expect(blocks.map(\.kind) == [.body])
        #expect(PDFStructuredText.markdown(blocks).hasPrefix("\\- 30 degrees"))
    }

    // MARK: - Reading order

    @Test("Paragraphs come out in the order their tops occur, columns and all")
    func readingOrderIsByBaseline() throws {
        let blocks = try Self.read(Self.page([
            Line(text: "The first column opens the page here", x: 72, y: 700),
            Line(text: "The second column sits beside it", x: 330, y: 700),
            Line(text: "The first column carries on lower down", x: 72, y: 640),
            Line(text: "The second column likewise continues", x: 330, y: 640),
        ]))

        // Down the page, then across — and on a two-column page that is wrong,
        // knowingly: the columns hand their paragraphs over interleaved rather
        // than one column and then the other. Guessing at columns from the gaps
        // is a guess that reorders sentences silently when it misses, so the
        // order is the one the geometry states. This test is here to say what
        // that order is rather than to claim it is the reader's.
        #expect(blocks.map(\.text) == [
            "The first column opens the page here",
            "The second column sits beside it",
            "The first column carries on lower down",
            "The second column likewise continues",
        ])
    }

    // MARK: - The invisible layer

    /// A page in the shape a scanner leaves one: words drawn over the picture in
    /// mode 3, where nobody can see them and everything can read them.
    private static func layered(ink: [Line], hidden: [Line]) -> Data {
        var stream = body(of: ink)
        stream += "\nBT\n3 Tr\n"
        for line in hidden {
            stream += "/F1 \(PDFObjectWriter.number(line.size)) Tf\n"
            stream += "1 0 0 1 \(PDFObjectWriter.number(line.x)) \(PDFObjectWriter.number(line.y)) Tm\n"
            stream += "(\(line.text)) Tj\n"
        }
        stream += "ET"

        return HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", stream),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    @Test("A recognised layer over the same words exports them once")
    func aLayerOverInkIsNotExportedTwice() throws {
        let sentence = "The quarterly figures were reviewed by the committee"
        let original = Self.layered(
            ink: [Line(text: sentence, x: 72, y: 700, size: 12)],
            hidden: [Line(text: sentence, x: 72, y: 700, size: 12)]
        )

        // The fixture only means anything if the layer is really there: a page
        // that lost its invisible run would pass this test by having nothing to
        // export twice.
        let page = try #require(PageUnderTest(data: original, page: 0))
        #expect(page.model.runs.contains { !$0.isVisible })
        #expect(page.model.runs.filter { $0.text.contains("quarterly") }.count == 2)

        let markdown = PDFStructuredText.markdown(try Self.read(original))
        #expect(markdown.components(separatedBy: sentence).count - 1 == 1,
                "the page's words came out as \(markdown)")
    }

    @Test("A recognised layer that stands on its own is exported")
    func aLayerBesideInkIsRead() throws {
        let caption = "A caption printed under the picture"
        let recognised = "the recognised words of the scan drawn invisibly over it"
        let blocks = try Self.read(Self.layered(
            ink: [Line(text: caption, x: 72, y: 700, size: 12)],
            hidden: [Line(text: recognised, x: 72, y: 500, size: 12)]
        ))

        // The layer is real text — it is what a search finds and a drag selects
        // — so an export that left it out would hand back an empty document for
        // every scanned page in the file.
        #expect(blocks.map(\.text) == [caption, recognised])
    }

    @Test("A layer no single paragraph covers, but all of them together do, is exported once")
    func aLayerCoveredOnlyByEveryParagraphAtOnceIsNotExportedTwice() throws {
        // A row of a scanned table: the ink is three cells, and the recognizer
        // read the row as one line across all of them. No cell covers half the
        // line's area on its own, so a coverage test that asks each ink block
        // in turn finds none that suppresses it, and the row is exported twice.
        let cells = ["Widgets, small", "Widgets, large", "Widgets, boxed"]
        let row = cells.joined(separator: "        ")
        let original = Self.layered(
            ink: zip(cells, [72, 240, 400] as [CGFloat]).map {
                Line(text: $0.0, x: $0.1, y: 700, size: 10)
            },
            hidden: [Line(text: row, x: 72, y: 700, size: 10)]
        )

        let page = try #require(PageUnderTest(data: original, page: 0))
        let hidden = try #require(
            PDFTextBlocks.group(
                PDFTextLines.group(page.model.runs.filter { !$0.isVisible })
            ).first
        )
        let ink = page.blocks
        #expect(ink.count == cells.count, "the fixture is about several ink blocks, not one")

        // The fixture only means anything if it is the shape the bug needs:
        // every cell short of half the row on its own, and the cells together
        // over half of it.
        let area = hidden.bounds.width * hidden.bounds.height
        let shares = ink.map { block -> CGFloat in
            let shared = block.bounds.intersection(hidden.bounds)
            return shared.isNull ? 0 : shared.width * shared.height / area
        }
        #expect(shares.allSatisfy { $0 < 0.5 }, "shares were \(shares)")
        #expect(shares.reduce(0, +) >= 0.5, "shares were \(shares)")

        let markdown = PDFStructuredText.markdown(try Self.read(original))
        for cell in cells {
            #expect(markdown.components(separatedBy: cell).count - 1 == 1,
                    "the row's words came out as \(markdown)")
        }
    }

    // MARK: - The other two formats

    @Test("The same blocks spell one list three ways")
    func threeFormatsFromOneReading() throws {
        let blocks = try Self.read(Self.page(Self.notes))

        // Plain text puts the markers back, normalised: what survived the
        // classification is that these were items, not which character drew
        // them.
        let plain = PDFStructuredText.plain(blocks)
        #expect(plain.hasPrefix("Quarterly Notes\n\n\u{2022}\tRevenue grew by eleven percent\n"))
        #expect(!plain.contains("#"), "a hash is Markdown's way of spelling a heading, not text's")

        let rich = PDFStructuredText.attributed(blocks)
        let string = rich.string as NSString
        #expect(string.hasPrefix("Quarterly Notes\n"))

        let item = string.range(of: "\u{2022}\tRevenue")
        try #require(item.location != NSNotFound)

        let heading = try #require(rich.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let body = try #require(
            rich.attribute(.font, at: item.location, effectiveRange: nil) as? NSFont
        )
        // The outline travels; the PDF's own point sizes do not. A heading set
        // at 24 on a 612-point page is not a 24-point heading in a window half
        // that wide.
        #expect(heading.pointSize > body.pointSize)
        #expect(heading.fontDescriptor.symbolicTraits.contains(.bold))

        let style = try #require(
            rich.attribute(.paragraphStyle, at: item.location, effectiveRange: nil)
                as? NSParagraphStyle
        )
        #expect(style.textLists.count == 1, "a Rich Text writer makes a real list out of this")
        #expect(style.headIndent > style.firstLineHeadIndent)
    }

    // MARK: - Against everything else

    @Test("Every corpus file reads into blocks that carry their words", arguments: Corpus.editable)
    func readingAcrossTheCorpus(_ subject: CorpusFile) throws {
        let blocks = try Self.read(subject.data)
        guard !blocks.isEmpty else { return }

        for block in blocks where block.kind != .pageBreak {
            #expect(!block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!block.text.contains("\u{0C}"), "a form feed is the export's, not the page's")
        }

        // A break is a place between two pages, so it never opens a document,
        // never closes one, and never stands next to another.
        #expect(blocks.first?.kind != .pageBreak)
        #expect(blocks.last?.kind != .pageBreak)
        for (previous, block) in zip(blocks, blocks.dropFirst()) {
            #expect(!(previous.kind == .pageBreak && block.kind == .pageBreak))
        }

        // Heading levels are only ever the three Markdown is given.
        for block in blocks {
            guard case let .heading(level) = block.kind else { continue }
            #expect(level >= 1 && level <= 3)
        }

        #expect(!PDFStructuredText.markdown(blocks).isEmpty)
        #expect(PDFStructuredText.attributed(blocks).length > 0)
    }
}
