import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing

/// Something with the detail of a photograph: smooth colour with noise in it.
private func photograph(_ width: Int, _ height: Int) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
    var noise: UInt32 = 1
    for y in 0 ..< height {
        for x in 0 ..< width {
            noise = noise &* 1_664_525 &+ 1_013_904_223
            let grain = Int(noise >> 28)
            let i = (y * width + x) * 4
            pixels[i] = UInt8(clamping: x * 200 / width + grain)
            pixels[i + 1] = UInt8(clamping: y * 200 / height + grain)
            pixels[i + 2] = UInt8(clamping: 120 + grain)
        }
    }
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}

@Suite("Compressing")
struct CompressionTests {
    /// A letter with a large photograph printed small, twice, and the same
    /// photograph again as a separate copy.
    private static func heavy() throws -> Data {
        let picture = try photograph(1800, 1200)
        var data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
            "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>", "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
            HandBuiltPDF.stream("", "BT /F1 12 Tf 72 700 Td (Words stay as they are) Tj ET"),
        ]).data()
        for index in 0 ... 1 {
            let file = try PDFFile(data: data)
            data = try PDFImageWriter.add(
                picture, at: CGRect(x: 72, y: 300, width: 216, height: 144), toPage: try #require(file.pageReference(at: index)), in: file
            )
        }
        return data
    }

    @Test("Pictures come down to the size they're drawn, and pages look the same", arguments: PDFCompressor.Quality.allCases)
    func pictures(_ quality: PDFCompressor.Quality) throws {
        let original = try Self.heavy()
        let result = try PDFCompressor.compress(PDFFile(data: original), to: quality)
        #expect(result.after < result.before / 4, "\(result.before) became \(result.after)")
        #expect(result.picturesReduced == 2)
        #expect(PageUnderTest.reopens(result.data, pages: 2))

        let file = try PDFFile(data: result.data)
        let sizes = PDFCompressor.drawnSizes(in: file)
        #expect(sizes.count == 1, "two copies of one picture should be one picture")
        for number in sizes.keys {
            let picture = try #require(PDFPicture(.reference(number: number, generation: 0), in: file))
            #expect(abs(CGFloat(picture.width) - 3 * quality.resolution) < 2, "3 inches wide should be \(3 * quality.resolution) pixels")
        }

        let before = try #require(RenderedPage(data: original, page: 1, scale: 1)), after = try #require(RenderedPage(data: result.data, page: 1, scale: 1))
        let furthest = zip(before.pixels, after.pixels).map { abs(Int($0) - Int($1)) }.max() ?? 255
        #expect(furthest < (quality == .smallest ? 60 : 40), "some pixel is \(furthest) out")
        #expect(PDFDocument(data: result.data)?.string?.contains("Words stay as they are") == true)
    }

    @Test("A second round gains nothing and costs nothing")
    func again() throws {
        let once = try PDFCompressor.compress(PDFFile(data: Self.heavy()), to: .balanced)
        let twice = try PDFCompressor.compress(PDFFile(data: once.data), to: .balanced)
        #expect(twice.after <= once.after && twice.picturesReduced == 0)
    }

    @Test("The corpus never grows, and still says and shows the same", arguments: Corpus.files.filter { !$0.isDamaged })
    func corpus(_ subject: CorpusFile) throws {
        let file = try PDFFile(data: subject.data)
        let result = try PDFCompressor.compress(file, to: .balanced)
        #expect(result.after <= subject.data.count)
        #expect(PageUnderTest.reopens(result.data, pages: file.pageCount))
        #expect(PageUnderTest.pages(of: result.data).map { $0.model.runs.map(\.text) }
            == PageUnderTest.pages(of: subject.data).map { $0.model.runs.map(\.text) })
        let before = try #require(RenderedPage(data: subject.data, page: 0, scale: 1)), after = try #require(RenderedPage(data: result.data, page: 0, scale: 1))
        let different = zip(before.pixels, after.pixels).filter { abs(Int($0) - Int($1)) > 48 }.count
        #expect(different < before.pixels.count / 500, "\(different) samples differ")
    }

    @Test("A packed file can be edited, and protected")
    func packing() throws {
        let file = try PDFFile(data: Self.heavy())
        let packed = try PDFDocumentRewriter.rewrite(file, packing: true)
        #expect(packed.range(of: Data("/ObjStm".utf8)) != nil)
        let turned = try PDFPageOperations.rotate(page: 1, by: 90, in: PDFFile(data: packed))
        #expect(PDFDocument(data: turned)?.page(at: 1)?.rotation == 90)

        let locked = try PDFDocumentRewriter.rewrite(file, protecting: .new(user: "u", owner: "o", permissions: .all), packing: true)
        let document = try #require(PDFDocument(data: locked))
        #expect(document.isLocked && document.unlock(withPassword: "u"))
        #expect(document.string?.contains("Words stay") == true)
        #expect(try PDFFile(data: locked, password: "o").pageCount == 2)
    }
}

@Suite("Hidden information")
struct SanitizingTests {
    private static func full() throws -> Data {
        let data = HandBuiltPDF(objects: [
            """
            << /Type /Catalog /Pages 2 0 R /Metadata 5 0 R /OpenAction << /S /JavaScript /JS (secretScript) >> \
            /Names << /EmbeddedFiles << /Names [(a.txt) << /Type /Filespec /F (secretFile.txt) /EF << /F 6 0 R >> >>] >> \
            /JavaScript << /Names [(x) << /S /JavaScript /JS (secretScript) >>] >> /Dests << /Names [(top) [3 0 R /Fit]] >> >> \
            /OCProperties << /OCGs [7 0 R 8 0 R] /D << /OFF [8 0 R] >> >> /PieceInfo << /App << /Private (secretPrivate) >> >> >>
            """,
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /Contents 4 0 R /Thumb 6 0 R /AA << /O << /S /JavaScript /JS (secretScript) >> >> \
            /Annots [9 0 R 10 0 R 11 0 R 12 0 R] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> \
            /Properties << /On 7 0 R /Off 8 0 R >> >> >>
            """,
            HandBuiltPDF.stream("", """
            BT /F1 12 Tf 30 250 Td (Plain) Tj ET /OC /On BDC BT /F1 12 Tf 30 200 Td (Shown) Tj ET EMC \
            /OC /Off BDC 1 0 0 rg BT /F1 12 Tf 30 150 Td (secretLayer) Tj /Span BMC (secretInner) Tj EMC ET EMC BT 30 100 Td (After) Tj ET
            """),
            HandBuiltPDF.stream("/Type /Metadata /Subtype /XML", "<x>secretAuthor</x>"),
            HandBuiltPDF.stream("", "secretAttachment"),
            "<< /Type /OCG /Name (On) >>", "<< /Type /OCG /Name (secretLayerName) >>",
            "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /Contents (secretComment) >>",
            "<< /Type /Annot /Subtype /Link /Rect [10 40 30 60] /A << /S /URI /URI (https://example.com) >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [10 70 30 90] /A << /S /Launch /F (secretLaunch) >> >>",
            "<< /Type /Annot /Subtype /FileAttachment /Rect [40 10 60 30] /FS << /Type /Filespec /F (secretFile.txt) >> >>",
        ]).data()
        // And a title, which goes in as a second version of the file.
        let file = try PDFFile(data: data)
        var metadata = PDFMetadata(file: file)
        metadata.title = "secretTitle"
        return try metadata.write(into: file)
    }

    private func text(_ data: Data) throws -> String {
        let file = try PDFFile(data: data)
        return (1 ... file.maximumObjectNumber).reduce(into: String(decoding: data, as: UTF8.self)) { all, number in
            if let stream = file.object(number).streamValue, let body = file.decode(stream) { all += String(decoding: body, as: UTF8.self) }
        }
    }

    @Test("Finds what's there, and says how much")
    func finds() throws {
        let found = try PDFSanitizer.found(in: PDFFile(data: Self.full()))
        #expect(found[.attachments] == 2)
        #expect(found[.comments] == 1)
        #expect(found[.scripts] == 4)
        #expect(found[.hiddenLayers] == 1)
        #expect(found[.privateData] == 2)
        #expect(found[.earlierVersions] == 1)
        #expect((found[.properties] ?? 0) >= 2)
    }

    @Test("Takes all of it out, and leaves the page alone")
    func cleansAll() throws {
        let original = try Self.full()
        let cleaned = try PDFSanitizer.clean(PDFFile(data: original), of: PDFSanitizer.Kinds(PDFSanitizer.Kinds.all))
        let said = try text(cleaned)
        for match in said.matches(of: #/secret\w*/#) { Issue.record("still says \(match.output)") }
        #expect(try PDFSanitizer.found(in: PDFFile(data: cleaned)).isEmpty)
        #expect(PageUnderTest.pages(of: cleaned).first?.model.runs.map(\.text) == ["Plain", "Shown", "After"])

        let before = try #require(RenderedPage(data: original, page: 0)), after = try #require(RenderedPage(data: cleaned, page: 0))
        for (name, y) in [("Plain", 245), ("Shown", 195), ("the hidden layer", 145), ("After", 95)] {
            let line = CGRect(x: 25, y: CGFloat(y), width: 100, height: 18)
            #expect(before.ink(in: line) == after.ink(in: line), "\(name)")
        }
        #expect(PDFDocument(data: cleaned)?.page(at: 0)?.annotations.contains { $0.url?.host() == "example.com" } == true, "an ordinary link went too")
    }

    @Test("Takes out only what's asked", arguments: PDFSanitizer.Kinds.all)
    func cleansOne(_ kind: PDFSanitizer.Kinds) throws {
        let before = try PDFSanitizer.found(in: PDFFile(data: Self.full()))
        let after = try PDFSanitizer.found(in: PDFFile(data: PDFSanitizer.clean(PDFFile(data: Self.full()), of: kind)))
        #expect(after[kind] == nil)
        // Being written afresh is how any of this is done, so the earlier
        // versions always go with it.
        for other in PDFSanitizer.Kinds.all where other != kind && other != .earlierVersions {
            #expect(after[other] == before[other], "\(other.title)")
        }
    }
}
