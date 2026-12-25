import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing

/// One PDF to test against, with what is known about it.
struct CorpusFile: Sendable, CustomTestStringConvertible {
    let name: String
    let data: Data
    /// Whether the file is expected to carry text this engine can edit. A scan
    /// has none, and proving that it is *correctly* found to have none is worth
    /// as much as proving the opposite elsewhere.
    let hasEditableText: Bool
    /// Whether its cross-reference table is expected to need rebuilding, which
    /// is what makes it readable but not writable.
    let isDamaged: Bool

    var testDescription: String { name }
}

/// The documents every test runs against.
///
/// Generated rather than committed, for three reasons. A PDF checked into a
/// repository is a binary nobody reviews, so it rots without anyone noticing.
/// The generators state in code what each file is *for* — a two-column page, a
/// page whose content is nested in a form, a page with a broken cross-reference
/// table — which a binary cannot. And the set costs a few milliseconds to
/// build, against the several megabytes a real corpus would add to every clone.
///
/// What generation cannot supply is the real world: LaTeX's ligature handling,
/// Word's font subsetting, a scanner's idea of a page. So anything dropped into
/// `betterTextEditTests/Corpus` is picked up as well, and that directory is
/// ignored by git. Point `BTE_CORPUS_DIR` somewhere else to use a different
/// pile. Every test is written to run against a file it has never seen, so
/// adding one is the whole of the work.
enum Corpus {
    /// Built once. Nearly every test wants the whole set, and generating a PDF
    /// several dozen times over would dominate the suite's running time.
    static let files: [CorpusFile] = generated() + discovered()

    /// Just the ones with text to edit, which is what most tests want.
    static let editable: [CorpusFile] = files.filter(\.hasEditableText)

    // MARK: - Generated

    private static func generated() -> [CorpusFile] {
        var out: [CorpusFile] = []

        func add(_ name: String, _ data: Data, editable: Bool = true, damaged: Bool = false) {
            guard !data.isEmpty else { return }
            out.append(CorpusFile(name: name, data: data, hasEditableText: editable, isDamaged: damaged))
        }

        let report = report()
        add("report", report)

        // The same document written out again by PDFKit, which reorganises it
        // into cross-reference streams and object streams. Two files, the same
        // words, structurally almost nothing in common.
        if let reopened = PDFDocument(data: report)?.dataRepresentation() {
            add("report-via-pdfkit", reopened)
        }

        add("columns", columns())
        add("aligned", aligned())
        add("rotated", rotated())
        add("base14", base14())
        add("form-nested", formNested())
        add("boxed-form", boxedForm())
        add("clipped", clipped())
        add("scaled", scaled())
        add("two-pages", twoPages())
        add("two-pages-apart", twoPagesApart())
        add("narrow-column", narrowColumn())
        add("scanned", scanned(), editable: false)
        add("ocr-layer", ocrLayer())
        add("unwrapped-transform", unwrappedTransform())
        add("damaged", damaged(report), damaged: true)

        return out
    }

    /// The ordinary case: a heading, a paragraph, an indented paragraph, and a
    /// centred line. Whatever else is added, this is the one that has to work.
    private static func report() -> Data {
        page { context in
            text("Quarterly Report", in: context, rect: CGRect(x: 72, y: 700, width: 468, height: 40),
                 size: 18, bold: true)
            text("""
            The committee reviewed the operating results for the quarter and found them \
            consistent with the guidance issued in March. Revenue grew by eleven percent \
            against the comparable period, driven principally by the renewals cohort and \
            by a smaller contribution from new logos in the northern region.
            """, in: context, rect: CGRect(x: 72, y: 590, width: 468, height: 100))
            text("""
            Costs rose more slowly than revenue for the third consecutive quarter. \
            Headcount was broadly flat, and the savings from the consolidation of the two \
            smaller offices began to appear in the June figures.
            """, in: context, rect: CGRect(x: 72, y: 470, width: 468, height: 100), indent: 24)
            text("Prepared for the board", in: context,
                 rect: CGRect(x: 72, y: 410, width: 468, height: 20), alignment: .center)
        }
    }

    /// A heading over a column set to well under half the page, with a caption
    /// away to the right of both.
    ///
    /// The heading is one line, so it states no width of its own, and the page's
    /// margins state the wrong one: text reaches nearly to the right edge, so a
    /// column taken from the page would be twice what anything here is actually
    /// set to. What the heading's column is, is what the paragraphs under it
    /// were wrapped to — the only thing on the page that states a width at all.
    private static func narrowColumn() -> Data {
        page { context in
            text("Field Notes", in: context, rect: CGRect(x: 72, y: 700, width: 240, height: 30),
                 size: 16, bold: true)
            text("""
            The column here is set to rather less than half the width of the page, so \
            that a line inferred from the page's own margins would run out well past \
            where any of this text stops.
            """, in: context, rect: CGRect(x: 72, y: 560, width: 240, height: 120))
            text("""
            A second paragraph sits under the first at the same left edge and the same \
            width, so that the column is stated by more than one thing.
            """, in: context, rect: CGRect(x: 72, y: 420, width: 240, height: 120))
            text("A caption away to the right", in: context,
                 rect: CGRect(x: 380, y: 700, width: 160, height: 40))
        }
    }

    /// Two columns at the same size and the same leading. Nothing but the gap
    /// between them says they are separate, which is exactly the case a
    /// paragraph grouper gets wrong.
    private static func columns() -> Data {
        page { context in
            text("""
            The first column carries on for several lines so that the grouping has \
            something with a settled leading to work from, rather than a single line.
            """, in: context, rect: CGRect(x: 60, y: 560, width: 230, height: 180))
            text("""
            The second column sits beside the first at the same size and the same \
            leading, and belongs to none of it.
            """, in: context, rect: CGRect(x: 320, y: 560, width: 230, height: 180))
        }
    }

    /// Centred and right-aligned paragraphs, which rewrap only if the alignment
    /// is recognised — placing their lines from the left edge would ragged them.
    private static func aligned() -> Data {
        page { context in
            text("""
            This paragraph is centred, and runs to enough lines that the centring is \
            something the grouper can actually see rather than guess at.
            """, in: context, rect: CGRect(x: 106, y: 600, width: 400, height: 120), alignment: .center)
            text("""
            This paragraph is set against the right margin, and likewise runs long \
            enough for its right edge to be evidence of anything.
            """, in: context, rect: CGRect(x: 106, y: 450, width: 400, height: 120), alignment: .right)
        }
    }

    /// Text on its side. Grouping declines to stack it, and a test says so.
    private static func rotated() -> Data {
        page { context in
            context.saveGState()
            context.translateBy(x: 300, y: 200)
            context.rotate(by: .pi / 2)
            text("Turned through a right angle", in: context,
                 rect: CGRect(x: 0, y: 0, width: 300, height: 40))
            context.restoreGState()
        }
    }

    /// A form whose `/BBox` is drawn tightly around its text, so there is
    /// somewhere just outside it to move to.
    ///
    /// `form-nested` has a box the size of the page and cannot show the
    /// difference between honouring it and ignoring it. This one crops to the
    /// paragraph, which is what a real stamp, header or letterhead form does.
    ///
    /// The text is `form-nested`'s, deliberately. Lines written by hand tend
    /// not to fill their column the way wrapped text does, and a short line in
    /// the middle of a paragraph is — correctly — read as a break the writer
    /// meant, after which the paragraph will not rewrap at all. Borrowing
    /// lines already known to be classified as wraps keeps this fixture about
    /// the box and nothing else.
    private static func boxedForm() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /XObject << /Fm0 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", "/Fm0 Do"),
            HandBuiltPDF.stream("""
            /Type /XObject /Subtype /Form /BBox [60 650 550 720] \
            /Resources << /Font << /F1 6 0 R >> >>
            """, """
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (Everything on this page is drawn through a form, which is where the) Tj
            T*
            (content of a page printed by macOS lives, and where a reader that) Tj
            T*
            (only looks at the page's own stream will find nothing whatever.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page that clips before it sets its text, and a second paragraph
    /// outside the clip that is unaffected by it.
    ///
    /// `q ... re W n ... Q` is how every clip in every PDF is written, and
    /// until now the reader walked straight past all four operators. The
    /// paragraph inside the clip has a real edge it cannot be moved past; the
    /// one after the `Q` has none, which is what proves the clip was restored
    /// rather than merely never applied. A third sits inside two clips at once,
    /// where the answer has to be the tighter of them — a reader that took the
    /// wider would let text be moved somewhere it is not drawn, which is the
    /// whole failure this is here to prevent.
    private static func clipped() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            q
            60 640 490 80 re W n
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (Everything on this page is drawn through a form, which is where the) Tj
            T*
            (content of a page printed by macOS lives, and where a reader that) Tj
            T*
            (only looks at the page's own stream will find nothing whatever.) Tj
            ET
            Q
            BT
            /F1 12 Tf
            14 TL
            72 500 Td
            (This second paragraph is set after the clip has been restored, so) Tj
            T*
            (nothing is keeping it anywhere and it may be moved as freely as) Tj
            T*
            (any other text on any other page of any other document at all.) Tj
            ET
            q
            60 300 490 120 re W n
            q
            100 300 200 120 re W n
            BT
            /F1 12 Tf
            14 TL
            110 400 Td
            (A third paragraph, set inside two) Tj
            T*
            (clips at once, and confined by) Tj
            T*
            (whichever of them is tighter.) Tj
            ET
            Q
            Q
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page that transforms its coordinates before setting any text, so that
    /// one unit of text space is two points of page space.
    ///
    /// Everything else in the corpus draws under the identity, which makes a
    /// transform that is being ignored look exactly like one that is being
    /// applied. Six-point text under a doubled matrix renders at twelve, and
    /// any measurement that forgets the `cm` comes out half the size it should.
    private static func scaled() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            q
            2 0 0 2 40 60 cm
            BT
            /F1 6 Tf
            7 TL
            16 320 Td
            (Everything on this page is drawn under a transform, so a point of) Tj
            T*
            (text space is two points of page space, and every measurement has) Tj
            T*
            (to come back through it before it means anything at all here.) Tj
            ET
            Q
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// Two pages, because everything else in the corpus has one and a move
    /// between pages has nowhere to go on a document that is only one.
    private static func twoPages() -> Data {
        let sink = NSMutableData()
        guard let consumer = CGDataConsumer(data: sink) else { return Data() }
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(consumer: consumer, mediaBox: &media, nil) else { return Data() }

        context.beginPDFPage(nil)
        text("First Page", in: context, rect: CGRect(x: 72, y: 700, width: 468, height: 40),
             size: 18, bold: true)
        text("""
        This paragraph belongs to the first page of the document, and runs to \
        several lines so that there is something with a settled leading to take \
        hold of and move somewhere else entirely.
        """, in: context, rect: CGRect(x: 72, y: 580, width: 468, height: 100))
        context.endPDFPage()

        context.beginPDFPage(nil)
        text("Second Page", in: context, rect: CGRect(x: 72, y: 700, width: 468, height: 40),
             size: 18, bold: true)
        text("""
        The second page starts almost empty, which leaves most of it clear for \
        anything arriving from the first.
        """, in: context, rect: CGRect(x: 72, y: 620, width: 468, height: 60))
        context.endPDFPage()

        context.closePDF()
        return sink as Data
    }

    /// Two pages that name their fonts differently and share one form between
    /// them.
    ///
    /// `two-pages` cannot tell a font being carried between pages from one that
    /// never needed carrying: Core Text emits a single font object for the
    /// document and every page names it the same way, so text moved from one to
    /// the other finds its own font waiting under its own name. Here page one
    /// says `/FA` and page two says `/FB`, and neither has heard of the other's
    /// — so text that arrives without its font arrives as nothing at all.
    ///
    /// They also draw through the same form, which is what a letterhead is. It
    /// holds two paragraphs so that one page can edit one and the other page
    /// the other — the same object reached from two directions in a single
    /// save, which has to end up with both edits rather than whichever page
    /// happened to be written second.
    private static func twoPagesApart() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /FA 7 0 R >> /XObject << /Fm 9 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /FA 12 Tf
            14 TL
            72 700 Td
            (The first page names its font one way and the second page names) Tj
            T*
            (its own another, so a paragraph that travels between them has to) Tj
            T*
            (bring the thing it is set in along with it or arrive as nothing.) Tj
            ET
            /Fm Do
            """),
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /FB 8 0 R >> /XObject << /Fm 9 0 R >> >> /Contents 6 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /FB 12 Tf
            14 TL
            72 700 Td
            (The second page is mostly empty and set in a different face.) Tj
            ET
            /Fm Do
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>",
            HandBuiltPDF.stream("""
            /Type /XObject /Subtype /Form /BBox [0 0 612 792] \
            /Resources << /Font << /FC 7 0 R >> >>
            """, """
            BT
            /FC 10 Tf
            12 TL
            72 200 Td
            (The upper note is drawn through a form that both pages share, so) Tj
            T*
            (whichever page is used to edit it, the change lands in one place.) Tj
            ET
            BT
            /FC 10 Tf
            12 TL
            72 120 Td
            (The lower note sits far enough below to be its own paragraph, and) Tj
            T*
            (so can be edited from the other page without the two colliding.) Tj
            ET
            """),
        ]).data()
    }

    /// A page with a picture on it and not one glyph.
    private static func scanned() -> Data {
        page { context in
            let width = 400, height = 300
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            for index in stride(from: 0, to: pixels.count, by: 4) {
                let value = UInt8((index / 4) % 251)
                pixels[index] = value
                pixels[index + 1] = 255 &- value
                pixels[index + 2] = 128
                pixels[index + 3] = 255
            }
            guard let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let image = CGImage(
                      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  )
            else { return }
            context.draw(image, in: CGRect(x: 100, y: 400, width: 400, height: 300))
        }
    }

    /// A page that transforms its coordinates and never puts them back.
    ///
    /// `scaled` does the same thing inside `q`/`Q`, which is how a careful
    /// writer does it. A great many are not careful: a `cm` at the top of a
    /// page's content, with nothing to restore it, is how converters and
    /// scanner software routinely fit an image or a smaller sheet onto the
    /// paper. Nothing in the page notices, because everything after it was
    /// written in the transformed space — but a stream appended to the page
    /// later inherits the transform, and lands wherever it sends it.
    ///
    /// The text is `form-nested`'s, for the reason `boxed-form` borrows it too:
    /// lines written by hand do not fill their column the way wrapped lines do,
    /// and a rewrap of them moves words between lines that had nothing to do
    /// with what was being tested.
    private static func unwrappedTransform() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            0.5 0 0 0.5 0 396 cm
            BT
            /F1 24 Tf
            28 TL
            144 600 Td
            (Everything on this page is drawn through a form, which is where the) Tj
            T*
            (content of a page printed by macOS lives, and where a reader that) Tj
            T*
            (only looks at the page's own stream will find nothing whatever.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page in the shape an OCR tool leaves one: words that can be read over
    /// a picture of a page, and a text state left dirty behind them.
    ///
    /// `3 Tr` is invisible text, which is how every one of them puts a
    /// searchable layer over a scan — and none of them wraps it in `q`/`Q`,
    /// because nothing they draw afterwards would notice. Render mode, spacing
    /// and horizontal scale are graphics state and survive the `ET`, so they
    /// are still in force for anything appended to the page later. Text added
    /// to a page like this one is the ordinary case, not an exotic one: it is
    /// what a scan is.
    private static func ocrLayer() -> Data {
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
            14 TL
            72 700 Td
            (A caption printed under the picture, which is the only text on) Tj
            T*
            (this page that anybody looking at it can actually see at all.) Tj
            ET
            BT
            /F1 12 Tf
            3 Tr
            2 Tc
            200 Tz
            72 500 Td
            (the recognised words of the scan, drawn invisibly over it) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A file written out by hand, setting its text in a font it does not carry.
    ///
    /// Nothing generated by a renderer looks like this: Core Text embeds a
    /// subset of everything it uses, so it never exercises the base-14 path,
    /// where there is no `/Widths` array and the widths have to come from the
    /// system's own copy of Helvetica.
    private static func base14() -> Data {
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
            14 TL
            72 700 Td
            (The quick brown fox jumps over the lazy dog and keeps running on) Tj
            T*
            (past the fence at the end of the meadow, where the river turns) Tj
            T*
            (sharply to the north and vanishes among the trees before dusk.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page whose content is a form XObject rather than its own stream.
    ///
    /// Not an exotic shape: macOS's own printing puts every page inside one, so
    /// a reader that only looks at a page's own content stream finds nothing at
    /// all on a great many real files.
    private static func formNested() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /XObject << /Fm0 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", "/Fm0 Do"),
            HandBuiltPDF.stream("""
            /Type /XObject /Subtype /Form /BBox [0 0 612 792] \
            /Resources << /Font << /F1 6 0 R >> >>
            """, """
            BT
            /F1 12 Tf
            14 TL
            72 700 Td
            (Everything on this page is drawn through a form, which is where the) Tj
            T*
            (content of a page printed by macOS lives, and where a reader that) Tj
            T*
            (only looks at the page's own stream will find nothing whatever.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A good file with its `startxref` pointed at nothing, which is what a
    /// truncated download or a bad merge produces. It still has to be readable;
    /// it must not be writable, because an incremental save would build on the
    /// damage.
    private static func damaged(_ good: Data) -> Data {
        var bytes = Array(good)
        guard let marker = find(Array("startxref".utf8), in: bytes) else { return Data() }
        var index = marker + "startxref".utf8.count
        while index < bytes.count, bytes[index] == 0x0A || bytes[index] == 0x0D { index += 1 }
        while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
            bytes[index] = 0x39
            index += 1
        }
        return Data(bytes)
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        for start in stride(from: haystack.count - needle.count, through: 0, by: -1)
        where Array(haystack[start ..< start + needle.count]) == needle {
            return start
        }
        return nil
    }

    // MARK: - Drawing

    private static func page(
        size: CGSize = CGSize(width: 612, height: 792),
        draw: (CGContext) -> Void
    ) -> Data {
        let sink = NSMutableData()
        guard let consumer = CGDataConsumer(data: sink) else { return Data() }
        var media = CGRect(origin: .zero, size: size)
        guard let context = CGContext(consumer: consumer, mediaBox: &media, nil) else { return Data() }
        context.beginPDFPage(nil)
        draw(context)
        context.endPDFPage()
        context.closePDF()
        return sink as Data
    }

    private static func text(
        _ string: String,
        in context: CGContext,
        rect: CGRect,
        size: CGFloat = 11,
        bold: Bool = false,
        alignment: CTTextAlignment = .left,
        indent: CGFloat = 0
    ) {
        let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)

        // The settings hold pointers to their values for as long as the style
        // is being created, so the storage is explicit rather than a borrowed
        // `&local` that the compiler is free to stop keeping alive.
        let alignmentValue = UnsafeMutablePointer<CTTextAlignment>.allocate(capacity: 1)
        let indentValue = UnsafeMutablePointer<CGFloat>.allocate(capacity: 1)
        let spacingValue = UnsafeMutablePointer<CGFloat>.allocate(capacity: 1)
        defer {
            alignmentValue.deallocate()
            indentValue.deallocate()
            spacingValue.deallocate()
        }
        alignmentValue.pointee = alignment
        indentValue.pointee = indent
        spacingValue.pointee = 3

        let settings = [
            CTParagraphStyleSetting(
                spec: .alignment,
                valueSize: MemoryLayout<CTTextAlignment>.size, value: alignmentValue
            ),
            CTParagraphStyleSetting(
                spec: .firstLineHeadIndent,
                valueSize: MemoryLayout<CGFloat>.size, value: indentValue
            ),
            CTParagraphStyleSetting(
                spec: .lineSpacingAdjustment,
                valueSize: MemoryLayout<CGFloat>.size, value: spacingValue
            ),
        ]
        let style = CTParagraphStyleCreate(settings, settings.count)

        let attributed = NSAttributedString(string: string, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTParagraphStyleAttributeName as NSAttributedString.Key: style,
            kCTForegroundColorAttributeName as NSAttributedString.Key:
                CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ])

        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil
        )
        CTFrameDraw(frame, context)
    }

    // MARK: - Discovered

    private static func discovered() -> [CorpusFile] {
        let directory: URL
        if let override = ProcessInfo.processInfo.environment["BTE_CORPUS_DIR"] {
            directory = URL(fileURLWithPath: override)
        } else {
            directory = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("Corpus")
        }

        guard let found = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return [] }

        return found
            .filter { $0.pathExtension.lowercased() == "pdf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                // Nothing is assumed about a file that was dropped in: whether
                // it has editable text is discovered, not declared, so a scan
                // and a report can sit in the same directory.
                let hasText = PageUnderTest(data: data, page: 0)?.blocks.isEmpty == false
                let damaged = (try? PDFFile(data: data))?.isRepaired ?? true
                return CorpusFile(
                    name: "local/\(url.deletingPathExtension().lastPathComponent)",
                    data: data, hasEditableText: hasText, isDamaged: damaged
                )
            }
    }
}

// MARK: - Writing one out by hand

/// A PDF assembled a line at a time, so a test can state exactly what structure
/// it wants instead of hoping a renderer happens to produce it.
///
/// Deliberately the simplest file that is still valid: one classic
/// cross-reference table, no compression, no object streams. The harder
/// structures are reached through the generated files instead, which is the
/// right way round — those come out of the same machinery real documents do.
struct HandBuiltPDF {
    /// Object bodies in order, so the first is object 1.
    var objects: [String]

    /// The generation each object is written at, defaulting to zero.
    ///
    /// A file that has lived through deletions and free-list reuse carries
    /// generations above zero, and every reference into it names one, so the
    /// bodies have to spell `4 3 R` where they would otherwise say `4 0 R`.
    /// Nothing here checks that they do — a fixture is allowed to be wrong on
    /// purpose.
    var generations: [Int] = []

    static func stream(_ dictionary: String, _ body: String) -> String {
        let bytes = Array(body.utf8)
        return "<< \(dictionary) /Length \(bytes.count) >>\nstream\n\(body)\nendstream"
    }

    private func generation(_ index: Int) -> Int {
        index < generations.count ? generations[index] : 0
    }

    func data() -> Data {
        var out = Data("%PDF-1.4\n".utf8)
        // The binary comment that tells anything transferring the file that it
        // is not text.
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(out.count)
            out.append(Data("\(index + 1) \(generation(index)) obj\n\(body)\nendobj\n".utf8))
        }

        let start = out.count
        out.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for (index, offset) in offsets.enumerated() {
            out.append(Data(String(format: "%010d %05d n \n", offset, generation(index)).utf8))
        }
        out.append(Data("""
        trailer
        << /Size \(objects.count + 1) /Root 1 0 R >>
        startxref
        \(start)
        %%EOF

        """.utf8))
        return out
    }
}
