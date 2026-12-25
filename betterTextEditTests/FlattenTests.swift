import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Turning annotations and form fields into ink.
///
/// Two things can go wrong here and neither of them announces itself. The
/// annotation can come off the page while what it drew does not go on — a
/// highlight that vanishes, a filled-in form that empties itself — and the
/// appearance can go on in the wrong place, which is the matrix nobody gets
/// right first time: a form's `/Matrix` is applied before its box is fitted to
/// the annotation's rectangle, so the box that has to be fitted is the one the
/// transformed corners land in rather than the `/BBox` as written. Both files
/// open, render, and look like a document somebody edited on purpose.
///
/// So every test here asks the same three questions in some form: is it still
/// drawn, is it drawn in the same place, and is it drawn only once.
@Suite("Flattening")
struct FlattenTests {
    // MARK: - Fixtures

    private static let pageBody = """
    BT
    /F1 12 Tf
    72 700 Td
    (Please complete the form below.) Tj
    ET
    """

    private static let helvetica = "<< /Type /Font /Subtype /Type1 "
        + "/BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"

    /// One text field merged with its only widget, which is what a form with
    /// one box per field looks like everywhere.
    private static let textField = """
    << /Type /Annot /Subtype /Widget /FT /Tx /T (name) /TU (Your name) \
    /Rect [72 600 372 624] /F 4 /DA (/Helv 10 Tf 0 g) /MK << /BG [1 1 1] /BC [0 0 0] >> \
    /BS << /W 1 /S /S >> >>
    """

    /// Where a highlight goes: over the words the page already draws.
    private static let highlighted = CGRect(x: 72, y: 698, width: 200, height: 14)

    /// A one-page document holding whatever objects a test supplies.
    ///
    /// Objects 1 to 5 are always the catalog, the page tree, the page, its
    /// content and the font; everything from 6 on belongs to the test. `annots`
    /// is the `/Annots` value exactly as the page states it, array brackets
    /// included, because one of the shapes that has to be got right is the page
    /// that names an array rather than holding one.
    private static func document(
        catalog: String = "<< /Type /Catalog /Pages 2 0 R >>",
        annots: String = "",
        objects: [String] = [],
        generations: [Int] = []
    ) -> Data {
        HandBuiltPDF(objects: [
            catalog,
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R \
            \(annots.isEmpty ? "" : "/Annots \(annots)") >>
            """,
            HandBuiltPDF.stream("", pageBody),
            helvetica,
        ] + objects, generations: generations).data()
    }

    /// The catalog of a document whose form names `fields`.
    private static func formCatalog(fields: String) -> String {
        """
        << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [\(fields)] \
        /DR << /Font << /Helv 5 0 R >> >> >> >>
        """
    }

    /// The document the finisher is for: a form somebody filled in and marked
    /// up, both written by this engine rather than described by hand — so what
    /// is flattened is exactly what the application puts there.
    private static func markedUpForm() throws -> Data? {
        let start = document(
            catalog: formCatalog(fields: "6 0 R"), annots: "[6 0 R]", objects: [textField]
        )
        let file = try PDFFile(data: start)
        guard let field = PDFFormReader.read(file).first else { return nil }

        let filled = try PDFFormWriter.set(.text("Ada Lovelace"), on: field, in: file)
        return try PDFAnnotationWriter.add(
            [.markup(.highlight, over: [highlighted])],
            toPage: 0, in: try PDFFile(data: filled)
        )
    }

    /// An annotation whose appearance is stated by hand, so that a test can say
    /// exactly what box it is drawn in and what matrix it carries.
    private static func stamped(
        bbox: String,
        matrix: String = "",
        rect: String,
        body: String,
        annotation: String = "/Subtype /Square",
        flags: String = "/F 4"
    ) -> Data {
        document(
            annots: "[6 0 R]",
            objects: [
                "<< /Type /Annot \(annotation) /Rect \(rect) \(flags) /AP << /N 7 0 R >> >>",
                HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /FormType 1 /BBox \(bbox) "
                        + "\(matrix.isEmpty ? "" : "/Matrix \(matrix) ")/Resources << >>",
                    body
                ),
            ]
        )
    }

    /// Two pages, one carrying a mark and one carrying a field, so that a
    /// flatten has something to do on both.
    private static func pair() -> Data {
        HandBuiltPDF(objects: [
            """
            << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [8 0 R] \
            /DR << /Font << /Helv 9 0 R >> >> >> >>
            """,
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 9 0 R >> >> /Contents 5 0 R /Annots [7 0 R] >>
            """,
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 9 0 R >> >> /Contents 6 0 R /Annots [8 0 R] >>
            """,
            HandBuiltPDF.stream("", pageBody),
            HandBuiltPDF.stream("", pageBody),
            "<< /Type /Annot /Subtype /Square /Rect [72 400 172 460] /F 4 /AP << /N 10 0 R >> >>",
            """
            << /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [72 300 372 324] /F 4 \
            /DA (/Helv 10 Tf 0 g) /AP << /N 11 0 R >> >>
            """,
            helvetica,
            HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 100 60] /Resources << >>",
                "0 0 1 RG 2 w 1 1 98 58 re S"
            ),
            HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 300 24] /Resources << >>",
                "0.9 0.9 0.9 rg 0 0 300 24 re f"
            ),
        ]).data()
    }

    // MARK: - Reading what came back

    /// One appearance the page draws, and the matrix it was placed by.
    private struct Drawn {
        let name: String
        let matrix: [CGFloat]
        /// The graphics state named just before it, where one was.
        let state: String?
    }

    /// Every form the page invokes, in the order it invokes them.
    private static func drawings(onPage index: Int, of data: Data) -> [Drawn] {
        guard let file = try? PDFFile(data: data), let page = file.pageReference(at: index),
              let bytes = file.contentBytes(forPage: page)
        else { return [] }

        var out: [Drawn] = []
        var matrix: [CGFloat] = []
        var state: String?
        for operation in PDFContentStream.parse([UInt8](bytes)) {
            switch operation.name {
            case "q":
                matrix = []
                state = nil
            case "gs":
                state = operation.operands.first?.nameValue
            case "cm":
                matrix = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
            case "Do":
                guard let name = operation.operands.first?.nameValue else { break }
                out.append(Drawn(name: name, matrix: matrix, state: state))
            default:
                break
            }
        }
        return out
    }

    /// A page's resources of one category, as the file now states them.
    private static func resources(
        _ category: String, onPage index: Int, of file: PDFFile
    ) -> [String: PDFValue] {
        guard let page = file.pageReference(at: index) else { return [:] }
        let resources = file.inherited("Resources", forPage: page).dictionaryValue ?? [:]
        return file.resolve(resources[category] ?? .null).dictionaryValue ?? [:]
    }

    /// A page's `/Annots`, however the page spells it.
    private static func annotations(onPage index: Int, of file: PDFFile) -> [PDFValue] {
        guard let page = file.pageReference(at: index) else { return [] }
        return PDFAnnotationWriter.annotations(ofPage: page, in: file)
    }

    /// The object numbers of the appearances a page's annotations are drawn
    /// through, which is what "referenced, not copied" is asked against.
    private static func appearanceNumbers(onPage index: Int, of file: PDFFile) -> [Int] {
        annotations(onPage: index, of: file).compactMap { entry in
            file.resolve(entry).dictionaryValue?["AP"]
                .flatMap { file.resolve($0).dictionaryValue?["N"] }?
                .referenceValue?.number
        }
    }

    // MARK: - The whole thing

    @Test("A marked-up, filled-in form flattens into the page it stands on")
    func flattensMarksAndFields() throws {
        let original = try #require(try Self.markedUpForm())
        #expect(Self.annotations(onPage: 0, of: try PDFFile(data: original)).count == 2)

        let file = try PDFFile(data: original)
        let flattened = try PDFFlattener.flatten([.annotations, .fields], in: file)
        #expect(flattened.starts(with: original), "the original is no longer a prefix of the file")
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        #expect(Self.annotations(onPage: 0, of: reopened).isEmpty, "the page still hangs on to them")
        #expect(
            PDFFormReader.read(reopened).isEmpty,
            "the form still names fields, so a reader goes on offering it"
        )
        #expect(PDFComments.threads(in: reopened).isEmpty, "the panel would still list the marks")

        // Both appearances are named by the page and drawn by it.
        let drawn = Self.drawings(onPage: 0, of: flattened)
        #expect(drawn.count == 2)
        let forms = Self.resources("XObject", onPage: 0, of: reopened)
        #expect(Set(drawn.map(\.name)).count == 2, "one name was minted twice")
        #expect(drawn.allSatisfy { forms[$0.name] != nil })

        // The second opinion: PDFKit opens the file the way anything else
        // would, and a page it still finds annotations on is not flattened.
        let document = try #require(PDFDocument(data: flattened))
        #expect(document.page(at: 0)?.annotations.isEmpty == true)

        // And the page still looks like the page. Taking the annotations off
        // without drawing them is the failure nothing else here would catch:
        // the file opens, reads and reports itself flattened, with the marks
        // and the answers gone off the paper.
        let rendered = try #require(RenderedPage(data: flattened, page: 0))
        #expect(
            rendered.ink(in: Self.highlighted) > Int(Double(200 * 14 * 4) * 0.5),
            "the highlight came off without going on"
        )
        #expect(
            rendered.ink(in: CGRect(x: 74, y: 602, width: 296, height: 20)) > 0,
            "the value the field was filled in with is no longer drawn"
        )
    }

    @Test("The page's own text is untouched by the flatten")
    func leavesThePageText() throws {
        let original = try #require(try Self.markedUpForm())
        let flattened = try PDFFlattener.flatten(
            [.annotations, .fields], in: try PDFFile(data: original)
        )

        let before = try #require(PageUnderTest(data: original, page: 0)).blocks.map(\.text)
        let after = try #require(PageUnderTest(data: flattened, page: 0)).blocks.map(\.text)
        #expect(!before.isEmpty)
        #expect(before.allSatisfy(after.contains), "a paragraph read differently after the flatten")
        // What the page gains is the value the field used to draw beside it,
        // which is the whole point: it is page content now, and everything that
        // reads a page reads it.
        #expect(after.contains { $0.contains("Ada Lovelace") })
    }

    @Test("The appearance is referenced, not copied")
    func referencesTheAppearance() throws {
        let original = try #require(try Self.markedUpForm())
        let file = try PDFFile(data: original)
        let appearances = Self.appearanceNumbers(onPage: 0, of: file)
        #expect(appearances.count == 2)

        let flattened = try PDFFlattener.flatten([.annotations, .fields], in: file)
        let forms = Self.resources("XObject", onPage: 0, of: try PDFFile(data: flattened))
        let named = Set(forms.values.compactMap { $0.referenceValue?.number })
        #expect(
            named == Set(appearances),
            "the page names something other than the forms the annotations were drawn through"
        )
    }

    @Test("A highlight keeps the opacity it was drawn under")
    func keepsOpacity() throws {
        let original = try #require(try Self.markedUpForm())
        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: original))

        let drawn = try #require(Self.drawings(onPage: 0, of: flattened).first)
        let name = try #require(drawn.state, "an opaque highlight covers the words it marks")

        let states = Self.resources("ExtGState", onPage: 0, of: try PDFFile(data: flattened))
        let state = try #require(states[name]?.dictionaryValue)
        #expect(state["ca"]?.doubleValue == Double(PDFAnnotationWriter.highlightOpacity))
        #expect(state["CA"]?.doubleValue == Double(PDFAnnotationWriter.highlightOpacity))
    }

    // MARK: - Where the appearance lands

    @Test("A form whose box starts away from the origin is mapped onto the rectangle")
    func mapsAnOffsetBoundingBox() throws {
        // 100 by 50, starting at (10, 20), into a rectangle 200 by 100 at
        // (200, 300): twice the size, and the corner has to be moved to the
        // corner rather than the origin being left where it was.
        let data = Self.stamped(
            bbox: "[10 20 110 70]", rect: "[200 300 400 400]", body: "0 0 0 rg 10 20 100 50 re f"
        )
        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let drawn = try #require(Self.drawings(onPage: 0, of: flattened).first)
        #expect(drawn.matrix == [2, 0, 0, 2, 180, 260])

        // And what a reader makes of it, which is the only thing that settles
        // whether the matrix was right way round.
        let rect = CGRect(x: 200, y: 300, width: 200, height: 100)
        let rendered = try #require(RenderedPage(data: flattened, page: 0))
        #expect(rendered.ink(in: rect) > Int(Double(200 * 100 * 4) * 0.9))
        #expect(
            rendered.ink(in: CGRect(x: 0, y: 100, width: 612, height: 180)) == 0,
            "the stamp was drawn somewhere other than its own rectangle"
        )
    }

    @Test("A form carrying a rotation is mapped by the box its corners land in")
    func mapsARotatedForm() throws {
        // The classic. A quarter turn sends a 100-by-50 box to a 50-by-100 one
        // that starts at x = -50, so a reader that fits the /BBox as written
        // draws this at half the width and off the left of its rectangle.
        let data = Self.stamped(
            bbox: "[0 0 100 50]", matrix: "[0 1 -1 0 0 0]", rect: "[100 100 200 300]",
            body: "0 0 0 rg 0 0 100 50 re f"
        )
        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let drawn = try #require(Self.drawings(onPage: 0, of: flattened).first)
        #expect(drawn.matrix == [2, 0, 0, 2, 200, 100])

        let rect = CGRect(x: 100, y: 100, width: 100, height: 200)
        let rendered = try #require(RenderedPage(data: flattened, page: 0))
        #expect(rendered.ink(in: rect) > Int(Double(100 * 200 * 4) * 0.9))
        #expect(
            rendered.ink(in: CGRect(x: 0, y: 100, width: 612, height: 200))
                == rendered.ink(in: rect),
            "the turned stamp landed beside its rectangle"
        )
    }

    @Test("The transformed box is what is fitted, and a flat one is not fitted at all")
    func placementIsTheTransformedBox() {
        let box = CGRect(x: 0, y: 0, width: 100, height: 50)
        let rect = CGRect(x: 100, y: 100, width: 100, height: 200)

        let turned = PDFFlattener.placement(
            bbox: box, matrix: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0), in: rect
        )
        #expect(turned == CGAffineTransform(a: 2, b: 0, c: 0, d: 2, tx: 200, ty: 100))

        // Untransformed, the same box maps the other way about: one across and
        // four down. A reader that answered this for the turned form would be
        // stretching it to twice its height and half its width.
        #expect(
            PDFFlattener.placement(bbox: box, matrix: .identity, in: rect)
                == CGAffineTransform(a: 1, b: 0, c: 0, d: 4, tx: 100, ty: 100)
        )

        // A matrix that collapses the box, a box with no area, and a rectangle
        // with none: three ways of asking for a scale of zero.
        #expect(PDFFlattener.placement(bbox: box, matrix: CGAffineTransform(
            a: 0, b: 0, c: 0, d: 0, tx: 0, ty: 0
        ), in: rect) == nil)
        #expect(PDFFlattener.placement(bbox: .zero, matrix: .identity, in: rect) == nil)
        #expect(PDFFlattener.placement(bbox: box, matrix: .identity, in: .zero) == nil)
    }

    @Test("An appearance that would draw nothing still comes off the page")
    func degenerateAppearancesAreStillRemoved() throws {
        let data = Self.stamped(
            bbox: "[0 0 100 50]", matrix: "[0 0 0 0 0 0]", rect: "[100 100 200 300]",
            body: "0 0 0 rg 0 0 100 50 re f"
        )
        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))
        #expect(Self.drawings(onPage: 0, of: flattened).isEmpty)
        #expect(Self.annotations(onPage: 0, of: try PDFFile(data: flattened)).isEmpty)
    }

    @Test("A hidden annotation is taken off without being drawn")
    func hiddenAnnotationsAreNotDrawn() throws {
        for flags in ["/F 2", "/F 32"] {
            let data = Self.stamped(
                bbox: "[0 0 100 50]", rect: "[100 100 200 150]",
                body: "0 0 0 rg 0 0 100 50 re f", flags: flags
            )
            let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
            #expect(
                Self.drawings(onPage: 0, of: flattened).isEmpty,
                "\(flags): something nobody was shown was put on the paper"
            )
            #expect(Self.annotations(onPage: 0, of: try PDFFile(data: flattened)).isEmpty)
        }
    }

    @Test("The state named by /AS is the one that is drawn")
    func drawsTheStatedAppearance() throws {
        let data = Self.document(
            catalog: Self.formCatalog(fields: "6 0 R"),
            annots: "[6 0 R]",
            objects: [
                """
                << /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [72 400 88 416] /F 4 \
                /AP << /N << /On 7 0 R /Off 8 0 R >> >> /AS /On >>
                """,
                HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /BBox [0 0 16 16] /Resources << >>",
                    "0 0 0 rg 0 0 16 16 re f"
                ),
                HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /BBox [0 0 16 16] /Resources << >>",
                    "1 1 1 rg 0 0 16 16 re f"
                ),
            ]
        )

        let flattened = try PDFFlattener.flatten(.fields, in: try PDFFile(data: data))
        let reopened = try PDFFile(data: flattened)
        let drawn = try #require(Self.drawings(onPage: 0, of: flattened).first)
        let form = Self.resources("XObject", onPage: 0, of: reopened)[drawn.name]
        #expect(
            form?.referenceValue?.number == 7,
            "the box was flattened in a state other than the one it was in"
        )
    }

    // MARK: - One kind at a time

    @Test("Flattening the marks leaves the form to be filled in")
    func marksOnly() throws {
        let original = try #require(try Self.markedUpForm())
        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: original))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        let left = Self.annotations(onPage: 0, of: reopened)
        #expect(left.count == 1)
        #expect(reopened.resolve(left[0]).dictionaryValue?["Subtype"]?.nameValue == "Widget")

        let field = try #require(PDFFormReader.read(reopened).first)
        #expect(field.value == "Ada Lovelace", "the field stopped being a field")
        #expect(field.isFillable)
        #expect(Self.drawings(onPage: 0, of: flattened).count == 1, "the widget was drawn as well")
    }

    @Test("Flattening the form leaves the marks to be read")
    func fieldsOnly() throws {
        let original = try #require(try Self.markedUpForm())
        let flattened = try PDFFlattener.flatten(.fields, in: try PDFFile(data: original))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        let left = Self.annotations(onPage: 0, of: reopened)
        #expect(left.count == 1)
        #expect(reopened.resolve(left[0]).dictionaryValue?["Subtype"]?.nameValue == "Highlight")
        #expect(PDFFormReader.read(reopened).isEmpty)
        #expect(PDFComments.threads(in: reopened).count == 1, "the mark stopped being a comment")
        #expect(Self.drawings(onPage: 0, of: flattened).count == 1)
    }

    @Test("What there is to flatten is read out of the file")
    func readsWhatThereIs() throws {
        let marked = try PDFFile(data: try #require(try Self.markedUpForm()))
        #expect(PDFFlattener.has(.annotations, in: marked))
        #expect(PDFFlattener.has(.fields, in: marked))

        let plain = try PDFFile(data: Self.document())
        #expect(!PDFFlattener.has([.annotations, .fields], in: plain))
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            try PDFFlattener.flatten([.annotations, .fields], in: plain)
        }

        // A document with marks and no form, and one with a form and no marks:
        // each offers one of the two and not the other.
        let stamped = try PDFFile(data: Self.stamped(
            bbox: "[0 0 10 10]", rect: "[10 10 20 20]", body: "0 0 0 rg 0 0 10 10 re f"
        ))
        #expect(PDFFlattener.has(.annotations, in: stamped))
        #expect(!PDFFlattener.has(.fields, in: stamped))

        let form = try PDFFile(data: Self.document(
            catalog: Self.formCatalog(fields: "6 0 R"), annots: "[6 0 R]", objects: [Self.textField]
        ))
        #expect(PDFFlattener.has(.fields, in: form))
        #expect(!PDFFlattener.has(.annotations, in: form))
    }

    // MARK: - The shapes a file comes in

    @Test("An /Annots array of its own is emptied where it stands")
    func emptiesAnIndirectArray() throws {
        let data = Self.document(
            annots: "7 0 R",
            objects: [
                "<< /Type /Annot /Subtype /Square /Rect [72 400 172 460] /F 4 /AP << /N 8 0 R >> >>",
                "[6 0 R]",
                HandBuiltPDF.stream(
                    "/Type /XObject /Subtype /Form /BBox [0 0 100 60] /Resources << >>",
                    "0 0 1 RG 2 w 1 1 98 58 re S"
                ),
            ]
        )

        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        // Rewriting the page instead would leave the array exactly as it was,
        // and the annotation would be on the paper and still hanging off the
        // page — drawn twice by every reader.
        #expect(reopened.object(3).dictionaryValue?["Annots"]?.referenceValue?.number == 7)
        #expect(reopened.object(7).arrayValue?.isEmpty == true)
        #expect(Self.annotations(onPage: 0, of: reopened).isEmpty)
        #expect(Self.drawings(onPage: 0, of: flattened).count == 1)
    }

    @Test("An appearance written into the annotation is given an object to be named by")
    func adoptsADirectAppearance() throws {
        // A stream inside a dictionary is against the spec and out there
        // anyway. It cannot be referred to as it stands, and a page's resources
        // are made of references.
        let data = Self.document(
            annots: "[6 0 R]",
            objects: ["""
            << /Type /Annot /Subtype /Square /Rect [100 100 200 160] /F 4 /AP << /N \
            \(HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /BBox [0 0 100 60] /Resources << >>",
                "0 0 0 rg 0 0 100 60 re f"
            )) >> >>
            """]
        )

        let flattened = try PDFFlattener.flatten(.annotations, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        let drawn = try #require(Self.drawings(onPage: 0, of: flattened).first)
        let form = try #require(Self.resources("XObject", onPage: 0, of: reopened)[drawn.name])
        let number = try #require(form.referenceValue?.number)
        #expect(reopened.object(number).streamValue != nil, "the page names something that is not a form")

        let rendered = try #require(RenderedPage(data: flattened, page: 0))
        #expect(rendered.ink(in: CGRect(x: 100, y: 100, width: 100, height: 60)) > 0)
    }

    @Test("An /AcroForm named by reference is emptied at the generation it carries")
    func emptiesAReferencedForm() throws {
        let data = Self.document(
            catalog: "<< /Type /Catalog /Pages 2 0 R /AcroForm 7 3 R >>",
            annots: "[6 3 R]",
            objects: [
                Self.textField,
                "<< /Fields [6 3 R] /DR << /Font << /Helv 5 0 R >> >> >>",
            ],
            generations: [0, 0, 0, 0, 0, 3, 3]
        )
        #expect(PDFFormReader.read(try PDFFile(data: data)).count == 1)

        let flattened = try PDFFlattener.flatten(.fields, in: try PDFFile(data: data))
        #expect(PageUnderTest.reopens(flattened, pages: 1))

        let reopened = try PDFFile(data: flattened)
        #expect(reopened.generation(of: 7) == 3, "the replacement was written at generation zero")
        #expect(PDFFormReader.acroForm(in: reopened)["Fields"]?.arrayValue?.isEmpty == true)
        #expect(PDFFormReader.read(reopened).isEmpty)
        #expect(Self.annotations(onPage: 0, of: reopened).isEmpty)
    }

    // MARK: - One revision

    @Test("Every page is flattened in one revision")
    func oneRevisionForTheDocument() throws {
        let original = Self.pair()
        let flattened = try PDFFlattener.flatten(
            [.annotations, .fields], in: try PDFFile(data: original)
        )
        #expect(flattened.starts(with: original))
        #expect(PageUnderTest.reopens(flattened, pages: 2))

        let appended = String(decoding: flattened.dropFirst(original.count), as: UTF8.self)
        #expect(
            appended.components(separatedBy: "startxref").count - 1 == 1,
            "the pages were written as separate revisions, which is a flatten undone a page at a time"
        )

        let reopened = try PDFFile(data: flattened)
        for index in 0 ... 1 {
            #expect(Self.annotations(onPage: index, of: reopened).isEmpty)
            #expect(Self.drawings(onPage: index, of: flattened).count == 1)
        }
        #expect(PDFFormReader.read(reopened).isEmpty)

        let document = try #require(PDFDocument(data: flattened))
        #expect(document.page(at: 0)?.annotations.isEmpty == true)
        #expect(document.page(at: 1)?.annotations.isEmpty == true)
    }

    @Test("The bytes before the flatten still carry both, which is what undo steps back to")
    func steppingBackBringsThemAll() throws {
        let original = try #require(try Self.markedUpForm())
        let flattened = try PDFFlattener.flatten(
            [.annotations, .fields], in: try PDFFile(data: original)
        )
        #expect(flattened.starts(with: original))

        // The step back is onto exactly these bytes, so what they say is what
        // comes back: two annotations, and a form with a value in it.
        let before = try PDFFile(data: original)
        #expect(Self.annotations(onPage: 0, of: before).count == 2)
        #expect(PDFFormReader.read(before).first?.value == "Ada Lovelace")
        #expect(PDFComments.threads(in: before).count == 1)

        let document = try #require(PDFDocument(data: original))
        #expect(document.page(at: 0)?.annotations.count == 2)
    }
}
