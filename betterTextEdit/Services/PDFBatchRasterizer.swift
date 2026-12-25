import AppKit
import Foundation
import PDFKit

/// Drawing a page to a picture, which is the one thing a batch does that the
/// engine cannot do for itself.
///
/// Everything else `PDFBatchRunner` runs is a question about bytes: what a page
/// says, what its annotations draw, where a header goes. Rasterizing is not. It
/// needs a renderer with a font server behind it and a colour space in front of
/// it, and this app's renderer is PDFKit's — so the operation is handed a
/// function instead, and the function lives here, on the application's side of
/// the line, beside `PDFTextRecognizer` which is here for exactly the same
/// reason. What is on the engine's side is testable without a window server;
/// what is on this side is thin enough to read.
///
/// Held as an object rather than written as a function because of the document.
/// A run asks for page after page of the same file, and building a `PDFDocument`
/// per page would parse the whole file once per page of it — so the last one
/// opened is kept, and a run walks a document in one opening.
///
/// Twice the page's own point size, which is what "Export Pages as Images"
/// already uses: text and rules at 72 dots to the inch do not survive being
/// looked at.
final class PDFBatchRasterizer {
    let scale: CGFloat

    /// The file most recently asked about, and the document opened from it.
    ///
    /// Keyed by the object rather than by its bytes: the runner hands the same
    /// `PDFFile` over for every page of one document and a different one for
    /// the next, so identity answers the question exactly and comparing
    /// megabytes of bytes would answer it expensively.
    ///
    /// The file itself, not an `ObjectIdentifier` of it. A run builds one
    /// `PDFFile` per document and lets it go at the end of that document's
    /// turn, and an identity kept without the object behind it names an address
    /// the next file is free to be allocated at — after which every page of
    /// document two comes out of document one, under document two's name.
    private var opened: (file: PDFFile, document: PDFDocument)?

    init(scale: CGFloat = 2) {
        self.scale = scale
    }

    /// One page as PNG, or nil where it would not draw.
    ///
    /// Nil rather than an error, for the reason the single-document export
    /// takes the same view: a page that will not render is one page absent from
    /// the folder afterwards, and losing the other thirty-nine over it would be
    /// the wrong trade.
    func picture(of file: PDFFile, page index: Int) -> Data? {
        guard let page = document(of: file)?.page(at: index) else { return nil }
        return png(of: page)
    }

    /// The document to draw this file's pages from, parsed once per file.
    func document(of file: PDFFile) -> PDFDocument? {
        if opened?.file !== file {
            guard let document = PDFDocument(data: Data(file.bytes)) else { return nil }
            opened = (file, document)
        }
        return opened?.document
    }

    /// The same as a plain function, which is what an operation is built from.
    var rendering: PDFBatchRunner.Rendering {
        { [self] file, index in picture(of: file, page: index) }
    }

    /// A page drawn to a bitmap and written out as PNG.
    ///
    /// `draw(with:to:)` rather than `thumbnail(of:for:)`, because it is
    /// documented to paint annotations along with the page content — and a
    /// batch that dropped every highlight and every filled-in field would be
    /// one whose pictures did not show the document.
    ///
    /// The box is the one a reader shows, so the bleed and crop marks around a
    /// press-ready page stay out of the picture. A page turned by `/Rotate` is
    /// drawn across an extent its own box never mentions, so the bitmap is
    /// sized by the turn as well — sized from the box alone, a landscape scan
    /// loses its right-hand half off the edge.
    private func png(of page: PDFPage) -> Data? {
        let bounds = page.bounds(for: .cropBox)
        let size = page.rotation % 180 == 0
            ? bounds.size
            : CGSize(width: bounds.height, height: bounds.width)
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        let cg = context.cgContext
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // The scale is the whole of the transform: `draw(with:to:)` already
        // puts the box's origin at the context's own.
        cg.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: cg)
        context.flushGraphics()

        return rep.representation(using: .png, properties: [:])
    }
}
