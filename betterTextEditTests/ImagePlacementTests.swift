import CoreGraphics
import Foundation
import PDFKit
import Testing

@Suite("Pictures on a page")
struct ImagePlacementTests {
    private static let picture = HandBuiltPDF.stream(
        "/Type /XObject /Subtype /Image /Width 2 /Height 2 /BitsPerComponent 8 /ColorSpace /DeviceGray", "0 0 "
    )

    /// One upright, one through a form, one turned a quarter — and text.
    private static let original = HandBuiltPDF(objects: [
        "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        """
        << /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /Contents 4 0 R /Resources << /XObject << /P 5 0 R /X 6 0 R >> \
        /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>
        """,
        HandBuiltPDF.stream("", """
        BT /F1 12 Tf 20 280 Td (Words) Tj ET q 100 0 0 50 20 20 cm /P Do Q q 2 0 0 2 0 0 cm /X Do Q \
        q 0 60 -40 0 380 200 cm /P Do Q 0 0 0 rg 300 20 10 10 re f
        """),
        picture,
        HandBuiltPDF.stream("/Type /XObject /Subtype /Form /BBox [0 0 200 150] /Resources << /XObject << /Q 5 0 R >> >>", "q 30 0 0 30 80 50 cm /Q Do Q"),
    ]).data()

    private func frames(_ data: Data) throws -> [CGRect] {
        let file = try PDFFile(data: data)
        return PDFImagePlacer.placements(onPage: try #require(file.pageReference(at: 0)), in: file).map(\.frame)
    }

    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX - b.minX, a.minY - b.minY, a.width - b.width, a.height - b.height].allSatisfy { abs($0) < 0.05 }
    }

    @Test("Every picture is found where it's drawn")
    func finds() throws {
        let found = try frames(Self.original)
        #expect(found.count == 3)
        #expect(isClose(found[0], CGRect(x: 20, y: 20, width: 100, height: 50)))
        #expect(isClose(found[1], CGRect(x: 160, y: 100, width: 60, height: 60)))
        #expect(isClose(found[2], CGRect(x: 340, y: 200, width: 40, height: 60)))
    }

    @Test("One moves and the others don't", arguments: [0, 1, 2])
    func moves(_ index: Int) throws {
        let target = CGRect(x: 60, y: 180, width: 50, height: 80)
        let file = try PDFFile(data: Self.original), page = try #require(file.pageReference(at: 0))
        let picture = PDFImagePlacer.placements(onPage: page, in: file)[index]
        let moved = try PDFImagePlacer.move(picture, to: target, onPage: page, in: file)
        #expect(moved.starts(with: Self.original))

        let before = try frames(Self.original), after = try frames(moved)
        for other in 0 ..< 3 { #expect(isClose(after[other], other == index ? target : before[other]), "picture \(other)") }
        #expect(PageUnderTest(data: moved, page: 0)?.model.runs.map(\.text) == ["Words"])

        let rendered = try #require(RenderedPage(data: moved, page: 0))
        // A form clips what's drawn through it, which is as far as that one goes.
        if index != 1 { #expect(rendered.ink(in: target.insetBy(dx: 2, dy: 2)) > Int(46 * 76 * 4 * 0.95)) }
        #expect(rendered.ink(in: before[index].insetBy(dx: 2, dy: 2)) == 0, "it's still where it was")
        #expect(rendered.ink(in: CGRect(x: 301, y: 21, width: 8, height: 8)) > 200, "what's drawn after it has moved")
    }

    @Test("One can be taken out, or swapped for another")
    func removesAndReplaces() throws {
        let file = try PDFFile(data: Self.original), page = try #require(file.pageReference(at: 0))
        let pictures = PDFImagePlacer.placements(onPage: page, in: file)
        #expect(try frames(PDFImagePlacer.remove(pictures[0], fromPage: page, in: file)).count == 2)
        #expect(try frames(PDFImagePlacer.remove(pictures[1], fromPage: page, in: file)).count == 2)

        let bitmap = try #require(CGContext(
            data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(bitmap.makeImage()), nil)
        CGImageDestinationFinalize(destination)
        let swapped = try frames(PDFImagePlacer.replace(pictures[0], with: png as Data, onPage: page, in: file))
        #expect(swapped.count == 3)
        #expect(swapped.contains { isClose($0, CGRect(x: 45, y: 20, width: 50, height: 50)) }, "square, and in the middle of the old box")
    }

    @Test("Moving one nowhere isn't a change")
    func still() throws {
        let file = try PDFFile(data: Self.original), page = try #require(file.pageReference(at: 0))
        let picture = PDFImagePlacer.placements(onPage: page, in: file)[0]
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFImagePlacer.move(picture, to: picture.frame, onPage: page, in: file)
        }
    }
}
