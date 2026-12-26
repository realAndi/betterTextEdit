import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// Paper in, PDF out: the arithmetic that decides what shape a scanned page is,
/// and the two corrections that make a photograph of a sheet worth reading.
///
/// Nothing here asks a camera, a scanner or Vision for anything. What a
/// recognizer makes of a photograph is not a fact a suite can assert — it is a
/// model on disk that changes with the operating system — so the four corners
/// of the sheet arrive as a value, exactly as the recognized lines do for the
/// OCR layer, and what is tested is everything downstream: that a quad which is
/// worth correcting is corrected, that one which isn't leaves the picture
/// untouched, that photographed paper comes back to white without the ink being
/// crushed to black, and that the document built from the result is a real PDF
/// with the pages the right shape and the pictures filling them.
@Suite("Scanning")
struct ScanTests {
    private static let context = CIContext()

    // MARK: - Fixtures

    /// A picture of one flat colour, encoded the way one on disk would be.
    private static func picture(
        _ width: Int, _ height: Int, as type: UTType = .png,
        colour: (CGFloat, CGFloat, CGFloat) = (0.2, 0.4, 0.6)
    ) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: colour.0, green: colour.1, blue: colour.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  out, type.identifier as CFString, 1, nil
              )
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A flat sheet with one corner marked, so that where the mark comes out
    /// says whether the correction put the page back the right way round.
    private static func sheet(
        _ size: CGSize, paper: CGFloat = 1, ink: CGFloat = 0
    ) -> CIImage {
        let page = CIImage(color: CIColor(red: paper, green: paper, blue: paper))
            .cropped(to: CGRect(origin: .zero, size: size))
        // Up in the left-hand corner, and well clear of the edges so that the
        // resampling either side of a correction cannot smear it out.
        let mark = CIImage(color: CIColor(red: ink, green: ink, blue: ink))
            .cropped(to: CGRect(
                x: size.width * 0.05, y: size.height * 0.83,
                width: size.width * 0.2, height: size.height * 0.12
            ))
        return mark.composited(over: page)
    }

    /// That sheet photographed at an angle: the page pushed into a keystone and
    /// the desk showing around it.
    ///
    /// Built by *applying* a perspective rather than by describing one, so the
    /// four corners the correction is given are the four corners the page
    /// actually went to and not an approximation of them.
    private static func photographed(
        _ page: CIImage, quad: ScanCleanup.Quad, desk: CGFloat = 0.35
    ) -> CIImage {
        let frame = page.extent
        let placed = quad.placed(in: frame)

        let transform = CIFilter.perspectiveTransform()
        transform.inputImage = page
        transform.topLeft = placed.topLeft
        transform.topRight = placed.topRight
        transform.bottomLeft = placed.bottomLeft
        transform.bottomRight = placed.bottomRight

        let background = CIImage(color: CIColor(red: desk, green: desk, blue: desk))
            .cropped(to: frame)
        guard let skewed = transform.outputImage else { return background }
        return skewed.composited(over: background).cropped(to: frame)
    }

    /// What one point of a picture actually came out, stated as a fraction of
    /// the picture so that a correction changing its size doesn't change where
    /// the question lands.
    private static func sample(_ image: CIImage, at fraction: CGPoint) -> CGFloat? {
        let extent = image.extent
        guard ScanCleanup.measurable(extent) else { return nil }
        let point = CGPoint(
            x: extent.minX + fraction.x * extent.width,
            y: extent.minY + fraction.y * extent.height
        )
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            image,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: point.x.rounded(.down), y: point.y.rounded(.down), width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        // Grey throughout, so one channel is the whole answer.
        return CGFloat(pixel[0]) / 255
    }

    /// Every operation a page draws, across all the streams its `/Contents`
    /// names.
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

    /// The rectangle a page's one picture is drawn into, read back out of the
    /// matrix that places it.
    ///
    /// An image XObject is drawn in a unit square, so the `cm` in front of the
    /// `Do` *is* the rectangle: the scale is the size and the translation is
    /// the corner.
    private static func drawn(in data: Data, page index: Int) throws -> CGRect? {
        let operations = try operations(of: data, page: index)
        guard let shown = operations.firstIndex(where: { $0.name == "Do" }),
              let placed = operations[..<shown].last(where: { $0.name == "cm" }),
              placed.operands.count == 6
        else { return nil }
        let numbers = placed.operands.map { CGFloat($0.doubleValue ?? 0) }
        return CGRect(x: numbers[4], y: numbers[5], width: numbers[0], height: numbers[3])
    }

    // MARK: - What paper the pages are cut from

    @Test("Where the Mac says it is decides the paper")
    func picksPaperByRegion() {
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "en_US")) == .letter)
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "es_MX")) == .letter)
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "en_GB")) == .a4)
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "de_DE")) == .a4)
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "ja_JP")) == .a4)
        // A locale that names no region at all still has to produce a page.
        #expect(PDFScanAssembly.Paper.preferred(for: Locale(identifier: "")) == .a4)
    }

    @Test("A page keeps the picture’s proportions and fits the paper")
    func cutsThePageToThePicture() {
        for paper in [PDFScanAssembly.Paper.letter, .a4] {
            for size in [
                CGSize(width: 2550, height: 3300),
                CGSize(width: 3024, height: 4032),
                CGSize(width: 1000, height: 1000),
                CGSize(width: 4032, height: 3024),
            ] {
                let page = PDFScanAssembly.page(for: size, on: paper)
                #expect(
                    abs(page.width / page.height - size.width / size.height) < 0.0001,
                    "a \(size) picture became a \(page) page"
                )
                // Inside the paper both ways, whichever way round the paper had
                // to be turned to meet it.
                #expect(max(page.width, page.height) <= paper.long + 0.0001)
                #expect(min(page.width, page.height) <= paper.short + 0.0001)
                // And touching it on one edge: a page smaller than it needs to
                // be prints small for no reason.
                let touches = abs(max(page.width, page.height) - paper.long) < 0.0001
                    || abs(min(page.width, page.height) - paper.short) < 0.0001
                #expect(touches, "a \(page) page is nowhere near a \(paper.short) by \(paper.long) sheet")
            }
        }
    }

    @Test("A picture the shape of the paper is cut to exactly the paper")
    func matchesThePaperExactly() {
        // 2550 by 3300 is Letter scanned at three hundred dots to the inch,
        // which is what a scanner produces and what recognition wants.
        let page = PDFScanAssembly.page(for: CGSize(width: 2550, height: 3300), on: .letter)
        #expect(abs(page.width - 612) < 0.0001)
        #expect(abs(page.height - 792) < 0.0001)
    }

    @Test("A landscape picture turns the paper rather than being turned itself")
    func turnsThePaper() {
        let page = PDFScanAssembly.page(for: CGSize(width: 3300, height: 2550), on: .letter)
        #expect(abs(page.width - 792) < 0.0001)
        #expect(abs(page.height - 612) < 0.0001)
    }

    @Test("A picture with no size at all still produces a page")
    func refusesNothingQuietly() {
        let page = PDFScanAssembly.page(for: .zero, on: .a4)
        #expect(page.width == PDFScanAssembly.Paper.a4.short)
        #expect(page.height == PDFScanAssembly.Paper.a4.long)
    }

    // MARK: - The document that comes out

    @Test("Two pictures make a document of two pages, each the shape of its own")
    func assemblesTwoPages() throws {
        let portrait = try #require(Self.picture(600, 900))
        let landscape = try #require(Self.picture(900, 600, as: .jpeg))

        let data = try PDFScanAssembly.document(from: [portrait, landscape], paper: .letter)
        #expect(PageUnderTest.reopens(data, pages: 2))

        let file = try PDFFile(data: data)
        let expected = [
            PDFScanAssembly.page(for: CGSize(width: 600, height: 900), on: .letter),
            PDFScanAssembly.page(for: CGSize(width: 900, height: 600), on: .letter),
        ]
        for index in 0 ..< 2 {
            let page = try #require(file.pageReference(at: index))
            let box = file.mediaBox(forPage: page)
            #expect(abs(box.width - expected[index].width) < 0.001)
            #expect(abs(box.height - expected[index].height) < 0.001)
            #expect(box.minX == 0 && box.minY == 0)

            // The picture covers the page rather than sitting on it: the page
            // was cut to the picture's shape, so anything less would be a band
            // of white and anything more would be off the sheet.
            let drawn = try #require(try Self.drawn(in: data, page: index), "page \(index) draws no picture")
            #expect(abs(drawn.minX) < 0.001)
            #expect(abs(drawn.minY) < 0.001)
            #expect(abs(drawn.width - box.width) < 0.001)
            #expect(abs(drawn.height - box.height) < 0.001)
        }

        // And a reader agrees about the pages, which is the claim that matters:
        // the boxes above are this engine reading its own writing.
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 2)
        let first = try #require(document.page(at: 0)).bounds(for: .mediaBox)
        let second = try #require(document.page(at: 1)).bounds(for: .mediaBox)
        #expect(first.height > first.width)
        #expect(second.width > second.height)
    }

    @Test("A JPEG goes into the document as itself")
    func keepsTheJPEG() throws {
        let photograph = try #require(Self.picture(400, 500, as: .jpeg))
        let data = try PDFScanAssembly.document(from: [photograph], paper: .a4)

        let file = try PDFFile(data: data)
        var found: PDFStream?
        for number in 1 ... max(file.maximumObjectNumber, 1) {
            guard let stream = file.object(number).streamValue,
                  stream.dictionary["Subtype"]?.nameValue == "Image"
            else { continue }
            found = stream
        }
        let image = try #require(found, "the document carries no picture")
        #expect(image.dictionary["Filter"]?.nameValue == "DCTDecode")
        #expect(image.raw == photograph, "the JPEG was re-coded on the way in")
    }

    @Test("A document has to have a page in it")
    func refusesAnEmptyDocument() {
        #expect(throws: PDFScanAssembly.AssemblyError.self) {
            _ = try PDFScanAssembly.document(from: [], paper: .letter)
        }
    }

    @Test("Something that isn’t a picture is refused rather than written")
    func refusesRubbish() {
        #expect(throws: PDFImageWriter.ImageError.self) {
            _ = try PDFScanAssembly.document(from: [Data("not a picture".utf8)], paper: .letter)
        }
    }

    @Test("A picture is measured the way it will be drawn")
    func measuresBeforeEmbedding() throws {
        let picture = try #require(Self.picture(320, 200))
        let size = try #require(PDFImageWriter.size(of: picture))
        #expect(size == CGSize(width: 320, height: 200))
        #expect(PDFImageWriter.size(of: Data("not a picture".utf8)) == nil)
    }

    // MARK: - Straightening

    @Test("A page photographed at an angle comes back square")
    func straightensAPhotograph() throws {
        let page = Self.sheet(CGSize(width: 300, height: 400))
        // A keystone: the top edge of the sheet further away than the bottom,
        // which is what holding a phone over a page produces.
        let quad = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.15, y: 0.98),
            topRight: CGPoint(x: 0.85, y: 0.98),
            bottomLeft: CGPoint(x: 0.02, y: 0.02),
            bottomRight: CGPoint(x: 0.98, y: 0.02)
        )
        let photograph = Self.photographed(page, quad: quad)

        // The premise: the desk shows in the corner of the photograph, and the
        // mark on the sheet is nowhere near the corner of the frame.
        let corner = try #require(Self.sample(photograph, at: CGPoint(x: 0.02, y: 0.97)))
        #expect(abs(corner - 0.35) < 0.15, "the desk isn’t showing at \(corner)")

        let straightened = ScanCleanup.deskewed(photograph, to: quad)
        #expect(straightened.extent != photograph.extent || quad == .whole)

        // The mark was in the top-left fifth of the sheet, so it is in the
        // top-left fifth of the result — and nothing of the desk is left.
        let marked = try #require(Self.sample(straightened, at: CGPoint(x: 0.12, y: 0.88)))
        #expect(marked < 0.25, "the corner of the sheet came out at \(marked)")
        for point in [
            CGPoint(x: 0.85, y: 0.9), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.1, y: 0.1),
        ] {
            let paper = try #require(Self.sample(straightened, at: point))
            #expect(paper > 0.8, "the sheet came out at \(paper) at \(point)")
        }
    }

    @Test("A photograph taken square is left exactly as it was")
    func leavesASquarePhotographAlone() {
        let page = Self.sheet(CGSize(width: 300, height: 400))
        // A quad a hair off the frame, which is what a segmentation returns for
        // a scan that was already flat. Correcting it would resample every
        // sample in the picture to move none of them.
        let square = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.002, y: 0.999),
            topRight: CGPoint(x: 0.998, y: 0.999),
            bottomLeft: CGPoint(x: 0.001, y: 0.001),
            bottomRight: CGPoint(x: 0.999, y: 0.002)
        )
        #expect(!square.isWorthCorrecting)
        #expect(ScanCleanup.deskewed(page, to: square).extent == page.extent)
        #expect(ScanCleanup.deskewed(page, to: .whole).extent == page.extent)
    }

    @Test("A scrap of the frame is not the page, and is refused")
    func refusesASmallQuad() {
        let page = Self.sheet(CGSize(width: 300, height: 400))
        // A tenth of the frame: a book on the desk beside the sheet, or the
        // shadow under it. Cropping to it would throw the page away.
        let scrap = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.1, y: 0.4),
            topRight: CGPoint(x: 0.4, y: 0.4),
            bottomLeft: CGPoint(x: 0.1, y: 0.1),
            bottomRight: CGPoint(x: 0.4, y: 0.1)
        )
        #expect(abs(scrap.area - 0.09) < 0.0001)
        #expect(!scrap.isWorthCorrecting)
        #expect(ScanCleanup.deskewed(page, to: scrap).extent == page.extent)
    }

    @Test("A quad is measured whichever way round its corners were read")
    func measuresAnyQuad() {
        #expect(abs(ScanCleanup.Quad.whole.area - 1) < 0.0001)
        #expect(ScanCleanup.Quad.whole.skew == 0)
        #expect(!ScanCleanup.Quad.whole.isWorthCorrecting)

        let tilted = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.1, y: 0.9),
            topRight: CGPoint(x: 0.9, y: 1),
            bottomLeft: CGPoint(x: 0, y: 0.1),
            bottomRight: CGPoint(x: 0.85, y: 0)
        )
        #expect(tilted.area > 0.6)
        #expect(tilted.skew > 0.1)
        #expect(tilted.isWorthCorrecting)
    }

    // MARK: - Cleaning up

    @Test("Photographed paper comes back to white, and the ink stays ink")
    func bringsThePaperBack() throws {
        // Paper photographed indoors: nothing in the picture is white, and the
        // ink on it is a long way from black.
        let dull = Self.sheet(CGSize(width: 200, height: 260), paper: 0.72, ink: 0.28)
        let paperBefore = try #require(Self.sample(dull, at: CGPoint(x: 0.6, y: 0.5)))
        let inkBefore = try #require(Self.sample(dull, at: CGPoint(x: 0.12, y: 0.88)))
        #expect(abs(paperBefore - 0.72) < 0.02)
        #expect(abs(inkBefore - 0.28) < 0.02)

        // The white point is stated in the space the filters work in rather
        // than in the picture's own, so what can be asserted about it is what
        // it is *for*: the paper rather than the ink, short of white, and
        // without a cast on a page that has none.
        let white = try #require(ScanCleanup.whitePoint(of: dull, using: Self.context))
        #expect(white.red > inkBefore, "the brightest thing in the picture read as \(white.red)")
        #expect(white.red < 0.99)
        #expect(abs(white.red - white.blue) < 0.02, "a grey page came back with a cast")

        let cleaned = ScanCleanup.cleaned(dull, whitePoint: white)
        let paper = try #require(Self.sample(cleaned, at: CGPoint(x: 0.6, y: 0.5)))
        let ink = try #require(Self.sample(cleaned, at: CGPoint(x: 0.12, y: 0.88)))

        #expect(paper > 0.95, "the paper came out at \(paper)")
        #expect(paper - ink > 0.4, "the ink is only \(paper - ink) off the paper")
        // And not thresholded: the point of doing this gently is that a grey
        // stays a grey, so hairlines and anti-aliased type survive.
        #expect(ink > 0.05, "the ink was crushed to \(ink)")
    }

    @Test("A picture with no paper in it is left alone")
    func leavesADarkPictureAlone() throws {
        // Nothing bright enough to be paper: a photograph of a screen, or of
        // the inside of a bag. Sending its brightest sample to white would
        // multiply everything in it and produce a page of noise.
        let dark = Self.sheet(CGSize(width: 120, height: 160), paper: 0.2, ink: 0.05)
        let white = try #require(ScanCleanup.whitePoint(of: dark, using: Self.context))
        #expect(white.red < 0.4)

        let cleaned = ScanCleanup.cleaned(dark, whitePoint: white)
        let sample = try #require(Self.sample(cleaned, at: CGPoint(x: 0.6, y: 0.5)))
        #expect(sample < 0.4, "a dark picture was brightened to \(sample)")
    }

    @Test("Both corrections together take the desk away and leave a readable page")
    func processesAPhotograph() throws {
        let page = Self.sheet(CGSize(width: 300, height: 400), paper: 0.7, ink: 0.25)
        let quad = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.12, y: 0.97),
            topRight: CGPoint(x: 0.88, y: 0.97),
            bottomLeft: CGPoint(x: 0.03, y: 0.03),
            bottomRight: CGPoint(x: 0.97, y: 0.03)
        )
        let photograph = Self.photographed(page, quad: quad, desk: 0.3)
        let processed = ScanCleanup.processed(photograph, quad: quad, using: Self.context)

        let paper = try #require(Self.sample(processed, at: CGPoint(x: 0.6, y: 0.5)))
        let ink = try #require(Self.sample(processed, at: CGPoint(x: 0.12, y: 0.88)))
        #expect(paper > 0.9, "the paper came out at \(paper)")
        #expect(paper - ink > 0.35)
        #expect(processed.extent.minX == 0 && processed.extent.minY == 0)
    }

    // MARK: - All the way through

    @Test("A cleaned page becomes a PDF page of the same proportions")
    func assemblesACleanedPage() throws {
        let page = Self.sheet(CGSize(width: 300, height: 400), paper: 0.75, ink: 0.2)
        let quad = ScanCleanup.Quad(
            topLeft: CGPoint(x: 0.1, y: 0.96),
            topRight: CGPoint(x: 0.9, y: 0.96),
            bottomLeft: CGPoint(x: 0.02, y: 0.04),
            bottomRight: CGPoint(x: 0.98, y: 0.04)
        )
        let processed = ScanCleanup.processed(
            Self.photographed(page, quad: quad), quad: quad, using: Self.context
        )
        let bytes = try #require(ScanCleanup.jpeg(processed, using: Self.context))

        let size = try #require(PDFImageWriter.size(of: bytes))
        #expect(abs(size.width - processed.extent.width) < 1)
        #expect(abs(size.height - processed.extent.height) < 1)

        let document = try PDFScanAssembly.document(from: [bytes], paper: .letter)
        #expect(PageUnderTest.reopens(document, pages: 1))

        let file = try PDFFile(data: document)
        let box = file.mediaBox(forPage: try #require(file.pageReference(at: 0)))
        #expect(
            abs(box.width / box.height - size.width / size.height) < 0.001,
            "a \(size) page became a \(box.size) one"
        )
        #expect(try Self.drawn(in: document, page: 0) == CGRect(origin: .zero, size: box.size))

        // Nothing was recognised on it yet, which is what makes the offer of a
        // recognition pass the next thing worth making.
        #expect(PDFOCRWriter.pagesWithoutText(in: file) == [0])
    }

    @Test("The pictures arrive as one appended revision on the sheet they were cut to")
    func writesOneRevision() throws {
        let images = try (0 ..< 3).map { _ in try #require(Self.picture(200, 260)) }
        let data = try PDFScanAssembly.document(from: images, paper: .a4)
        #expect(PageUnderTest.reopens(data, pages: 3))

        // The seed is a document in its own right, and the pictures are the
        // update appended to it — so exactly two of these, as any file written
        // by this engine has one per revision.
        var marks = 0
        var index = data.startIndex
        while let found = data.range(of: Data("%%EOF".utf8), in: index ..< data.endIndex) {
            marks += 1
            index = found.upperBound
        }
        #expect(marks == 2, "the document was written in \(marks) revisions")
    }
}
