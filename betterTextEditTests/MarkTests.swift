import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Filling in a flat form: the five marks, and where they land.
///
/// Two different things can go wrong and only one of them is visible. A mark
/// whose operators are malformed does not draw, which any rendering catches. A
/// mark whose *geometry* is wrong draws perfectly and in the wrong place — half
/// a line outside the box it was meant to tick, or a ring whose ends do not
/// meet — and a file that opens everywhere and looks nearly right is exactly
/// the kind of wrong nobody reports. So the geometry is checked as geometry,
/// point by point, before anything is written at all.
@Suite("Marks")
struct MarkTests {
    // MARK: - Fixtures

    /// One page with a line of text on it and resources of its own.
    private static func plain() -> Data {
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
            (Please tick the box that applies.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page with no `/Resources` anywhere — neither its own nor an
    /// ancestor's — which is what a scan run through a minimal writer looks
    /// like, and is the page a mark has to work on above all others.
    private static func bare() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>",
            HandBuiltPDF.stream("", "0.9 g 100 100 200 200 re f"),
        ]).data()
    }

    /// Somewhere on the fixture's paper with nothing else drawn on it, so
    /// anything found there was put there by the mark.
    private static let blank = CGPoint(x: 300, y: 400)

    private static func box(
        _ mark: PDFMarkWriter.Mark, size: PDFMarkWriter.Size = .medium
    ) -> CGRect {
        PDFMarkWriter.frame(for: mark, at: blank, em: 12, size: size)
    }

    /// A mark written onto a document, the way the session writes one.
    private static func add(
        _ mark: PDFMarkWriter.Mark,
        in rect: CGRect,
        color: PDFColor = PDFMarkWriter.ink,
        to data: Data
    ) throws -> Data {
        let page = try #require(PageUnderTest(data: data, page: 0))
        return try PDFMarkWriter.add(mark, in: rect, color: color, toPage: page.page, in: page.file)
    }

    /// Every point a mark's path names, control points included — which bound
    /// the curves as well, since a Bézier never leaves the hull of its own.
    private static func points(of path: [PDFMarkWriter.Segment]) -> [CGPoint] {
        path.flatMap { segment -> [CGPoint] in
            switch segment {
            case let .move(point), let .line(point): [point]
            case let .curve(first, second, end): [first, second, end]
            case .close: []
            }
        }
    }

    /// The smallest rectangle the drawn mark can be in: its path, opened out by
    /// half the pen either side, which is where a stroke actually puts ink.
    private static func inked(_ mark: PDFMarkWriter.Mark, in rect: CGRect) -> CGRect {
        let corners = points(of: PDFMarkWriter.path(for: mark, in: rect))
        guard let first = corners.first else { return .null }
        let pen = mark.isFilled ? 0 : PDFMarkWriter.width(of: mark, in: rect) / 2
        return corners.dropFirst()
            .reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
            .insetBy(dx: -pen, dy: -pen)
    }

    /// The operators of the last stream a page's content is made of, which is
    /// the one the append just added.
    private static func lastStream(ofPage index: Int, in data: Data) throws -> [PDFOperation] {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        let number = try #require(file.contentStreamNumbers(forPage: page).last)
        let stream = try #require(file.object(number).streamValue)
        return PDFContentStream.parse([UInt8](try #require(file.decode(stream))))
    }

    // MARK: - What a mark is made of

    @Test("Every mark draws itself with the operators it is made of", arguments: [
        (PDFMarkWriter.Mark.check, ["q", "RG", "w", "J", "j", "m", "l", "l", "S", "Q"]),
        (PDFMarkWriter.Mark.cross, ["q", "RG", "w", "J", "j", "m", "l", "m", "l", "S", "Q"]),
        (PDFMarkWriter.Mark.line, ["q", "RG", "w", "J", "j", "m", "l", "S", "Q"]),
        (
            PDFMarkWriter.Mark.circle,
            ["q", "RG", "w", "J", "j", "m", "c", "c", "c", "c", "h", "S", "Q"]
        ),
        (PDFMarkWriter.Mark.dot, ["q", "rg", "m", "c", "c", "c", "c", "h", "f", "Q"]),
    ])
    func markOperators(_ mark: PDFMarkWriter.Mark, _ expected: [String]) throws {
        let operations = PDFContentStream.parse(
            [UInt8](PDFMarkWriter.operators(mark, in: Self.box(mark)))
        )
        #expect(operations.map(\.name) == expected, "\(mark.rawValue) is drawn with something else")
    }

    @Test("A mark's stream in the file is the mark, behind the append's own Q")
    func streamInTheFile() throws {
        let mark = PDFMarkWriter.Mark.check
        let updated = try Self.add(mark, in: Self.box(mark), to: Self.plain())
        let written = try Self.lastStream(ofPage: 0, in: updated).map(\.name)
        // The appender opens every stream it adds with a `Q`, pairing the `q`
        // it puts in front of the page's own content, so what the page draws is
        // drawn in the state it opened in rather than the state it left off in.
        #expect(written == ["Q", "q", "RG", "w", "J", "j", "m", "l", "l", "S", "Q"])
    }

    @Test("A mark is drawn in the colour it was asked for")
    func colourReachesTheStream() throws {
        let blue = PDFColor(red: 0.1, green: 0.2, blue: 0.75)
        for mark in PDFMarkWriter.Mark.allCases {
            let operations = PDFContentStream.parse(
                [UInt8](PDFMarkWriter.operators(mark, in: Self.box(mark), color: blue))
            )
            // Stroked marks state a stroking colour and the filled one a
            // filling colour; a mark that stated the wrong kind would set a
            // colour nothing it draws uses.
            let name = mark.isFilled ? "rg" : "RG"
            let setting = try #require(
                operations.first { $0.name == name }, "\(mark.rawValue) sets no \(name)"
            )
            let stated = setting.operands.compactMap(\.doubleValue).map { CGFloat($0) }
            #expect(stated.count == 3)
            #expect(PDFColor.components(stated)?.matches(blue) == true)
        }
    }

    @Test("The default ink is not pure black")
    func inkIsNotBlack() {
        // Near-black, so a mark reads as added to the form rather than printed
        // as part of it. Black would still draw, which is why this is worth
        // stating rather than leaving to whichever constant is written last.
        #expect(!PDFMarkWriter.ink.matches(.black))
        #expect(PDFMarkWriter.ink.red < 0.35)
    }

    // MARK: - Where the geometry lands

    @Test("Every mark's geometry stays inside the rectangle it was given")
    func geometryStaysInside() throws {
        // Square, wide, tall and small, since the inset that leaves room for
        // the pen is the thing most likely to turn a box inside out.
        let boxes = [
            CGRect(x: 100, y: 100, width: 12, height: 12),
            CGRect(x: 100, y: 100, width: 96, height: 14),
            CGRect(x: 100, y: 100, width: 14, height: 96),
            CGRect(x: 100, y: 100, width: 3, height: 3),
        ]

        for mark in PDFMarkWriter.Mark.allCases {
            for box in boxes {
                let ink = Self.inked(mark, in: box)
                // A hundredth of a point of slack, which is finer than any
                // renderer resolves and coarser than the rounding the numbers
                // go out at.
                #expect(
                    box.insetBy(dx: -0.01, dy: -0.01).contains(ink),
                    "\(mark.rawValue) in \(box.width)×\(box.height) puts ink at \(ink)"
                )
                // Containment alone would be satisfied by a mark drawn tiny in
                // the middle of the box, which is not a mark anybody can see.
                #expect(
                    ink.width >= box.width * 0.7,
                    "\(mark.rawValue) in \(box.width)×\(box.height) is drawn too small for it"
                )
            }
        }
    }

    @Test("The ring is four Béziers that close", arguments: [
        PDFMarkWriter.Mark.circle, PDFMarkWriter.Mark.dot,
    ])
    func ringCloses(_ mark: PDFMarkWriter.Mark) throws {
        let box = CGRect(x: 40, y: 40, width: 24, height: 24)
        let path = PDFMarkWriter.path(for: mark, in: box)

        guard case let .move(start) = try #require(path.first) else {
            Issue.record("\(mark.rawValue) does not begin with a move")
            return
        }
        #expect(path.last == .close, "\(mark.rawValue) is left open")

        let curves = path.compactMap { segment -> (CGPoint, CGPoint, CGPoint)? in
            guard case let .curve(first, second, end) = segment else { return nil }
            return (first, second, end)
        }
        #expect(curves.count == 4, "a quarter of a circle is one Bézier, and there are four")

        // The last arc has to arrive back where the first one set off from. It
        // is `h` that joins the ends rather than a cap, and `h` closes to the
        // start of the subpath — so an arc that stopped short would be closed
        // by a straight line across the gap.
        let end = try #require(curves.last).2
        #expect(abs(end.x - start.x) < 0.001 && abs(end.y - start.y) < 0.001)

        // Each arc leaves and arrives on an axis of the ellipse, which is what
        // makes the four of them one smooth curve rather than four bulges.
        for (index, arc) in curves.enumerated() {
            let onAxis = abs(arc.2.x - box.midX) < 0.001 || abs(arc.2.y - box.midY) < 0.001
            #expect(onAxis, "arc \(index) of \(mark.rawValue) ends off the ellipse's axes")
        }
    }

    @Test("A mark is centred on the point it was placed at, at every size")
    func framesAreCentred() {
        let point = CGPoint(x: 210.5, y: 333.25)
        for mark in PDFMarkWriter.Mark.allCases {
            var last: CGRect = .null
            for size in [PDFMarkWriter.Size.small, .medium, .large] {
                let box = PDFMarkWriter.frame(for: mark, at: point, em: 12, size: size)
                #expect(abs(box.midX - point.x) < 0.001 && abs(box.midY - point.y) < 0.001)
                if !last.isNull {
                    // Each step is bigger than the one below it and contains
                    // it, which is what makes the three a choice of size rather
                    // than three different marks.
                    #expect(box.width > last.width && box.height > last.height)
                    #expect(box.insetBy(dx: -0.001, dy: -0.001).contains(last))
                }
                last = box
            }
        }
    }

    @Test("A mark is sized off the page's own text")
    func marksAreSizedInEms() {
        // A tick is the size of the type beside it, so a form set in eight
        // point gets an eight-point tick and not a twelve-point one.
        for em in [CGFloat(8), 12, 18] {
            let box = PDFMarkWriter.frame(for: .check, at: .zero, em: em, size: .medium)
            #expect(abs(box.width - em) < 0.001 && abs(box.height - em) < 0.001)
        }
        // A rule to sign above is as long as a signature rather than as wide as
        // a letter, and a ring has to go round a word.
        #expect(PDFMarkWriter.frame(for: .line, at: .zero, em: 12, size: .medium).width == 72)
        #expect(PDFMarkWriter.frame(for: .circle, at: .zero, em: 12, size: .medium).width == 24)
    }

    // MARK: - On the page

    @Test("Every mark reaches the page and is drawn on it", arguments: PDFMarkWriter.Mark.allCases)
    func marksAreDrawn(_ mark: PDFMarkWriter.Mark) throws {
        let original = Self.plain()
        let box = Self.box(mark)
        let updated = try Self.add(mark, in: box, to: original)

        #expect(PageUnderTest.reopens(updated, pages: 1), "\(mark.rawValue) produced an unopenable file")

        let before = try #require(RenderedPage(data: original, page: 0))
        let after = try #require(RenderedPage(data: updated, page: 0))
        // The paper under it was blank, so every dark pixel in the box is the
        // mark. Asking the file what it contains would not do: a stream that is
        // in the file and never drawn extracts perfectly.
        #expect(before.ink(in: box) == 0, "the fixture is not blank where the mark goes")
        #expect(after.ink(in: box) > 0, "\(mark.rawValue) is in the file but draws nothing")

        // And nothing else on the page moved. A mark is appended after what the
        // page already draws, so the words above it are exactly as they were.
        #expect(
            after.differences(from: before, ignoring: box) == 0,
            "\(mark.rawValue) disturbed the rest of the page"
        )
    }

    @Test("A mark works on a page that has no resources at all")
    func bareMarkPage() throws {
        let box = Self.box(.check)
        let updated = try Self.add(.check, in: box, to: Self.bare())
        #expect(PageUnderTest.reopens(updated, pages: 1))
        #expect(try #require(RenderedPage(data: updated, page: 0)).ink(in: box) > 0)

        // Nothing was hung off the page to draw it with. A mark names no font
        // and no picture — it is a path and a colour — so a page that had no
        // `/Resources` still has none, and one that had its own is untouched.
        let file = try PDFFile(data: updated)
        let page = try #require(file.pageReference(at: 0))
        #expect(file.resolve(page).dictionaryValue?["Resources"] == nil)
    }

    @Test("Marking a page leaves its resources alone")
    func resourcesUntouched() throws {
        let original = Self.plain()
        let updated = try Self.add(.circle, in: Self.box(.circle), to: original)

        func resources(of data: Data) throws -> PDFValue {
            let file = try PDFFile(data: data)
            let page = try #require(file.pageReference(at: 0))
            return file.resolve(file.resolve(page).dictionaryValue?["Resources"])
        }
        #expect(try PDFObjectWriter.data(for: resources(of: updated))
            == PDFObjectWriter.data(for: resources(of: original)))
    }

    @Test("Each mark is a stream of its own, and they stack")
    func marksStack() throws {
        let original = Self.plain()
        let file = try PDFFile(data: original)
        let page = try #require(file.pageReference(at: 0))
        let before = file.contentStreamNumbers(forPage: page).count

        let one = try Self.add(.check, in: Self.box(.check), to: original)
        let two = try Self.add(.circle, in: Self.box(.circle), to: one)
        #expect(PageUnderTest.reopens(two, pages: 1))

        let after = try PDFFile(data: two)
        let marked = try #require(after.pageReference(at: 0))
        // Two streams per append: the `q` that goes in front of what the page
        // already draws, and the mark itself.
        #expect(after.contentStreamNumbers(forPage: marked).count == before + 4)

        // Both are drawn, and the second did not take the first one off.
        let rendered = try #require(RenderedPage(data: two, page: 0))
        #expect(rendered.ink(in: Self.box(.check)) > 0)
        #expect(rendered.ink(in: Self.box(.circle)) > 0)
    }

    @Test("A mark only ever adds bytes, which is what undo steps back onto")
    func undoIsTheBytesBefore() throws {
        let original = Self.plain()
        let box = Self.box(.dot)
        let updated = try Self.add(.dot, in: box, to: original)

        // The whole of taking a mark back. The mark is an incremental update
        // appended to the file, so the version before it is the original bytes
        // unchanged — which is what the session hands back, and why undoing a
        // mark cannot leave anything of it behind.
        #expect(updated.count > original.count)
        #expect(updated.prefix(original.count) == original, "the original bytes were rewritten")

        #expect(PageUnderTest.reopens(original, pages: 1))
        #expect(try #require(RenderedPage(data: original, page: 0)).ink(in: box) == 0)
        #expect(try #require(RenderedPage(data: updated, page: 0)).ink(in: box) > 0)
    }

    @Test("Every mark survives a round trip through PDFKit")
    func marksSurvivePDFKit() throws {
        for mark in PDFMarkWriter.Mark.allCases {
            let box = Self.box(mark)
            let updated = try Self.add(mark, in: box, to: Self.plain())
            // PDFKit rewrites the file wholesale — cross-reference streams,
            // object streams, its own object numbering — and a mark that only
            // survived because nothing had reorganised the file around it would
            // be lost the first time anybody saved from Preview.
            let reopened = try #require(PDFDocument(data: updated)?.dataRepresentation())
            #expect(
                try #require(RenderedPage(data: reopened, page: 0)).ink(in: box) > 0,
                "\(mark.rawValue) did not survive being written out again"
            )
        }
    }

    @Test("A mark placed at a size is drawn at that size", arguments: PDFMarkWriter.Mark.allCases)
    func sizeStepsShowOnThePage(_ mark: PDFMarkWriter.Mark) throws {
        let original = Self.plain()
        var previous = 0
        for size in [PDFMarkWriter.Size.small, .medium, .large] {
            let box = Self.box(mark, size: size)
            let rendered = try #require(
                RenderedPage(data: try Self.add(mark, in: box, to: original), page: 0)
            )
            // Counted over the largest box, so the three counts are counts of
            // the same region of paper and a bigger mark means more ink in it
            // rather than a bigger window to look through.
            let ink = rendered.ink(in: Self.box(mark, size: .large))
            #expect(ink > previous, "\(mark.rawValue) at \(size.rawValue) is not bigger than the step below")
            previous = ink
        }
    }
}
