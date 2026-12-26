import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// Putting a picture on a page.
///
/// Two things are being guarded here and they fail in opposite directions. The
/// picture itself is either written correctly or visibly wrong — a JPEG whose
/// bytes were disturbed does not draw at all — so those tests read the stream
/// back and compare it to what went in.
///
/// The page's `/Resources` is the other kind. It may be inherited from a node
/// above the page and shared with every other page under it, so an entry added
/// carelessly either lands where the page can't see it, or lands where every
/// other page can — a picture appearing on pages nobody put it on, in a file
/// that is entirely valid and opens everywhere. Nothing announces that either,
/// so the fixtures here are hand-built with the sharing stated, and the tests
/// ask the pages that were *not* edited what they now carry.
@Suite("Images")
struct ImageTests {
    // MARK: - Fixtures

    /// One page holding its own resources.
    private static func plain(drawing text: String = "") -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body(drawing: text)),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// One page with no resources of its own, under a node that states them.
    private static func inherited() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            """
            << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> >>
            """,
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>",
            HandBuiltPDF.stream("", body(drawing: "Inherited resources.")),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// One page already using the name the writer reaches for first.
    private static func claimed() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> /XObject << /BTE1 6 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body(drawing: "A name is already taken.")),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            HandBuiltPDF.stream("/Type /XObject /Subtype /Form /BBox [0 0 1 1]", ""),
        ]).data()
    }

    /// Two pages naming one resource dictionary between them, which is what a
    /// duplicated page leaves behind.
    private static func shared() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 2 0 R /Resources 6 0 R /Contents 5 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Resources 6 0 R /Contents 5 0 R >>",
            HandBuiltPDF.stream("", body(drawing: "Both pages draw this.")),
            "<< /Font << /F1 7 0 R >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// Two pages naming one `/Contents` *array* between them, which is what
    /// duplicating a page leaves behind on any document whose content is
    /// written as a list rather than as a single stream.
    private static func sharedContents() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 7 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 7 0 R >> >> /Contents 5 0 R >>",
            "[6 0 R]",
            HandBuiltPDF.stream("", body(drawing: "Both pages draw this.")),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    private static func body(drawing text: String) -> String {
        guard !text.isEmpty else { return "" }
        return """
        BT
        /F1 12 Tf
        72 700 Td
        (\(text)) Tj
        ET
        """
    }

    // MARK: Pictures to put on them

    /// A picture of one flat colour, encoded the way one on disk would be.
    ///
    /// `turned` is the note a camera leaves saying which way up the picture
    /// goes, which is the whole of what makes a photograph off a phone
    /// different from a screenshot.
    private static func picture(
        _ width: Int, _ height: Int, as type: UTType = .png,
        colour: (CGFloat, CGFloat, CGFloat) = (0, 0, 0),
        alpha: CGFloat = 1,
        turned: Int? = nil
    ) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: colour.0, green: colour.1, blue: colour.2, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  out, type.identifier as CFString, 1, nil
              )
        else { return nil }
        var properties: [CFString: Any] = [:]
        if let turned { properties[kCGImagePropertyOrientation] = turned }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A picture with one corner marked, so that where the mark comes out says
    /// which way up the picture was turned.
    ///
    /// TIFF rather than JPEG: the note has to survive being written and the
    /// mark has to survive being coded, and a lossy codec on a picture four
    /// pixels across offers neither.
    private static func marked(_ width: Int, _ height: Int, turned: Int) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // The stored picture's top-left pixel, which is the one every EXIF tag
        // is a statement about.
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: height - 1, width: 1, height: 1))

        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  out, UTType.tiff.identifier as CFString, 1, nil
              )
        else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImagePropertyOrientation: turned] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// Where the marked pixel ended up: its column and row in the samples as
    /// they were written, counted from the top-left of the picture as it is
    /// meant to be seen.
    private static func mark(in stream: PDFStream, of file: PDFFile) -> (column: Int, row: Int)? {
        guard let samples = file.decode(stream),
              let width = stream.dictionary["Width"]?.intValue, width > 0
        else { return nil }
        guard let found = stride(from: 0, to: samples.count, by: 3).first(where: { samples[$0] < 128 })
        else { return nil }
        return (column: found / 3 % width, row: found / 3 / width)
    }

    /// One way up a camera can state, and where the corner it marked belongs
    /// once the note has been spent.
    struct Turn: Sendable, CustomTestStringConvertible {
        let tag: Int
        let width: Int
        let height: Int
        let column: Int
        let row: Int

        var testDescription: String { "orientation \(tag)" }
    }

    /// A JPEG whose frame header says four components, which is CMYK.
    ///
    /// Written by hand because ImageIO will not reliably produce one, and what
    /// is under test is the refusal rather than the decoding — everything up to
    /// the refusal reads the header and nothing else.
    private static let separated = Data([
        0xFF, 0xD8,
        0xFF, 0xC0, 0x00, 0x14, 0x08, 0x00, 0x20, 0x00, 0x40, 0x04,
        0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0x04, 0x11, 0x01,
        0xFF, 0xD9,
    ])

    // MARK: Reading one back

    /// A page's image XObjects in the file as it now stands.
    private struct Placed {
        let file: PDFFile
        let page: PDFValue
        let images: [String: PDFStream]

        init?(data: Data, page index: Int = 0) {
            guard let file = try? PDFFile(data: data), let page = file.pageReference(at: index)
            else { return nil }
            self.file = file
            self.page = page
            let resources = file.inherited("Resources", forPage: page)
            let table = file.resolve(resources.dictionaryValue?["XObject"] ?? .null).dictionaryValue
            images = (table ?? [:]).compactMapValues { file.resolve($0).streamValue }
        }

        /// The one picture on the page, for the tests that put one there.
        var only: (name: String, stream: PDFStream)? {
            guard images.count == 1, let entry = images.first else { return nil }
            return (entry.key, entry.value)
        }
    }

    private static func add(
        _ image: Data, at rect: CGRect? = nil, page index: Int = 0, to document: Data
    ) throws -> Data {
        let file = try PDFFile(data: document)
        let page = try #require(file.pageReference(at: index))
        return try PDFImageWriter.add(image, at: rect, toPage: page, in: file)
    }

    // MARK: - The picture itself

    @Test("A JPEG goes in as the bytes it arrived as")
    func jpegPassesThrough() throws {
        let original = Self.plain(drawing: "A photograph goes here.")
        let jpeg = try #require(Self.picture(40, 20, as: .jpeg))

        let updated = try Self.add(jpeg, to: original)
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let placed = try #require(Placed(data: updated))
        let image = try #require(placed.only).stream
        #expect(image.dictionary["Subtype"]?.nameValue == "Image")
        #expect(image.dictionary["Filter"]?.nameValue == "DCTDecode")
        #expect(image.dictionary["Width"]?.intValue == 40)
        #expect(image.dictionary["Height"]?.intValue == 20)
        #expect(image.dictionary["BitsPerComponent"]?.intValue == 8)
        #expect(image.dictionary["ColorSpace"]?.nameValue == "DeviceRGB")
        #expect(image.raw == jpeg, "the JPEG was not copied across untouched")
    }

    @Test("A JPEG's frame header says how big it is and what it is made of")
    func frameHeaderIsRead() throws {
        let jpeg = try #require(Self.picture(64, 32, as: .jpeg))
        let header = try #require(PDFImageWriter.JPEGHeader(jpeg))
        #expect(header.width == 64)
        #expect(header.height == 32)
        #expect(header.components == 3)
        #expect(header.precision == 8)
        #expect(header.isPassable)

        let cmyk = try #require(PDFImageWriter.JPEGHeader(Self.separated))
        #expect(cmyk.components == 4)
        #expect(!cmyk.isPassable, "a CMYK JPEG must not be copied through")

        #expect(PDFImageWriter.JPEGHeader(Data("not a picture at all".utf8)) == nil)
    }

    @Test("A CMYK JPEG is refused rather than converted")
    func separatedColourIsRefused() throws {
        let file = try PDFFile(data: Self.plain())
        let page = try #require(file.pageReference(at: 0))
        do {
            _ = try PDFImageWriter.add(Self.separated, toPage: page, in: file)
            Issue.record("a CMYK JPEG was embedded")
        } catch let error as PDFImageWriter.ImageError {
            #expect(error == .separatedColour)
        }
    }

    @Test("Transparency is carried alongside as a soft mask")
    func alphaBecomesASoftMask() throws {
        // Big enough that deflating it is worth the header, since a picture of
        // a hundred bytes is left as it is.
        let png = try #require(Self.picture(40, 20, colour: (1, 0, 0), alpha: 0.5))

        let updated = try Self.add(png, to: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let placed = try #require(Placed(data: updated))
        let image = try #require(placed.only).stream
        #expect(image.dictionary["Filter"]?.nameValue == "FlateDecode")
        #expect(image.dictionary["ColorSpace"]?.nameValue == "DeviceRGB")
        #expect(image.dictionary["Width"]?.intValue == 40)

        let mask = try #require(placed.file.resolve(image.dictionary["SMask"] ?? .null).streamValue)
        #expect(mask.dictionary["ColorSpace"]?.nameValue == "DeviceGray")
        #expect(mask.dictionary["Width"]?.intValue == 40)
        #expect(mask.dictionary["Height"]?.intValue == 20)

        let alpha = try #require(placed.file.decode(mask))
        #expect(alpha.count == 40 * 20, "the mask is one sample a pixel")
        #expect(alpha.allSatisfy { $0 > 0 && $0 < 255 }, "the alpha was not carried across")

        // The samples themselves are the colour as it was painted, not the
        // colour multiplied by the alpha — a bitmap context holds the second,
        // and a reader that multiplies again draws a darker picture than the
        // one that went in.
        let samples = try #require(placed.file.decode(image))
        #expect(samples.count == 40 * 20 * 3)
        #expect(stride(from: 0, to: samples.count, by: 3).allSatisfy { samples[$0] == 255 })
    }

    @Test("A picture with nothing transparent in it carries no mask")
    func opaquePicturesHaveNoMask() throws {
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, to: Self.plain())

        let placed = try #require(Placed(data: updated))
        let image = try #require(placed.only).stream
        #expect(image.dictionary["SMask"] == nil, "an opaque picture was given a mask")
        let samples = try #require(placed.file.decode(image))
        #expect(samples.count == 8 * 4 * 3)
    }

    @Test("A photograph stored on its side is turned before it is written")
    func orientationIsSpent() throws {
        let jpeg = try #require(Self.picture(40, 20, as: .jpeg, turned: 6))
        let updated = try Self.add(jpeg, to: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let placed = try #require(Placed(data: updated))
        let image = try #require(placed.only).stream
        // A PDF carries no note about which way up an image goes, so the note
        // has to be spent here — which means the bytes can't be the ones on
        // disk any more.
        #expect(image.dictionary["Filter"]?.nameValue == "FlateDecode")
        #expect(image.dictionary["Width"]?.intValue == 20)
        #expect(image.dictionary["Height"]?.intValue == 40)
    }

    @Test(
        "Every way up a camera can state is spent the way it is meant",
        arguments: [
            // Nothing turned, then the three that keep the picture's shape.
            Turn(tag: 1, width: 4, height: 2, column: 0, row: 0),
            Turn(tag: 2, width: 4, height: 2, column: 3, row: 0),
            Turn(tag: 3, width: 4, height: 2, column: 3, row: 1),
            Turn(tag: 4, width: 4, height: 2, column: 0, row: 1),
            // The four that come out on end. 5 and 7 are reflections in the
            // two diagonals and are each other read backwards, which is how
            // one comes to be written for the other.
            Turn(tag: 5, width: 2, height: 4, column: 0, row: 0),
            Turn(tag: 6, width: 2, height: 4, column: 1, row: 0),
            Turn(tag: 7, width: 2, height: 4, column: 1, row: 3),
            Turn(tag: 8, width: 2, height: 4, column: 0, row: 3),
        ]
    )
    func everyOrientationIsSpent(_ turn: Turn) throws {
        let picture = try #require(Self.marked(4, 2, turned: turn.tag))
        let updated = try Self.add(picture, to: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let placed = try #require(Placed(data: updated))
        let image = try #require(placed.only).stream
        #expect(image.dictionary["Width"]?.intValue == turn.width, "the wrong way round")
        #expect(image.dictionary["Height"]?.intValue == turn.height, "the wrong way round")

        let mark = try #require(Self.mark(in: image, of: placed.file), "the mark was lost")
        #expect(
            mark == (turn.column, turn.row),
            "the marked corner came out at \(mark) rather than (\(turn.column), \(turn.row))"
        )
    }

    // MARK: - Where the name goes

    @Test("Resources inherited from a node above are copied onto the page")
    func inheritedResourcesAreMaterialised() throws {
        let original = Self.inherited()
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, to: original)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let file = try PDFFile(data: updated)
        let page = try #require(file.pageReference(at: 0))
        let number = try #require(page.referenceValue?.number)
        let stated = try #require(file.object(number).dictionaryValue)
        let resources = try #require(file.resolve(stated["Resources"] ?? .null).dictionaryValue)
        #expect(
            file.resolve(resources["XObject"] ?? .null).dictionaryValue?.count == 1,
            "the page did not end up naming the picture"
        )
        // Everything it was inheriting has to come with it, or the page keeps
        // its picture and loses its text.
        #expect(
            file.resolve(resources["Font"] ?? .null).dictionaryValue?["F1"] != nil,
            "the inherited font was dropped"
        )

        // The node above is where every other page under it would read from.
        let ancestor = try #require(file.object(2).dictionaryValue)
        let above = try #require(file.resolve(ancestor["Resources"] ?? .null).dictionaryValue)
        #expect(above["XObject"] == nil, "the ancestor's resources were written through")
    }

    @Test("A name the page already uses is not taken from it")
    func existingNamesSurvive() throws {
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, to: Self.claimed())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let file = try PDFFile(data: updated)
        let page = try #require(file.pageReference(at: 0))
        let resources = file.inherited("Resources", forPage: page)
        let named = file.resolve(resources.dictionaryValue?["XObject"] ?? .null)
        let table = try #require(named.dictionaryValue)

        #expect(table.count == 2, "the page lost one of its two XObjects")
        #expect(
            table["BTE1"]?.referenceValue?.number == 6,
            "the form the page was already drawing was replaced"
        )
        let added = try #require(table.first { $0.key != "BTE1" })
        #expect(file.resolve(added.value).streamValue?.dictionary["Subtype"]?.nameValue == "Image")
    }

    @Test("A resource dictionary two pages share is not written through")
    func sharedResourcesAreCopied() throws {
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, to: Self.shared())
        #expect(PageUnderTest.reopens(updated, pages: 2))

        let edited = try #require(Placed(data: updated, page: 0))
        let untouched = try #require(Placed(data: updated, page: 1))
        #expect(edited.images.count == 1)
        #expect(untouched.images.isEmpty, "the picture landed on a page nobody put it on")

        // The dictionary itself is the thing that must not have changed, since
        // the page that was left alone reaches the picture through it.
        let file = try PDFFile(data: updated)
        #expect(
            file.resolve(file.object(6)).dictionaryValue?["XObject"] == nil,
            "the shared dictionary was edited in place"
        )
        // And the page that was edited keeps what it was sharing.
        let page = try #require(file.pageReference(at: 0))
        let resources = file.inherited("Resources", forPage: page)
        #expect(file.resolve(resources.dictionaryValue?["Font"] ?? .null).dictionaryValue?["F1"] != nil)
    }

    @Test("A content list two pages share is not written through either")
    func sharedContentListIsCopied() throws {
        let original = Self.sharedContents()
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, page: 1, to: original)
        #expect(PageUnderTest.reopens(updated, pages: 2))

        let file = try PDFFile(data: updated)
        let untouched = try #require(file.pageReference(at: 0))
        let edited = try #require(file.pageReference(at: 1))
        #expect(file.contentStreamNumbers(forPage: edited).count == 3, "the picture was not appended")

        // The page nobody touched draws what it drew. The list it names is the
        // one it named, and there is no `Do` in it for a name its own
        // resources have never heard of.
        #expect(file.contentStreamNumbers(forPage: untouched) == [6], "the shared list was rewritten")
        let drawn = PDFContentStream.parse([UInt8](file.contentBytes(forPage: untouched) ?? Data()))
        #expect(!drawn.contains { $0.name == "Do" }, "a page nobody put a picture on draws one")

        let before = try #require(RenderedPage(data: original, page: 0, scale: 1))
        let after = try #require(RenderedPage(data: updated, page: 0, scale: 1))
        #expect(after.pixels == before.pixels, "the page that was left alone changed")
    }

    @Test("A second picture on the same page gets a name of its own")
    func namesDoNotRepeatAcrossSaves() throws {
        let png = try #require(Self.picture(8, 4))
        let once = try Self.add(png, to: Self.plain())
        // Added to the file the first one produced, exactly as a second edit
        // in the same session would be: the counter starts again at one, and
        // the name it minted last time is still in the file.
        let twice = try Self.add(png, to: once)
        #expect(PageUnderTest.reopens(twice, pages: 1))

        let placed = try #require(Placed(data: twice))
        #expect(placed.images.count == 2, "the second picture took the first one's name")
        #expect(Set(placed.images.keys) == ["BTE1", "BTE2"])
    }

    // MARK: - Where the picture goes

    @Test("The matrix maps the unit square onto the rectangle asked for")
    func placementMapsTheUnitSquare() throws {
        let rect = CGRect(x: 100, y: 200, width: 120, height: 60)
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, at: rect, to: Self.plain())

        let placed = try #require(Placed(data: updated))
        let name = try #require(placed.only).name
        let bytes = try #require(placed.file.contentBytes(forPage: placed.page))
        let operations = PDFContentStream.parse([UInt8](bytes))

        let matrix = try #require(operations.last { $0.name == "cm" })
        #expect(matrix.operands.compactMap(\.doubleValue) == [120, 0, 0, 60, 100, 200])
        let draw = try #require(operations.last { $0.name == "Do" })
        #expect(draw.operands.first?.nameValue == name)

        // And what a reader makes of it, which is the only thing that settles
        // whether the matrix was right way round: the ink is inside the
        // rectangle, and there is none of it anywhere else.
        let rendered = try #require(RenderedPage(data: updated, page: 0))
        let inside = rendered.ink(in: rect)
        #expect(inside > Int(Double(120 * 60 * 4) * 0.9), "the picture was not drawn where it was put")
        #expect(
            rendered.ink(in: CGRect(x: 0, y: 0, width: 612, height: 792)) == inside,
            "something was drawn outside the rectangle"
        )
    }

    @Test("A picture with nothing said about it lands in the middle of the page")
    func defaultFrameIsCentred() {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)

        // Wider than it is tall, so the width is what runs out first.
        let wide = PDFImageWriter.frame(for: CGSize(width: 1200, height: 600), on: page)
        #expect(abs(wide.width - 612 * 0.6) < 0.01)
        #expect(abs(wide.height - 612 * 0.6 / 2) < 0.01)
        #expect(abs(wide.midX - page.midX) < 0.01)
        #expect(abs(wide.midY - page.midY) < 0.01)

        // Taller than the page is, so the height is.
        let tall = PDFImageWriter.frame(for: CGSize(width: 600, height: 1200), on: page)
        #expect(abs(tall.height - 792 * 0.6) < 0.01)
        #expect(abs(tall.midY - page.midY) < 0.01)

        // Small enough to fit as it is, and blowing it up would only show the
        // pixels it hasn't got.
        let small = PDFImageWriter.frame(for: CGSize(width: 40, height: 20), on: page)
        #expect(small.size == CGSize(width: 40, height: 20))
        #expect(abs(small.midX - page.midX) < 0.01)

        // A page whose origin is not the corner of the world.
        let offset = CGRect(x: 100, y: 50, width: 200, height: 200)
        let inside = PDFImageWriter.frame(for: CGSize(width: 400, height: 400), on: offset)
        #expect(abs(inside.midX - offset.midX) < 0.01)
        #expect(abs(inside.midY - offset.midY) < 0.01)
        #expect(offset.contains(inside))
    }

    // MARK: - Every document there is

    /// What the first page says, which is what has to go on saying it.
    private static func text(of data: Data) -> [String] {
        PageUnderTest(data: data, page: 0)?.lines.map(\.text) ?? []
    }

    @Test("Every document takes a picture", arguments: Corpus.files)
    func pictureAcrossTheCorpus(_ subject: CorpusFile) throws {
        // A damaged file refuses every write, which `CorpusTests` covers.
        guard !subject.isDamaged else { return }

        let pages = PageUnderTest.pageCount(of: subject.data)
        let before = Placed(data: subject.data).map { Set($0.images.keys) } ?? []
        let png = try #require(Self.picture(40, 20))

        let updated = try Self.add(png, to: subject.data)
        #expect(updated.prefix(subject.data.count) == subject.data, "\(subject.name): not a prefix")
        #expect(PageUnderTest.reopens(updated, pages: pages), "\(subject.name): won’t reopen")

        let placed = try #require(Placed(data: updated))
        let added = Set(placed.images.keys).subtracting(before)
        #expect(added.count == 1, "\(subject.name): the picture did not arrive under one new name")
        let name = try #require(added.first)
        let image = try #require(placed.images[name])
        #expect(image.dictionary["Subtype"]?.nameValue == "Image", "\(subject.name): not an image")
        #expect(image.dictionary["Width"]?.intValue == 40, "\(subject.name): the wrong size")

        // The page was drawing with resources it may have been inheriting or
        // sharing, and a copy that dropped any of them takes its text with it.
        #expect(
            Self.text(of: updated) == Self.text(of: subject.data),
            "\(subject.name): the page stopped saying what it said"
        )
    }

    @Test("A picture on a page that draws nothing is still on the page")
    func aBlankPageTakesOne() throws {
        let png = try #require(Self.picture(8, 4))
        let updated = try Self.add(png, at: CGRect(x: 10, y: 10, width: 50, height: 25), to: Self.plain())
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let rendered = try #require(RenderedPage(data: updated, page: 0))
        #expect(rendered.ink(in: CGRect(x: 10, y: 10, width: 50, height: 25)) > 0)
    }
}
