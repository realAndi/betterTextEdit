import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Marking a document up, into the file rather than over the view.
///
/// The failure this suite exists for is silent in the worst way. An annotation
/// written without an appearance stream is a perfectly valid object: the file
/// opens, the object is there, `PDFFile` reads it back, and Acrobat draws it —
/// because Acrobat is the one reader that will build an appearance for an
/// annotation that carries none. Everything else draws nothing, and the
/// highlight the user made is in the file they saved and invisible in the
/// reader they open it in. So every test that writes an annotation here asks
/// for its `/AP` as well, and asks whether the stream behind it parses.
///
/// The other half is `/Annots` itself, which is three different writes wearing
/// one name — absent, an indirect array, or a direct one. Getting the middle
/// one wrong writes the page instead of the array, leaves the array exactly as
/// it was, and produces a file that is valid, opens, and has lost the
/// annotation. The fixtures below state all three.
@Suite("Annotations")
struct AnnotationTests {
    // MARK: - Fixtures

    /// One page, drawing a line of text, with no annotations on it.
    private static func plain(generation: Int = 0) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 \(generation) R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ], generations: [0, 0, generation, 0, 0]).data()
    }

    /// One page holding its annotations in an array written into the page
    /// dictionary itself.
    private static func direct() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [6 0 R] >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            existing,
        ]).data()
    }

    /// One page naming an array of annotations that is an object of its own —
    /// the shape every file written by Acrobat has, and the one where writing
    /// the page instead of the array loses the annotation.
    private static func indirect(generation: Int = 0) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots 6 \(generation) R >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "[7 0 R]",
            existing,
        ], generations: [0, 0, 0, 0, 0, generation, 0]).data()
    }

    /// Two pages, for the selection that runs across a break.
    private static func pair() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            """
            << /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 6 0 R >> >> >>
            """,
            "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    private static let body = """
    BT
    /F1 12 Tf
    72 700 Td
    (There is something on this page worth marking up.) Tj
    ET
    """

    /// An annotation the file came with, which nothing written here may
    /// disturb.
    private static let existing = """
    << /Type /Annot /Subtype /Square /Rect [10 10 40 40] /F 4 /C [0 0 1] >>
    """

    // MARK: What a line of the selection covers

    /// Two lines of a paragraph, as a selection would hand them over.
    private static let quads = [
        CGRect(x: 72, y: 700, width: 240, height: 12),
        CGRect(x: 72, y: 686, width: 180, height: 12),
    ]

    // MARK: - Reading them back

    /// A page's annotations in the file as it now stands, read the way the
    /// engine reads anything: out of the bytes rather than out of PDFKit.
    private struct Annotated {
        let file: PDFFile
        let page: PDFValue
        let annotations: [[String: PDFValue]]
        let popups: [[String: PDFValue]]

        init?(data: Data, page index: Int = 0) {
            guard let file = try? PDFFile(data: data), let page = file.pageReference(at: index)
            else { return nil }
            self.file = file
            self.page = page
            let stated = file.resolve(file.resolve(page).dictionaryValue?["Annots"] ?? .null)
            let all = stated.asArray.compactMap { file.resolve($0).dictionaryValue }
            // The window a markup opens in is an entry of its own, counted
            // apart so the tests can talk about marks.
            popups = all.filter { $0["Subtype"]?.nameValue == "Popup" }
            annotations = all.filter { $0["Subtype"]?.nameValue != "Popup" }
        }

        /// The annotations this suite wrote, which are the ones with an
        /// appearance — the fixtures' own carry none.
        func written(as subtype: String) -> [[String: PDFValue]] {
            annotations.filter { $0["Subtype"]?.nameValue == subtype && $0["AP"] != nil }
        }

        func only(_ subtype: String) -> [String: PDFValue]? {
            let found = written(as: subtype)
            return found.count == 1 ? found[0] : nil
        }

        /// The form a reader draws in place of an annotation.
        func appearance(of annotation: [String: PDFValue]) -> PDFStream? {
            let normal = file.resolve(annotation["AP"] ?? .null).dictionaryValue?["N"] ?? .null
            return file.resolve(normal).streamValue
        }

        func numbers(_ value: PDFValue?) -> [CGFloat] {
            file.resolve(value ?? .null).asArray.compactMap {
                file.resolve($0).doubleValue.map { CGFloat($0) }
            }
        }
    }

    private static func add(
        _ markups: [PDFAnnotationWriter.Markup], toPage index: Int = 0, of document: Data
    ) throws -> Data {
        try PDFAnnotationWriter.add(markups, toPage: index, in: PDFFile(data: document))
    }

    /// Every subtype this engine writes, each placed the way its own kind is.
    private static func oneOfEach() -> [PDFAnnotationWriter.Markup] {
        [
            .markup(.highlight, over: quads),
            .markup(.underline, over: quads, color: PDFColor(red: 0, green: 0.4, blue: 1)),
            .markup(.strikeOut, over: quads, color: PDFColor(red: 1, green: 0, blue: 0)),
            .note(at: CGPoint(x: 320, y: 712), saying: "Check this figure.", by: "A Reader"),
            .ink([[CGPoint(x: 100, y: 400), CGPoint(x: 160, y: 440), CGPoint(x: 220, y: 400)]]),
            .shape(.square, in: CGRect(x: 300, y: 300, width: 120, height: 60)),
            .shape(.circle, in: CGRect(x: 300, y: 200, width: 120, height: 60)),
        ]
    }

    // MARK: - Each kind reaches the file

    @Test("A highlight is in the bytes, and PDFKit sees it there")
    func highlightIsWritten() throws {
        let original = Self.plain()
        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: original)
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let highlight = try #require(read.only("Highlight"))
        #expect(highlight["Type"]?.nameValue == "Annot")
        // The union of the two lines, which is what a reader clips the
        // appearance to.
        #expect(read.numbers(highlight["Rect"]) == [72, 686, 312, 712])
        #expect(read.numbers(highlight["C"]) == [
            PDFAnnotationWriter.highlightYellow.red,
            PDFAnnotationWriter.highlightYellow.green,
            PDFAnnotationWriter.highlightYellow.blue,
        ])
        // An opaque highlight covers the words it was drawn to mark.
        #expect(highlight["CA"]?.doubleValue == Double(PDFAnnotationWriter.highlightOpacity))
        #expect(highlight["F"]?.intValue == 4, "the annotation would not print")

        // The second opinion: PDFKit's own list, off the same bytes.
        let document = try #require(PDFDocument(data: updated))
        let drawn = try #require(document.page(at: 0)?.annotations)
        #expect(drawn.contains { $0.type == "Highlight" })
        let seen = try #require(drawn.first { $0.type == "Highlight" })
        #expect(abs(seen.bounds.minX - 72) < 0.01)
        #expect(abs(seen.bounds.maxY - 712) < 0.01)
    }

    @Test("An underline and a strike-through are their own subtypes")
    func rulesAreWritten() throws {
        let updated = try Self.add([
            .markup(.underline, over: Self.quads, color: PDFColor(red: 0, green: 0.4, blue: 1)),
            .markup(.strikeOut, over: Self.quads, color: PDFColor(red: 1, green: 0, blue: 0)),
        ], of: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let underline = try #require(read.only("Underline"))
        let strike = try #require(read.only("StrikeOut"))
        #expect(read.numbers(underline["C"]) == [0, 0.4, 1])
        #expect(read.numbers(strike["C"]) == [1, 0, 0])
        // A rule states no opacity: it is drawn beside the letters rather than
        // over them, and a translucent one just looks faded.
        #expect(underline["CA"] == nil)

        let types = Set((PDFDocument(data: updated)?.page(at: 0)?.annotations ?? []).map(\.type))
        #expect(types.contains("Underline"))
        #expect(types.contains("StrikeOut"))
    }

    @Test("A sticky note carries what was written in it")
    func noteIsWritten() throws {
        let updated = try Self.add(
            [.note(at: CGPoint(x: 320, y: 712), saying: "Check this figure.", by: "A Reader")],
            of: Self.plain()
        )
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let note = try #require(read.only("Text"))
        let contents = try #require(note["Contents"]?.stringBytes)
        #expect(PDFMetadata.string(from: contents) == "Check this figure.")
        let author = try #require(note["T"]?.stringBytes)
        #expect(PDFMetadata.string(from: author) == "A Reader")
        #expect(note["Name"]?.nameValue == "Note")
        // A document that opens with every note already unfolded over the page
        // it annotates is a document nobody can read.
        #expect(note["Open"]?.boolValue == false)

        // The icon hangs from the point it was placed at, at the size every
        // reader draws one.
        let size = PDFAnnotationWriter.noteSize
        #expect(read.numbers(note["Rect"]) == [320, 712 - size, 320 + size, 712])

        let drawn = try #require(PDFDocument(data: updated)?.page(at: 0)?.annotations)
        #expect(drawn.contains { $0.type == "Text" })
    }

    @Test("Ink is written as the strokes it was drawn with")
    func inkIsWritten() throws {
        let strokes = [
            [CGPoint(x: 100, y: 400), CGPoint(x: 160, y: 440), CGPoint(x: 220, y: 400)],
            [CGPoint(x: 260, y: 400)],
        ]
        let updated = try Self.add([.ink(strokes, width: 2)], of: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let ink = try #require(read.only("Ink"))
        let list = try #require(read.file.resolve(ink["InkList"] ?? .null).arrayValue)
        #expect(list.count == 2, "one entry per stroke of the pen")
        #expect(read.numbers(list[0]) == [100, 400, 160, 440, 220, 400])
        #expect(read.numbers(list[1]) == [260, 400])

        // A stroke is centred on its path and capped round, so the rectangle
        // has to reach past the points or the ink is clipped at the ends.
        let rect = read.numbers(ink["Rect"])
        #expect(rect.count == 4)
        #expect(rect[0] < 100 && rect[1] < 400 && rect[2] > 260 && rect[3] > 440)

        #expect(read.file.resolve(ink["BS"] ?? .null).dictionaryValue?["W"]?.doubleValue == 2)
        #expect((PDFDocument(data: updated)?.page(at: 0)?.annotations ?? []).contains { $0.type == "Ink" })
    }

    @Test("A square and a circle are written as the shapes they are")
    func shapesAreWritten() throws {
        let box = CGRect(x: 300, y: 300, width: 120, height: 60)
        let updated = try Self.add([
            .shape(.square, in: box),
            .shape(.circle, in: box.offsetBy(dx: 0, dy: -100)),
        ], of: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let square = try #require(read.only("Square"))
        let circle = try #require(read.only("Circle"))
        #expect(read.numbers(square["Rect"]) == [300, 300, 420, 360])
        #expect(read.numbers(circle["Rect"]) == [300, 200, 420, 260])

        let types = Set((PDFDocument(data: updated)?.page(at: 0)?.annotations ?? []).map(\.type))
        #expect(types.contains("Square"))
        #expect(types.contains("Circle"))
    }

    // MARK: - The part that decides whether anybody sees it

    @Test("Every kind carries an appearance stream, and every one of them parses")
    func everyKindHasAnAppearance() throws {
        let updated = try Self.add(Self.oneOfEach(), of: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        let written = read.annotations.filter { $0["AP"] != nil }
        #expect(written.count == Self.oneOfEach().count, "not every markup reached the file")

        for annotation in written {
            let subtype = annotation["Subtype"]?.nameValue ?? "?"
            let form = try #require(read.appearance(of: annotation), "\(subtype) has no appearance")
            #expect(form.dictionary["Subtype"]?.nameValue == "Form")
            #expect(form.dictionary["FormType"]?.intValue == 1)
            // The box the form is drawn in is the annotation's own rectangle,
            // which is what makes the map from form space to page space the
            // identity — and lets the operators inside be written in the page
            // coordinates the caller stated.
            #expect(
                read.numbers(form.dictionary["BBox"]) == read.numbers(annotation["Rect"]),
                "\(subtype) draws into a box that is not its rectangle"
            )

            let bytes = try #require(read.file.decode(form), "\(subtype)'s appearance won't decode")
            let operations = PDFContentStream.parse([UInt8](bytes))
            #expect(!operations.isEmpty, "\(subtype)'s appearance parsed to nothing")
            // Something is actually painted. A form that sets a colour and
            // stops is an annotation that renders as an empty rectangle.
            #expect(
                operations.contains { ["f", "f*", "S", "s", "B", "b"].contains($0.name) },
                "\(subtype)'s appearance paints nothing"
            )
        }
    }

    @Test("A highlight is drawn on the page, not only recorded in it")
    func highlightIsActuallyDrawn() throws {
        // Over the line the fixture draws, so what is painted lands on top of
        // words rather than on blank paper.
        let quad = CGRect(x: 70, y: 696, width: 260, height: 16)
        let original = Self.plain()
        let updated = try Self.add([.markup(.highlight, over: [quad])], of: original)

        // The question an appearance stream answers cannot be answered by
        // reading the file back: an annotation with no `/AP` is in the bytes,
        // reads perfectly, and is drawn by nothing but Acrobat. So the page is
        // rendered and looked at.
        let before = try #require(RenderedPage(data: original, page: 0))
        let after = try #require(RenderedPage(data: updated, page: 0))
        #expect(
            after.ink(in: quad) > before.ink(in: quad) * 3,
            "nothing was painted where the highlight was written"
        )
        #expect(
            after.differences(from: before, ignoring: quad) == 0,
            "the highlight disturbed the rest of the page"
        )
    }

    @Test("A highlight darkens the page rather than covering it")
    func highlightMultiplies() throws {
        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: Self.plain())
        let read = try #require(Annotated(data: updated))
        let highlight = try #require(read.only("Highlight"))
        let form = try #require(read.appearance(of: highlight))

        // The opacity applies to the form as a whole rather than to each quad,
        // or the place two lines overlap is drawn twice and shows a seam.
        let group = read.file.resolve(form.dictionary["Group"] ?? .null).dictionaryValue
        #expect(group?["S"]?.nameValue == "Transparency")

        let resources = read.file.resolve(form.dictionary["Resources"] ?? .null).dictionaryValue
        let states = read.file.resolve(resources?["ExtGState"] ?? .null).dictionaryValue ?? [:]
        let named = try #require(states.values.first.map { read.file.resolve($0) }?.dictionaryValue)
        #expect(named["BM"]?.nameValue == "Multiply", "a reader ignoring /CA would paint over the words")

        let body = String(decoding: try #require(read.file.decode(form)), as: UTF8.self)
        #expect(body.contains(" gs"), "the blend mode is never selected")
    }

    // MARK: - Where the marks sit

    @Test("Quad points go out in the order every reader agrees on")
    func quadPointsAreOrderedLikeAcrobat() throws {
        let quad = CGRect(x: 72, y: 700, width: 100, height: 12)
        let updated = try Self.add([.markup(.highlight, over: [quad])], of: Self.plain())

        let read = try #require(Annotated(data: updated))
        let highlight = try #require(read.only("Highlight"))
        // The specification says counterclockwise; Acrobat writes upper-left,
        // upper-right, lower-left, lower-right, and every reader worth writing
        // for follows Acrobat. The origin-side edge is last.
        #expect(read.numbers(highlight["QuadPoints"]) == [
            72, 712,
            172, 712,
            72, 700,
            172, 700,
        ])
    }

    @Test("A markup with nothing to cover is not written at all")
    func emptyMarkupsAreSkipped() throws {
        let updated = try Self.add([
            .markup(.highlight, over: []),
            .markup(.underline, over: [CGRect(x: 72, y: 700, width: 100, height: 12)]),
            .ink([]),
        ], of: Self.plain())

        let read = try #require(Annotated(data: updated))
        #expect(read.annotations.count == 1, "an annotation nobody could see was written")
        #expect(read.only("Underline") != nil)
    }

    // MARK: - /Annots, which is three writes wearing one name

    @Test("A page with no /Annots gains one")
    func absentAnnotsAreCreated() throws {
        let original = Self.plain()
        let file = try PDFFile(data: original)
        let page = try #require(file.pageReference(at: 0))
        #expect(file.resolve(page).dictionaryValue?["Annots"] == nil, "the fixture is not blank")

        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: original)
        let read = try #require(Annotated(data: updated))
        #expect(read.annotations.count == 1)
        #expect(read.only("Highlight") != nil)
    }

    @Test("An array written into the page keeps what it had")
    func directAnnotsAreExtended() throws {
        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: Self.direct())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        #expect(read.annotations.count == 2, "the annotation the file came with was lost")
        #expect(read.annotations.contains { $0["Subtype"]?.nameValue == "Square" && $0["AP"] == nil })
        #expect(read.only("Highlight") != nil)
    }

    @Test("An array of its own is rewritten rather than the page")
    func indirectAnnotsAreRewritten() throws {
        let original = Self.indirect()
        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: original)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Annotated(data: updated))
        #expect(read.annotations.count == 2, "the annotation the file came with was lost")
        #expect(read.only("Highlight") != nil)

        // The page goes on naming the same array. Writing the page instead
        // would leave object 6 exactly as it was — a file that opens, reads,
        // and has quietly dropped the highlight.
        let stated = try #require(read.file.resolve(read.page).dictionaryValue?["Annots"])
        #expect(stated.referenceValue?.number == 6, "the page stopped naming its own array")
        #expect(read.file.object(6).arrayValue?.count == 3, "the old one, the new one, and its pop-up")
        #expect(read.popups.count == 1)
    }

    @Test("A rewritten /Annots array keeps the generation it was written at")
    func indirectAnnotsKeepTheirGeneration() throws {
        let original = Self.indirect(generation: 3)
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 6) == 3, "the fixture is not generational")

        let updated = try Self.add([.markup(.highlight, over: Self.quads)], of: original)
        let appended = String(decoding: updated.dropFirst(original.count), as: UTF8.self)
        #expect(appended.contains("6 3 obj"), "the array went out at a generation nothing names")

        let read = try #require(Annotated(data: updated))
        #expect(!read.file.isRepaired, "the appended section did not read back")
        #expect(read.file.generation(of: 6) == 3, "the rewrite changed the array's identity")
        #expect(read.annotations.count == 2)
        #expect(read.only("Highlight") != nil)
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }

    @Test("A rewritten page keeps the generation it was written at")
    func theRewrittenPageKeepsItsGeneration() throws {
        let original = Self.plain(generation: 2)
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 3) == 2, "the fixture is not generational")

        let updated = try Self.add([.note(at: CGPoint(x: 300, y: 700), saying: "Here.")], of: original)
        let appended = String(decoding: updated.dropFirst(original.count), as: UTF8.self)
        #expect(appended.contains("3 2 obj"), "the page went out at a generation nothing names")

        let read = try #require(Annotated(data: updated))
        #expect(!read.file.isRepaired, "the appended section did not read back")
        #expect(read.file.generation(of: 3) == 2, "the rewrite changed the page's identity")
        #expect(read.page.referenceValue?.generation == 2)
        #expect(read.only("Text") != nil)
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }

    @Test("A selection across a break is one revision, not one per page")
    func pagesAreAnnotatedTogether() throws {
        let original = Self.pair()
        let file = try PDFFile(data: original)
        let updated = try PDFAnnotationWriter.add([
            0: [.markup(.highlight, over: Self.quads)],
            1: [.markup(.highlight, over: [CGRect(x: 72, y: 720, width: 200, height: 12)])],
        ], in: file)
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 2))

        let appended = String(decoding: updated.dropFirst(original.count), as: UTF8.self)
        #expect(
            appended.components(separatedBy: "startxref").count - 1 == 1,
            "the pages were written as separate revisions, which is two steps to undo"
        )

        for index in 0 ... 1 {
            let read = try #require(Annotated(data: updated, page: index))
            #expect(read.only("Highlight") != nil, "page \(index + 1) was not marked up")
        }
    }
}
