import CoreGraphics
import CoreText
import Foundation

/// One line of words a recognizer read off a page.
///
/// Injected rather than read here. What does the reading is a system service
/// that wants a rendered bitmap, a model on disk and the better part of a
/// second per page, and none of that belongs underneath a file writer — so the
/// writer is handed the answer instead, and can be held to it exactly.
struct PDFRecognizedLine {
    var text: String
    /// Where the words sit, in the page's own coordinates — y up from the
    /// bottom left, the space every other writer here works in.
    ///
    /// The box is the line's rather than a glyph's: its top is where the caps
    /// reach, its bottom where the descenders fall, and its width is the whole
    /// of what was read. Both of those are what the text set into it is sized
    /// and stretched against.
    var box: CGRect
    /// How sure the recognizer was, from nothing to certain.
    var confidence: Double

    init(text: String, box: CGRect, confidence: Double = 1) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// Writes the words a recognizer found onto the scan they were found on, in
/// text nobody can see.
///
/// This is what "searchable PDF" means, and it is one operator: `3 Tr`, the
/// render mode that neither fills nor strokes. The glyphs are placed, measured,
/// advanced and selected exactly as any others would be, and painted to nobody
/// — so the page still looks like the photograph it is, while ⌘F finds words in
/// it, a drag selects them, and copying gives back text rather than a picture.
///
/// Nothing about the layer is meant to be *read*, which settles most of the
/// design questions. The face can be any face, because no glyph of it is ever
/// drawn; what the face is for is metrics, since the widths are what decide how
/// far each word sits from the last and therefore where the selection lands.
/// The size is not the scanner's idea of a point size but whatever makes the
/// glyphs fill the box the recognizer drew, and the horizontal scale is
/// whatever makes them span its width — because the only thing the invisible
/// text owes the visible ink is to sit on top of it.
enum PDFOCRWriter {
    enum OCRError: LocalizedError {
        case noFont

        var errorDescription: String? {
            switch self {
            case .noFont: "No font on this Mac can be embedded to carry the recognised text."
            }
        }
    }

    /// Below this a line is dropped rather than written.
    ///
    /// A recognizer that is unsure is usually unsure about a smudge, and a
    /// layer built out of smudges is worse than no layer: the words it invents
    /// are found by searches nobody meant to make, and there is nothing on the
    /// page to show why.
    private static let minimumConfidence: Double = 0.3

    /// How far `Tz` may go to make a line span its box.
    ///
    /// A ratio far outside this came from a box that does not describe the
    /// text in it — one word recognized across half a page, or a rule read as
    /// a line of hyphens — and stretching to meet it would put the selection
    /// somewhere the ink is not.
    private static let scaleLimits: ClosedRange<CGFloat> = 0.2 ... 5

    // MARK: - Where the recognizer's coordinates land

    /// The page as the recognizer saw it, and the way back to the page's own
    /// coordinates.
    ///
    /// A scan is rendered the way a reader shows it: the crop box rather than
    /// the sheet, turned by whatever `/Rotate` says. Both of those are between
    /// the recognizer's coordinates and the file's, and this is the one place
    /// that knows it.
    static func seen(page: PDFValue, in file: PDFFile) -> PDFDecorationWriter.Turned {
        PDFDecorationWriter.turned(
            file.cropBox(forPage: page),
            by: file.inherited("Rotate", forPage: page).intValue ?? 0
        )
    }

    /// Where a box stated as a fraction of the render lands on the page.
    ///
    /// Vision normalizes to the image it was handed, origin at the bottom left
    /// and y increasing upwards — which is the same way round as PDF's own
    /// coordinates. So there is no flip to make, and making one is the classic
    /// way to write an OCR layer that reads correctly and sits upside down.
    ///
    /// What there *is* is an offset. The render is of the crop box, and a page
    /// whose crop box does not start at the origin puts every word that much
    /// further along than the fraction says. A page turned by `/Rotate` is
    /// rendered turned as well, so the fractions come back in the coordinates
    /// the reader was looking at and have to be carried back into the file's.
    static func box(of normalized: CGRect, seenAs turned: PDFDecorationWriter.Turned) -> CGRect {
        let seen = CGRect(
            x: turned.box.minX + normalized.minX * turned.box.width,
            y: turned.box.minY + normalized.minY * turned.box.height,
            width: normalized.width * turned.box.width,
            height: normalized.height * turned.box.height
        )
        return seen.applying(turned.transform)
    }

    // MARK: - What still needs recognizing

    /// Whether a page already has a text layer worth the name.
    ///
    /// Two ways it can, and both have to count. Text a reader paints to nobody
    /// is one: mode 3 is what an OCR layer is made of, so a page carrying one
    /// has been through this already, and a second pass would leave every word
    /// on it twice — found twice by a search, and selected twice by a drag.
    /// Text the engine can read back to characters is the other, and that is a
    /// page somebody typed rather than photographed.
    ///
    /// What is deliberately not enough is glyphs alone. A page can draw words
    /// out of a font that states no way back from its own codes — which is
    /// legible, and is not a layer anything can search — and a scan with a
    /// stamp like that on it still has everything under the stamp to recognise.
    /// Those runs are handled a line at a time instead, by not writing over
    /// them.
    static func hasTextLayer(_ model: PDFPageText) -> Bool {
        if model.runs.contains(where: { !$0.isVisible && $0.text.contains { !$0.isWhitespace } }) {
            return true
        }
        return PDFTextLines.group(model.runs.filter(\.isVisible)).contains(where: \.isEditable)
    }

    /// The pages of a file a recognizer would have something to do on.
    static func pagesWithoutText(in file: PDFFile) -> [Int] {
        (0 ..< file.pageCount).filter { index in
            guard let page = file.pageReference(at: index) else { return false }
            return !hasTextLayer(PDFTextReader.read(page: page, in: file))
        }
    }

    // MARK: - Writing the layer

    /// Puts an invisible text layer on every page it was given words for, and
    /// hands back the whole file.
    ///
    /// One revision however many pages it covers, and one embedding shared
    /// between all of them. Not for tidiness: a font embedded per page is a
    /// whole font program per page, and separate writes could not share one
    /// anyway — each would build on the bytes the last produced, with no way to
    /// reach back into the object it wrote. It is also what makes recognizing a
    /// forty-page scan one step to undo rather than forty.
    ///
    /// Pages that already have a text layer are skipped here rather than by
    /// the caller. The caller's list is a list of pages worth *looking* at;
    /// whether a page has words in it already is a question about the file, and
    /// the answer has to be the one the writer acts on or a mistake upstream
    /// shows up as a document that says everything twice.
    static func apply(_ recognized: [Int: [PDFRecognizedLine]], in file: PDFFile) throws -> Data {
        guard let choice = face() else { throw OCRError.noFont }
        guard let setter = PDFTextSetter(font: choice, original: PDFFontInfo()),
              let metrics = Metrics(choice)
        else { throw PDFTextRewriter.RewriteError.unsupportedFont(choice.displayName) }

        // Everything that will actually be written, settled before a byte is:
        // one embedding has to carry every glyph every page asks for, and page
        // ten wants letters page nine never did.
        var planned: [Page] = []
        for index in recognized.keys.sorted() {
            guard let lines = recognized[index], !lines.isEmpty,
                  let page = file.pageReference(at: index)
            else { continue }

            let model = PDFTextReader.read(page: page, in: file)
            guard !hasTextLayer(model) else { continue }

            let turned = seen(page: page, in: file)
            let drawn = model.runs.filter { $0.isVisible && $0.text.contains { !$0.isWhitespace } }
            let placed = lines.compactMap {
                place($0, seenAs: turned, clearOf: drawn, setter: setter, metrics: metrics)
            }
            guard !placed.isEmpty else { continue }
            planned.append(Page(reference: page, turned: turned, lines: placed))
        }
        guard !planned.isEmpty else { throw PDFIncrementalWriter.WriteError.nothingToWrite }

        var writer = PDFIncrementalWriter(file: file)

        var glyphs: [CGGlyph: String] = [:]
        for page in planned {
            for line in page.lines { glyphs.merge(line.mapping) { current, _ in current } }
        }
        // `/ToUnicode` comes out of this mapping, and it is the whole of what
        // makes the layer worth writing: an Identity-H code is a glyph id and
        // says nothing about what letter it stands for, so without the CMap the
        // words would be as unsearchable as the picture underneath them.
        guard let reference = PDFFontEmbedder.embed(
            postScriptName: choice.postScriptName, usedGlyphs: glyphs, into: &writer
        ) else { throw PDFTextRewriter.RewriteError.unsupportedFont(choice.displayName) }

        for page in planned {
            let name = try PDFPageResources.add(
                reference, to: "Font", ofPage: page.reference, in: file, into: &writer
            )
            try PDFContentAppender.append(
                body(page.lines, font: name, seenAs: page.turned),
                toPage: page.reference, in: file, into: &writer
            )
        }
        return try writer.build()
    }

    // MARK: - One page's worth

    private struct Page {
        var reference: PDFValue
        var turned: PDFDecorationWriter.Turned
        var lines: [Placed]
    }

    /// A recognized line worked out into the operators that will set it.
    private struct Placed {
        var bytes: Data
        var mapping: [CGGlyph: String]
        var size: CGFloat
        /// `Tz`, as the percentage the operator is stated in.
        var scale: CGFloat
        /// Where the pen starts, in the coordinates the page is seen in.
        var origin: CGPoint
    }

    /// What the face says about its own proportions, which is what turns a box
    /// into a size.
    private struct Metrics {
        /// The share of an em between the top of a capital and the bottom of a
        /// descender — the extent a recognizer's box is drawn around.
        var span: CGFloat
        /// The share of an em below the baseline.
        var descent: CGFloat

        init?(_ choice: PDFFontEmbedder.Choice) {
            let font = CTFontCreateWithName(choice.postScriptName as CFString, 1000, nil)
            descent = CTFontGetDescent(font) / 1000
            let cap = CTFontGetCapHeight(font) / 1000
            span = cap + descent
            guard span > 0 else { return nil }
        }
    }

    /// Turns one recognized line into the operators that will set it, or
    /// nothing where it should not be set at all.
    private static func place(
        _ line: PDFRecognizedLine,
        seenAs turned: PDFDecorationWriter.Turned,
        clearOf drawn: [PDFTextRun],
        setter: PDFTextSetter,
        metrics: Metrics
    ) -> Placed? {
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, line.confidence >= minimumConfidence else { return nil }

        // A page can carry words the engine will not offer for editing — a
        // subset font that says nothing about its own codes — and still be
        // perfectly legible. Those are real text, they are already selectable,
        // and a recognition of the same ink laid over them would double it.
        let box = line.box.standardized
        guard !drawn.contains(where: { $0.bounds.intersects(box) }) else { return nil }

        // Laid out in the coordinates the page is seen in, and carried back by
        // one `cm` at the top of the stream — the same way a running head is
        // placed. A line read off a page turned a quarter runs up the sheet in
        // the file's own space, and there is nothing to be gained by writing a
        // rotated text matrix per line when the whole layer is turned the same
        // way.
        let seen = box.applying(turned.transform.inverted())
        guard seen.width > 0, seen.height > 0 else { return nil }
        guard let setting = setter.set(text), setting.width > 0 else { return nil }

        // The box spans caps to descenders, so the size that fills it is the
        // one whose own such span is the box's height — and the baseline sits a
        // descender's depth up from the bottom edge.
        let size = seen.height / metrics.span
        let natural = setting.width / 1000 * size
        let scale = min(max(seen.width / natural, scaleLimits.lowerBound), scaleLimits.upperBound)

        return Placed(
            bytes: setting.bytes,
            mapping: setting.mapping,
            size: size,
            scale: scale * 100,
            origin: CGPoint(x: seen.minX, y: seen.minY + size * metrics.descent)
        )
    }

    /// One page's layer, as one stream's worth of operators.
    private static func body(
        _ lines: [Placed], font name: String, seenAs turned: PDFDecorationWriter.Turned
    ) -> Data {
        var out = "q\n"
        if turned.transform != .identity { out += matrix(turned.transform) + " cm\n" }
        out += "BT\n"

        // The render mode first, and before any show operator there is: `3 Tr`
        // is the whole of what makes this a layer rather than a second printing
        // of the page over the scan. The rest is stated for the reason it is
        // stated everywhere else here — a page's streams are one program, this
        // one begins in whatever state the page left, and spacing or rise left
        // set by the page above would widen and shift every line of this.
        out += "3 Tr\n0 Tc 0 Tw 0 Ts\n"

        for line in lines {
            out += "\(PDFObjectWriter.escaped(name: name)) \(number(line.size)) Tf\n"
            // Per line rather than once: the stretch that makes one line span
            // its box is not the stretch that makes the next span its own.
            out += "\(number(line.scale)) Tz\n"
            out += "1 0 0 1 \(number(line.origin.x)) \(number(line.origin.y)) Tm\n"
            out += "<" + line.bytes.map { String(format: "%02X", $0) }.joined() + "> Tj\n"
        }

        return Data((out + "ET\nQ\n").utf8)
    }

    /// The face the layer is set in.
    ///
    /// Helvetica by preference, and the preference hardly matters: not one of
    /// these glyphs is ever painted. What the face is for is its widths, which
    /// decide where inside the box each word ends up and therefore what a drag
    /// across the picture selects — so what does matter is that it is a face
    /// every Mac has, so that the same scan recognized on two machines gets a
    /// layer with the same geometry.
    private static func face() -> PDFFontEmbedder.Choice? {
        let fonts = PDFFontEmbedder.availableFonts()
        return fonts.first { $0.postScriptName == "Helvetica" }
            ?? fonts.first { !$0.isBold && !$0.isItalic }
            ?? fonts.first
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }

    private static func matrix(_ transform: CGAffineTransform) -> String {
        [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
            .map(PDFObjectWriter.number)
            .joined(separator: " ")
    }
}
