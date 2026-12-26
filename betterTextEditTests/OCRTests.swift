import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing

/// Making a scan searchable: the invisible text layer, and the arithmetic that
/// decides where it lands.
///
/// Nothing here asks a recognizer anything. What Vision reads off a photograph
/// is not a fact this suite can assert — it depends on a model that ships with
/// the operating system and changes with it — so the recognized lines are
/// values handed in, and what is tested is everything downstream of them: that
/// the layer is written invisibly, that it is sized and stretched to the boxes
/// it was given, that one font carries the whole document, that a page which
/// already says something is left alone, and that a reader opening the result
/// gets the words back.
///
/// The one piece of the recognizer's own side that *is* testable is the
/// arithmetic between its coordinates and the file's, because it is arithmetic:
/// a fraction of a rendered picture, back to a point on a page that may be
/// cropped away from its own origin or turned a quarter. That is where an OCR
/// layer goes wrong in the field, and it is a pure function here for exactly
/// that reason.
@Suite("OCR")
struct OCRTests {
    // MARK: - Fixtures

    /// A document of `count` pages with a grey rectangle on each and not one
    /// character anywhere — a scan, as far as anything reading it can tell.
    private static func scan(pages count: Int = 1, boxes: String = "/MediaBox [0 0 612 792]") -> Data {
        var objects: [String] = []
        let kids = (0 ..< count).map { "\(3 + $0 * 2) 0 R" }.joined(separator: " ")
        objects.append("<< /Type /Catalog /Pages 2 0 R >>")
        objects.append("<< /Type /Pages /Kids [\(kids)] /Count \(count) >>")
        for index in 0 ..< count {
            objects.append("""
            << /Type /Page /Parent 2 0 R \(boxes) /Contents \(4 + index * 2) 0 R >>
            """)
            objects.append(HandBuiltPDF.stream("", "0.85 g 36 36 540 720 re f"))
        }
        return HandBuiltPDF(objects: objects).data()
    }

    /// A page that says something already, so that leaving it alone is a claim
    /// with something to be wrong about.
    private static func printed() -> Data {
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
            (This page was typed rather than photographed.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page drawing words out of a font that says nothing about its own
    /// codes: legible, extractable by guesswork, and not something the engine
    /// will offer to retype.
    ///
    /// No `/ToUnicode` and no `/Encoding`, with a `/Widths` array so that the
    /// base-14 shortcut — which trusts a font it recognises by name — does not
    /// come into it.
    private static func stamped() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            0.85 g 36 36 540 600 re f
            BT
            /F1 12 Tf
            72 700 Td
            (SCANNED COPY) Tj
            ET
            """),
            """
            << /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+Stamper /FirstChar 32 \
            /Widths [\(Array(repeating: "600", count: 95).joined(separator: " "))] \
            /FontDescriptor 6 0 R >>
            """,
            """
            << /Type /FontDescriptor /FontName /ABCDEF+Stamper /Flags 4 /ItalicAngle 0 \
            /Ascent 750 /Descent -220 /CapHeight 700 /StemV 80 /FontBBox [0 -220 600 750] >>
            """,
        ]).data()
    }

    /// Two lines whose boxes differ in height by exactly two, so that a size
    /// taken from the box height is a thing the test can state rather than
    /// approximate.
    private static let twoLines = [
        PDFRecognizedLine(
            text: "Quarterly figures",
            box: CGRect(x: 72, y: 700, width: 240, height: 20),
            confidence: 0.9
        ),
        PDFRecognizedLine(
            text: "and the notes beside them",
            box: CGRect(x: 72, y: 600, width: 300, height: 10),
            confidence: 0.9
        ),
    ]

    // MARK: - Reading a result back

    /// Every operation a page draws, in the order it draws them, across all the
    /// streams its `/Contents` names.
    private static func operations(of data: Data, page index: Int) throws -> [PDFOperation] {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        var out: [PDFOperation] = []
        for number in file.contentStreamNumbers(forPage: page) {
            guard let stream = file.object(number).streamValue,
                  let bytes = file.decode(stream)
            else { continue }
            out.append(contentsOf: PDFContentStream.parse(Array(bytes)))
        }
        return out
    }

    /// The text the page draws that nobody can see, as the engine reads it.
    private static func invisible(of data: Data, page index: Int) -> [PDFTextRun] {
        guard let page = PageUnderTest(data: data, page: index) else { return [] }
        return page.model.runs.filter { !$0.isVisible }
    }

    /// How many font programs the file carries. One embedding is one of these,
    /// whatever number of pages name it.
    private static func embeddedFonts(in data: Data) throws -> Int {
        let file = try PDFFile(data: data)
        var count = 0
        for number in 1 ... max(file.maximumObjectNumber, 1) {
            guard let dictionary = file.object(number).dictionaryValue,
                  dictionary["Type"]?.nameValue == "FontDescriptor"
            else { continue }
            count += 1
        }
        return count
    }

    /// What a reader gets when it opens the file and reads the page — which is
    /// the whole point of the exercise, and the only check here that does not
    /// go through this engine's own eyes.
    private static func extracted(from data: Data, page index: Int) -> String {
        PDFDocument(data: data)?.page(at: index)?.string ?? ""
    }

    // MARK: - The layer is invisible

    @Test("Render mode 3 is set before anything is shown")
    func setsRenderModeFirst() throws {
        let file = try PDFFile(data: Self.scan())
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)
        #expect(PageUnderTest.reopens(written, pages: 1))

        let operations = try Self.operations(of: written, page: 0)
        let shown = try #require(
            operations.firstIndex { $0.name == "Tj" || $0.name == "TJ" },
            "the layer shows nothing"
        )
        let mode = try #require(
            operations.firstIndex { $0.name == "Tr" },
            "nothing on the page sets a render mode"
        )
        #expect(mode < shown, "the first show operator runs before any Tr")
        #expect(operations[mode].operands.first?.intValue == 3)

        // And nothing later puts it back. A second `Tr` in this stream would
        // mean everything after it is painted over the scan.
        for operation in operations[mode...] where operation.name == "Tr" {
            #expect(operation.operands.first?.intValue == 3)
        }
    }

    @Test("Not one pixel of the page changes")
    func drawsNothing() throws {
        let original = Self.scan()
        let file = try PDFFile(data: original)
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)

        let before = try #require(RenderedPage(data: original, page: 0))
        let after = try #require(RenderedPage(data: written, page: 0))
        // Nothing excused anywhere, which is a thing only this edit can claim:
        // every other write here moves ink somewhere, and an OCR layer that
        // moved one pixel of it would not be an OCR layer.
        #expect(after.differences(from: before, ignoring: .zero) == 0)
    }

    @Test("The engine reads the layer back as text nobody can see")
    func readsBackAsInvisible() throws {
        let file = try PDFFile(data: Self.scan())
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)

        let hidden = Self.invisible(of: written, page: 0)
        #expect(hidden.count == 2)
        #expect(hidden.allSatisfy { $0.renderMode == 3 })
        let said = hidden.map(\.text).joined(separator: " ")
        for line in Self.twoLines {
            #expect(said.contains(line.text), "the layer doesn’t say “\(line.text)”")
        }

        // Nothing visible was added: the page still draws exactly the one grey
        // rectangle it started with.
        let page = try #require(PageUnderTest(data: written, page: 0))
        #expect(page.model.runs.filter(\.isVisible).isEmpty)
    }

    // MARK: - Where the words land

    @Test("A line’s size comes from the height of its own box")
    func sizesFromBoxHeight() throws {
        let file = try PDFFile(data: Self.scan())
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)

        let sizes = try Self.operations(of: written, page: 0)
            .filter { $0.name == "Tf" }
            .compactMap { $0.operands.last?.doubleValue }
        #expect(sizes.count == 2)

        // The boxes are 20 and 10 high, so whatever the face's proportions
        // turn those into, the two must come out in the same ratio.
        let ratio = try #require(sizes.first.map { $0 / sizes[1] })
        #expect(abs(ratio - 2) < 0.0001, "a 20-high box and a 10-high box gave sizes in \(ratio) to 1")

        // And within reach of the box rather than merely proportional to it: a
        // line of text is a little taller than its caps and a little shorter
        // than its em.
        for (size, line) in zip(sizes, Self.twoLines) {
            #expect(size > line.box.height, "\(size) would not fill a \(line.box.height)-high box")
            #expect(size < line.box.height * 2)
        }
    }

    @Test("Horizontal scaling stretches each line to the width of its own box")
    func stretchesToBoxWidth() throws {
        let file = try PDFFile(data: Self.scan())
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)

        let hidden = Self.invisible(of: written, page: 0)
            .sorted { $0.origin.y > $1.origin.y }
        #expect(hidden.count == 2)

        // Read back through the engine's own placement of the glyphs, which is
        // where `Tz` actually shows up: the run's bounds are what a reader
        // would drag a selection across.
        for (run, line) in zip(hidden, Self.twoLines) {
            let width = run.endpoint.x - run.origin.x
            #expect(
                abs(width - line.box.width) < 0.5,
                "“\(line.text)” spans \(width) where its box is \(line.box.width) wide"
            )
            #expect(abs(run.origin.x - line.box.minX) < 0.5)
            // The baseline sits inside the box, a descender up from its floor.
            #expect(run.origin.y > line.box.minY)
            #expect(run.origin.y < line.box.midY)
        }
    }

    @Test("A page cropped away from its own origin still gets the words in the right place")
    func placesOnACroppedPage() throws {
        // The crop box starts at (72, 100) and is 468 by 600, so the middle of
        // the render is the middle of that window and not of the sheet.
        let data = Self.scan(boxes: "/MediaBox [0 0 612 792] /CropBox [72 100 540 700]")
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: 0))
        let turned = PDFOCRWriter.seen(page: page, in: file)

        let mapped = PDFOCRWriter.box(
            of: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.05), seenAs: turned
        )
        #expect(abs(mapped.minX - (72 + 0.25 * 468)) < 0.0001)
        #expect(abs(mapped.minY - (100 + 0.5 * 600)) < 0.0001)
        #expect(abs(mapped.width - 0.5 * 468) < 0.0001)
        #expect(abs(mapped.height - 0.05 * 600) < 0.0001)

        // The corners, which is where a flip shows up: the bottom of the render
        // is the bottom of the crop box and not the top of it.
        let bottom = PDFOCRWriter.box(
            of: CGRect(x: 0, y: 0, width: 1, height: 0.1), seenAs: turned
        )
        #expect(abs(bottom.minY - 100) < 0.0001, "the foot of the render landed at \(bottom.minY)")
        let top = PDFOCRWriter.box(
            of: CGRect(x: 0, y: 0.9, width: 1, height: 0.1), seenAs: turned
        )
        #expect(abs(top.maxY - 700) < 0.0001, "the head of the render landed at \(top.maxY)")

        // And the layer written from it lands where the mapping says.
        let line = PDFRecognizedLine(text: "Recognised", box: mapped, confidence: 0.9)
        let written = try PDFOCRWriter.apply([0: [line]], in: file)
        let run = try #require(Self.invisible(of: written, page: 0).first)
        #expect(abs(run.origin.x - mapped.minX) < 0.5, "landed at \(run.origin.x), not \(mapped.minX)")
        #expect(run.origin.y > mapped.minY)
        #expect(run.origin.y < mapped.maxY)
    }

    @Test("A page turned a quarter is mapped through the turn, both ways", arguments: [0, 90, 180, 270])
    func mapsThroughRotation(_ degrees: Int) throws {
        let data = Self.scan(boxes: "/MediaBox [0 0 612 792] /CropBox [72 100 540 700] /Rotate \(degrees)")
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: 0))
        let turned = PDFOCRWriter.seen(page: page, in: file)

        // Whatever the turn, the whole of the render is the whole of the crop
        // box — so the four corners of one are the four corners of the other.
        let all = PDFOCRWriter.box(
            of: CGRect(x: 0, y: 0, width: 1, height: 1), seenAs: turned
        )
        #expect(abs(all.minX - 72) < 0.0001)
        #expect(abs(all.minY - 100) < 0.0001)
        #expect(abs(all.width - 468) < 0.0001)
        #expect(abs(all.height - 600) < 0.0001)

        // And the head of the render is inside the page rather than off it,
        // which is the failure a missed turn produces.
        let head = PDFOCRWriter.box(
            of: CGRect(x: 0.1, y: 0.85, width: 0.6, height: 0.05), seenAs: turned
        )
        #expect(all.insetBy(dx: -0.001, dy: -0.001).contains(head))

        let written = try PDFOCRWriter.apply(
            [0: [PDFRecognizedLine(text: "Recognised words", box: head, confidence: 0.9)]],
            in: file
        )
        #expect(PageUnderTest.reopens(written, pages: 1))
        #expect(Self.extracted(from: written, page: 0).contains("Recognised words"))
    }

    // MARK: - What is left alone

    @Test("A page that already says something is not recognised over")
    func leavesPrintedPagesAlone() throws {
        let file = try PDFFile(data: Self.printed())
        #expect(PDFOCRWriter.pagesWithoutText(in: file).isEmpty)
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFOCRWriter.apply([0: Self.twoLines], in: file)
        }
    }

    @Test("A layer already written is not written again")
    func leavesAnExistingLayerAlone() throws {
        let file = try PDFFile(data: Self.scan())
        let once = try PDFOCRWriter.apply([0: Self.twoLines], in: file)
        #expect(Self.invisible(of: once, page: 0).count == 2)

        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFOCRWriter.apply([0: Self.twoLines], in: try PDFFile(data: once))
        }
        #expect(Self.invisible(of: once, page: 0).count == 2)
    }

    @Test("Only the pages with nothing on them are recognised")
    func picksOutTheSilentPages() throws {
        for name in ["scanned", "ocr-layer", "report"] {
            guard let entry = Corpus.files.first(where: { $0.name == name }) else { continue }
            let file = try PDFFile(data: entry.data)
            let silent = PDFOCRWriter.pagesWithoutText(in: file)
            if name == "scanned" {
                #expect(silent == [0], "the scan was found to have text")
            } else {
                #expect(silent.isEmpty, "\(name) was offered up for recognition")
            }
        }
    }

    @Test("Words already on the page are not recognised over, but the rest of it is")
    func skipsWhatIsAlreadyDrawn() throws {
        let file = try PDFFile(data: Self.stamped())
        let page = try #require(PageUnderTest(data: Self.stamped(), page: 0))

        // The premise: the stamp is drawn, and the engine will not offer it.
        let stamp = try #require(page.model.runs.first { $0.text.contains("SCANNED") })
        #expect(stamp.isVisible)
        #expect(!stamp.isEditable)
        #expect(PDFOCRWriter.pagesWithoutText(in: file) == [0])

        // One recognition of the stamp itself, and one of the scan below it.
        let written = try PDFOCRWriter.apply([0: [
            PDFRecognizedLine(text: "SCANNED COPY", box: stamp.bounds, confidence: 0.9),
            PDFRecognizedLine(
                text: "the words in the photograph",
                box: CGRect(x: 72, y: 400, width: 300, height: 12), confidence: 0.9
            ),
        ]], in: file)

        let hidden = Self.invisible(of: written, page: 0)
        #expect(hidden.count == 1, "\(hidden.count) lines were written where one was wanted")
        #expect(hidden.first?.text.contains("photograph") == true)

        // So the page says the stamp once rather than twice — counted over
        // every run on it, drawn and undrawn, since the doubling this guards
        // against would be one of each.
        let rewritten = try #require(PageUnderTest(data: written, page: 0))
        let stamps = rewritten.model.runs.filter { $0.text.contains("SCANNED COPY") }
        #expect(stamps.count == 1, "the stamp is on the page \(stamps.count) times")

        // And what the recogniser did add is what a reader gets back. The
        // stamp is not: its own font states no way from its codes to
        // characters, which is why it was left to be recognised around rather
        // than treated as a text layer.
        #expect(Self.extracted(from: written, page: 0).contains("photograph"))
    }

    @Test("A line the recogniser was unsure of is dropped rather than written")
    func dropsLowConfidenceLines() throws {
        let file = try PDFFile(data: Self.scan())
        let lines = [
            PDFRecognizedLine(
                text: "Certain", box: CGRect(x: 72, y: 700, width: 120, height: 14), confidence: 0.95
            ),
            PDFRecognizedLine(
                text: "smudge", box: CGRect(x: 72, y: 660, width: 120, height: 14), confidence: 0.05
            ),
        ]
        let written = try PDFOCRWriter.apply([0: lines], in: file)
        let said = Self.invisible(of: written, page: 0).map(\.text).joined(separator: " ")
        #expect(said.contains("Certain"))
        #expect(!said.contains("smudge"))
    }

    // MARK: - One document, one font

    @Test("One embedding carries every page of the document")
    func embedsOneFontForTheWholeDocument() throws {
        let original = Self.scan(pages: 4)
        #expect(try Self.embeddedFonts(in: original) == 0)

        // Different words on each page, so a shared embedding is one that has
        // been asked for glyphs by all four rather than one that got lucky.
        var recognized: [Int: [PDFRecognizedLine]] = [:]
        for index in 0 ..< 4 {
            recognized[index] = [PDFRecognizedLine(
                text: "Sheet \(index + 1) zephyr quickjab vex",
                box: CGRect(x: 72, y: 700 - CGFloat(index) * 20, width: 300, height: 14),
                confidence: 0.9
            )]
        }

        let file = try PDFFile(data: original)
        let written = try PDFOCRWriter.apply(recognized, in: file)
        #expect(PageUnderTest.reopens(written, pages: 4))
        #expect(try Self.embeddedFonts(in: written) == 1, "the document carries more than one font program")

        // And every page names it and says its own line.
        for index in 0 ..< 4 {
            let said = Self.invisible(of: written, page: index).map(\.text).joined()
            #expect(said.contains("Sheet \(index + 1)"), "page \(index + 1) says “\(said)”")
        }
    }

    @Test("The whole document is one revision")
    func writesOneRevision() throws {
        let original = Self.scan(pages: 3)
        var recognized: [Int: [PDFRecognizedLine]] = [:]
        for index in 0 ..< 3 {
            recognized[index] = [PDFRecognizedLine(
                text: "Page \(index + 1)",
                box: CGRect(x: 72, y: 700, width: 120, height: 14), confidence: 0.9
            )]
        }
        let written = try PDFOCRWriter.apply(recognized, in: try PDFFile(data: original))

        // The original is a byte-for-byte prefix of the result, which is what
        // an incremental update means and what every write here promises.
        #expect(written.count > original.count)
        #expect(written.prefix(original.count) == original)
        #expect(written.suffix(from: original.count).range(of: Data("%%EOF".utf8)) != nil)
    }

    // MARK: - The layer actually works

    @Test("A reader opening the file gets the words back")
    func extractsTheRecognisedWords() throws {
        let file = try PDFFile(data: Self.scan())
        #expect(Self.extracted(from: Self.scan(), page: 0).isEmpty)

        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: file)
        let text = Self.extracted(from: written, page: 0)
        for line in Self.twoLines {
            #expect(text.contains(line.text), "the reopened file says “\(text)”")
        }

        // And the find bar lands on them, which is a separate claim: it
        // searches through PDFKit rather than through this engine, and it is
        // the one the phrase "searchable PDF" is actually about.
        let document = try #require(PDFDocument(data: written))
        let found = document.findString("quarterly", withOptions: [.caseInsensitive])
        #expect(found.count == 1, "the find bar found it \(found.count) times")
    }

    @Test("Find counts the layer, and refuses to rewrite it")
    func findsButWillNotRewrite() throws {
        let written = try PDFOCRWriter.apply([0: Self.twoLines], in: try PDFFile(data: Self.scan()))
        let page = try #require(PageUnderTest(data: written, page: 0))

        let found = PDFReplace.occurrences(
            of: "Quarterly", on: 0, in: page.model, matchingCase: false
        )
        #expect(found.count == 1, "the layer was found \(found.count) times")
        #expect(found.first?.refusal == .untrustedText)

        // Which is what a replace-all has to report: found, and not touched.
        let outcome = try PDFReplace.all(
            of: "Quarterly", with: "Annual", matchingCase: false, in: page.file
        )
        #expect(outcome.data == nil)
        #expect(outcome.replaced == 0)
        #expect(outcome.refused[.untrustedText] == 1)
    }
}
