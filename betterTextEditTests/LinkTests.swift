import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Turning the addresses a page already reads into links.
///
/// Two things can go wrong here and only one of them is visible. The address
/// itself is easy: a detector finds it, and a `/URI` either says what the page
/// says or it does not. The geometry is the part that fails quietly — a link
/// annotation draws nothing at all, so a rectangle placed over the wrong words
/// looks exactly like one placed over the right ones until somebody clicks the
/// sentence next to it and ends up somewhere.
///
/// So every test here checks where the boxes landed, against the reader's own
/// per-glyph origins rather than against the writer being tested. And the case
/// that gets checked hardest is the fold: a paragraph's text is the lines
/// joined, a detector counts in UTF-16, the provenance counts in characters,
/// and the join costs one character where the writer left a space and none at
/// all where it broke a word at a hyphen. Every box after the first fold is
/// wrong by one glyph if any of those three is assumed to be the others.
@Suite("Links")
struct LinkTests {
    // MARK: - Fixtures

    /// One page setting each line in one show-text operator at the point given.
    ///
    /// One operator per line on purpose: it makes the run the line, so a
    /// phrase's glyphs can be found in the reader's own origins and the box
    /// this engine wrote can be held to them exactly.
    private static func page(_ lines: [(text: String, x: CGFloat, y: CGFloat)]) -> Data {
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

    /// The same page, already carrying somebody else's link over its first
    /// line — the box a reader would already be clicking.
    private static func alreadyLinked(_ lines: [(text: String, x: CGFloat, y: CGFloat)]) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [6 0 R] >>
            """,
            HandBuiltPDF.stream("", body(of: lines)),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            """
            << /Type /Annot /Subtype /Link /Rect [72 690 540 715] /Border [0 0 0] \
            /A << /S /URI /URI (https://elsewhere.example/already) >> >>
            """,
        ]).data()
    }

    private static func body(of lines: [(text: String, x: CGFloat, y: CGFloat)]) -> String {
        var out = "BT\n/F1 12 Tf\n"
        for line in lines {
            out += "1 0 0 1 \(PDFObjectWriter.number(line.x)) \(PDFObjectWriter.number(line.y)) Tm\n"
            out += "(\(line.text)) Tj\n"
        }
        return out + "ET"
    }

    /// Three addresses, each on a line of its own, far enough apart that no two
    /// of them are read as one paragraph.
    private static let three: [(text: String, x: CGFloat, y: CGFloat)] = [
        ("Read more at https://example.com/report for the details.", 72, 700),
        ("Mirror: http://docs.example.org/annual/2026", 72, 650),
        ("Write to press@example.com about it.", 72, 600),
    ]

    /// An address broken across two lines at a hyphen.
    ///
    /// The hyphen is the whole point: `PDFTextBlocks` joins a wrap that ends in
    /// one with *nothing at all*, so the paragraph's text carries the address
    /// unbroken while its glyphs sit on two lines. The second line is the
    /// shorter of the two so that the first ends at the column's right edge,
    /// which is what makes the break a wrap rather than one the writer meant.
    private static let wrapped: [(text: String, x: CGFloat, y: CGFloat)] = [
        ("See https://example.com/reports/quarterly-", 72, 700),
        ("results-2026 and more.", 72, 686),
    ]

    /// An address whose last character is the last character of its line.
    ///
    /// The fold falls exactly on the end of the range, which is where an
    /// off-by-one shows: one character too many and the link takes in the first
    /// glyph of the line below, in a second box, on a different baseline.
    private static let folded: [(text: String, x: CGFloat, y: CGFloat)] = [
        ("Full text at https://example.com/report", 72, 700),
        ("and the appendix follows below it.", 72, 686),
    ]

    private static let unaddressed: [(text: String, x: CGFloat, y: CGFloat)] = [
        ("The committee reviewed the operating results for the quarter", 72, 700),
        ("and found them consistent with the guidance issued in March.", 72, 686),
    ]

    // MARK: - Reading them back

    /// One link as the file holds it.
    private struct Link {
        var url: String
        var rect: CGRect
        var dictionary: [String: PDFValue]
    }

    /// A page's links, out of the bytes rather than out of PDFKit.
    private struct Linked {
        let file: PDFFile
        let annotations: [[String: PDFValue]]

        init(data: Data, page index: Int = 0) throws {
            // Read through a local rather than through the property: naming
            // `file` inside the closure names `self`, and `self` is not yet
            // whole while `annotations` is still being worked out.
            let file = try PDFFile(data: data)
            let page = file.pageReference(at: index) ?? .null
            self.file = file
            annotations = PDFAnnotationWriter.annotations(ofPage: page, in: file)
                .compactMap { file.resolve($0).dictionaryValue }
        }

        /// Every `/Link` on the page, in the order it states them.
        var links: [Link] {
            var out: [Link] = []
            for annotation in annotations {
                guard annotation["Subtype"]?.nameValue == "Link",
                      let action = file.resolve(annotation["A"] ?? .null).dictionaryValue,
                      action["S"]?.nameValue == "URI",
                      let bytes = file.resolve(action["URI"] ?? .null).stringBytes
                else { continue }
                out.append(Link(
                    url: String(decoding: bytes, as: UTF8.self),
                    rect: rect(annotation["Rect"]),
                    dictionary: annotation
                ))
            }
            return out
        }

        func rect(_ value: PDFValue?) -> CGRect {
            let box = file.resolve(value ?? .null).asArray
                .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            guard box.count == 4 else { return .null }
            return CGRect(
                x: min(box[0], box[2]), y: min(box[1], box[3]),
                width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
            )
        }

        func numbers(_ value: PDFValue?) -> [CGFloat] {
            file.resolve(value ?? .null).asArray.compactMap {
                file.resolve($0).doubleValue.map { CGFloat($0) }
            }
        }
    }

    /// Where the glyphs of a phrase sit, worked out from the reader's own
    /// per-glyph origins rather than from the writer under test.
    ///
    /// Every fixture here draws a line in one show-text operator, so a phrase
    /// inside a line is a slice of that run's origins — which is the same
    /// arithmetic the engine does, arrived at from the other end.
    private static func inked(_ phrase: String, on page: PageUnderTest) -> CGRect? {
        for run in page.model.runs {
            guard let found = run.text.range(of: phrase) else { continue }
            let first = run.text.distance(from: run.text.startIndex, to: found.lowerBound)
            let last = run.text.distance(from: run.text.startIndex, to: found.upperBound)
            guard first < run.glyphOrigins.count, last <= run.glyphOrigins.count else { continue }
            let left = run.glyphOrigins[first].x
            let right = last < run.glyphOrigins.count ? run.glyphOrigins[last].x : run.endpoint.x
            return CGRect(
                x: left, y: run.bounds.minY, width: right - left, height: run.bounds.height
            )
        }
        return nil
    }

    /// Whether two boxes are the same box to the precision a page is measured
    /// at.
    private static func matches(_ box: CGRect, _ other: CGRect) -> Bool {
        abs(box.minX - other.minX) < 0.05 && abs(box.minY - other.minY) < 0.05
            && abs(box.maxX - other.maxX) < 0.05 && abs(box.maxY - other.maxY) < 0.05
    }

    private static func apply(to document: Data, page index: Int = 0) throws -> PDFLinkWriter.Outcome {
        try PDFLinkWriter.apply(toPages: [index], in: PDFFile(data: document))
    }

    // MARK: - Every address on the page

    @Test("Two web addresses and an email become three links over their own glyphs")
    func addressesAreLinked() throws {
        let original = Self.page(Self.three)
        let outcome = try Self.apply(to: original)
        #expect(outcome.found == 3)
        #expect(outcome.linked == 3)

        let updated = try #require(outcome.data)
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try Linked(data: updated)
        let links = read.links
        #expect(links.count == 3)
        #expect(Set(links.map(\.url)) == [
            "https://example.com/report",
            "http://docs.example.org/annual/2026",
            // A bare address is a `mailto:`, which is what the detector answers
            // with and what a reader can actually do something about.
            "mailto:press@example.com",
        ])

        // Each box over its own address and nothing else: the words in front of
        // it on the same line are not part of the link.
        let page = try #require(PageUnderTest(data: original, page: 0))
        for (address, phrase) in [
            ("https://example.com/report", "https://example.com/report"),
            ("http://docs.example.org/annual/2026", "http://docs.example.org/annual/2026"),
            ("mailto:press@example.com", "press@example.com"),
        ] {
            let link = try #require(links.first { $0.url == address })
            let glyphs = try #require(Self.inked(phrase, on: page))
            #expect(Self.matches(link.rect, glyphs), "\(address) is boxed at \(link.rect), not \(glyphs)")
        }

        // A link is the one annotation here that draws nothing, and the file
        // has to say so: an appearance would be an object per address for
        // nothing to look at, and a missing `/Border` is a black rectangle
        // around every one of them.
        for link in links {
            #expect(link.dictionary["AP"] == nil)
            #expect(read.numbers(link.dictionary["Border"]) == [0, 0, 0])
            #expect(link.dictionary["F"]?.intValue == 4)
        }

        // The second opinion, off the same bytes.
        let document = try #require(PDFDocument(data: updated))
        let drawn = try #require(document.page(at: 0)?.annotations)
        #expect(drawn.filter { $0.type == "Link" }.count == 3)
    }

    // MARK: - An address that wraps

    @Test("An address broken across two lines is two boxes naming one place")
    func wrappedAddressSharesOneTarget() throws {
        let original = Self.page(Self.wrapped)

        // The fixture only means anything if the two lines were read as one
        // paragraph and joined without a character between them — which is what
        // a wrap ending in a hyphen does, and is the whole reason the address
        // is contiguous in the text a detector sees.
        let page = try #require(PageUnderTest(data: original, page: 0))
        let block = try #require(page.blocks.first)
        #expect(block.lines.count == 2)
        #expect(block.text.contains("https://example.com/reports/quarterly-results-2026"))

        let outcome = try Self.apply(to: original)
        #expect(outcome.found == 1, "one address, however many lines it runs across")
        #expect(outcome.linked == 1)

        let updated = try #require(outcome.data)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let links = try Linked(data: updated).links
        try #require(links.count == 2, "one annotation per line, since a /Rect is a rectangle")
        #expect(Set(links.map(\.url)) == ["https://example.com/reports/quarterly-results-2026"])

        // One box over the tail of the first line, one over the head of the
        // second. A single rectangle around both would take in the end of the
        // first line, the start of the second, and the margin between them.
        let above = try #require(Self.inked("https://example.com/reports/quarterly-", on: page))
        let below = try #require(Self.inked("results-2026", on: page))
        let sorted = links.sorted { $0.rect.minY > $1.rect.minY }
        #expect(Self.matches(sorted[0].rect, above))
        #expect(Self.matches(sorted[1].rect, below))
        #expect(sorted[0].rect.minY > sorted[1].rect.maxY - 0.5, "the two boxes are on two lines")
    }

    // MARK: - The fold

    @Test("An address ending exactly at a line break stops there")
    func addressEndingAtTheFold() throws {
        let original = Self.page(Self.folded)
        let page = try #require(PageUnderTest(data: original, page: 0))
        let block = try #require(page.blocks.first)
        #expect(block.lines.count == 2, "the fixture is about a fold, so there has to be one")

        let outcome = try Self.apply(to: original)
        #expect(outcome.found == 1)
        #expect(outcome.linked == 1)

        let updated = try #require(outcome.data)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let links = try Linked(data: updated).links
        // The failure this test exists for: one character too many takes in the
        // first glyph of the line below, which is a second box on a second
        // baseline rather than a slightly wider one.
        try #require(links.count == 1, "the address ends at the fold and does not reach the next line")

        let glyphs = try #require(Self.inked("https://example.com/report", on: page))
        #expect(Self.matches(links[0].rect, glyphs))
        #expect(links[0].url == "https://example.com/report")

        // Nothing of the line below is inside it. The second line's own band is
        // a baseline lower, and a box that reached it would overlap.
        let second = try #require(page.lines.last)
        #expect(links[0].rect.minY > second.bounds.maxY - 0.5)
    }

    // MARK: - What is linked already

    @Test("An address already inside a link is left alone")
    func alreadyLinkedIsSkipped() throws {
        let original = Self.alreadyLinked([Self.three[0]])
        let outcome = try Self.apply(to: original)

        #expect(outcome.found == 1, "the address is still found — it is only not written")
        #expect(outcome.linked == 0)
        #expect(outcome.data == nil, "nothing to write is no revision, not an empty one")

        // The link the file came with is untouched, and there is still one.
        let read = try Linked(data: original)
        #expect(read.links.count == 1)
        #expect(read.links[0].url == "https://elsewhere.example/already")
    }

    @Test("Linking a page twice links nothing the second time")
    func linkingIsIdempotent() throws {
        let original = Self.page(Self.three)
        let first = try Self.apply(to: original)
        let once = try #require(first.data)

        let again = try Self.apply(to: once)
        #expect(again.found == 3)
        #expect(again.linked == 0)
        #expect(again.data == nil)

        // And the file still carries exactly the three it was given.
        let read = try Linked(data: once)
        #expect(read.links.count == 3)
    }

    // MARK: - Nothing to do

    @Test("A page with no address writes no revision")
    func noAddressesWritesNothing() throws {
        let original = Self.page(Self.unaddressed)
        let outcome = try Self.apply(to: original)

        #expect(outcome.found == 0)
        #expect(outcome.linked == 0)
        #expect(outcome.data == nil)
    }

    @Test("A page of pictures and no text is not an error")
    func silentPageWritesNothing() throws {
        let scan = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
            HandBuiltPDF.stream("", "0.85 g 36 36 540 720 re f"),
        ]).data()

        let outcome = try Self.apply(to: scan)
        #expect(outcome.found == 0)
        #expect(outcome.data == nil)
    }

    // MARK: - Against everything else

    @Test("Linking a corpus page writes a file that reopens", arguments: Corpus.editable)
    func linkingAcrossTheCorpus(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        let pages = PageUnderTest.pageCount(of: subject.data)
        guard pages > 0 else { return }

        let outcome = try Self.apply(to: subject.data)
        guard let updated = outcome.data else {
            // The ordinary answer for prose with no addresses in it: nothing
            // written, and nothing counted as written.
            #expect(outcome.linked == 0)
            return
        }

        #expect(outcome.linked > 0)
        #expect(updated.prefix(subject.data.count) == subject.data)
        #expect(PageUnderTest.reopens(updated, pages: pages))

        // Whatever was found, every link written is one a reader can follow and
        // none of them draws a box around the words it covers.
        for link in try Linked(data: updated).links {
            #expect(!link.url.isEmpty)
            #expect(link.rect.width > 0 && link.rect.height > 0)
            #expect(link.dictionary["AP"] == nil)
        }
    }

    // MARK: - The walk back to the glyphs

    @Test("A paragraph's provenance has one entry per character of its text")
    func provenanceLinesUpWithTheText() throws {
        for lines in [Self.three, Self.wrapped, Self.folded, Self.unaddressed] {
            let page = try #require(PageUnderTest(data: Self.page(lines), page: 0))
            for block in page.blocks {
                let places = PDFReplace.placements(of: block)
                // The whole basis of mapping a detector's range onto glyphs: a
                // range found in the paragraph's text is a range of this.
                #expect(places.count == block.text.count)

                // Only the character standing between two lines belongs to
                // neither, and it is never drawn.
                for place in places where place.line < 0 {
                    #expect(place.box == nil)
                }
            }
        }
    }
}
