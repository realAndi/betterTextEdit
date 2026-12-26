import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// Stamping a document, and — the part worth testing — unstamping it.
///
/// A header that goes on is easy to believe: it is either drawn or it isn't,
/// and looking at the page settles it. A header that comes *off* is the claim
/// nothing on screen can check, because it is a claim about a file that has
/// been closed, reopened, and looked at by code that has no memory of putting
/// anything there. All it has to go on is the `/PieceInfo` entry, so these
/// tests write, close, reopen from the bytes, and only then ask what is ours.
///
/// The other half is what stripping must *not* touch. `/PieceInfo` is shared
/// ground — Acrobat, Illustrator and InDesign all keep private data about a
/// page there — and a stripper that empties the dictionary rather than its own
/// key destroys work no one can get back. So one fixture here carries another
/// application's entry and is expected to come out of a removal byte for byte
/// unchanged.
@Suite("Decorations")
struct DecorationTests {
    // MARK: - Fixtures

    /// A document of `count` US Letter pages, each with a line of its own on
    /// it, and one font shared between them.
    ///
    /// Numbered pages, because half of what a decoration writes is the page
    /// number and a fixture whose pages are indistinguishable cannot show that
    /// page 3 got a 3.
    private static func pages(_ count: Int) -> Data {
        var objects: [String] = []
        let kids = (0 ..< count).map { "\(3 + $0 * 2) 0 R" }.joined(separator: " ")
        let font = 3 + count * 2

        objects.append("<< /Type /Catalog /Pages 2 0 R >>")
        objects.append("<< /Type /Pages /Kids [\(kids)] /Count \(count) >>")
        for index in 0 ..< count {
            objects.append("""
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 \(font) 0 R >> >> /Contents \(4 + index * 2) 0 R >>
            """)
            objects.append(HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (Sheet number \(index + 1) of this document.) Tj
            ET
            """))
        }
        objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        return HandBuiltPDF(objects: objects).data()
    }

    /// One page that already carries somebody else's private data.
    ///
    /// Spelled the way the spec asks for it — a data name, a `/LastModified`,
    /// and a `/Private` object nothing here understands — because the point is
    /// that nothing here understands it and it survives anyway.
    private static func foreign() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R \
            /PieceInfo << /SomeOtherEditor << /LastModified (D:20200101000000Z) \
            /Private 6 0 R >> >> >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (A page another application has already been at.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Layers [(one) (two)] /Version 7 >>",
        ]).data()
    }

    /// A page turned a quarter, so that "the top of the page" and "the top of
    /// the sheet" are different edges.
    private static func rotated(_ degrees: Int) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate \(degrees) \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", "0.9 g 100 100 200 200 re f"),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A small opaque picture, for the watermark that is a logo rather than a
    /// word.
    private static func picture(_ width: Int, _ height: Int) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 0.1, green: 0.2, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  out, UTType.png.identifier as CFString, 1, nil
              )
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A face that is certainly installed, since a decoration has to be set in
    /// something and an absent one is a different failure.
    private static var face: PDFFontEmbedder.Choice? {
        PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
            ?? PDFFontEmbedder.availableFonts().first
    }

    /// A header and footer that between them use both tokens and all six slots.
    private static func decoration(
        _ font: PDFFontEmbedder.Choice, watermark: PDFDecorationWriter.Watermark? = nil
    ) -> PDFDecorationWriter.Decoration {
        var out = PDFDecorationWriter.Decoration()
        out.font = font
        out.header = .init(left: "Quarterly", centred: "Confidential", right: "Draft")
        out.footer = .init(left: "betterTextEdit", centred: "<<page>> of <<pages>>", right: "")
        out.watermark = watermark
        return out
    }

    // MARK: - Reading a result back

    /// Everything a page draws, as the editor reads it — which is how a header
    /// that has been written but not removed shows up, and how one that has
    /// been removed stops showing up.
    private static func words(of data: Data, page index: Int) -> [String] {
        guard let page = PageUnderTest(data: data, page: index) else { return [] }
        return page.model.runs.filter(\.isVisible).map(\.text)
    }

    /// The page dictionary exactly as the file has it, read back through a
    /// fresh parse.
    private static func dictionary(of data: Data, page index: Int) throws -> [String: PDFValue] {
        let file = try PDFFile(data: data)
        let number = try #require(file.pageReference(at: index)?.referenceValue?.number)
        return try #require(file.object(number).dictionaryValue)
    }

    /// The object number of the stream a page's `/PieceInfo` names as ours.
    private static func decor(of data: Data, page index: Int) throws -> Int? {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        return PDFDecorationWriter.stream(onPage: page, in: file)
    }

    /// The object numbers a page's `/Contents` names, in order.
    private static func contents(of data: Data, page index: Int) throws -> [Int] {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        return file.contentStreamNumbers(forPage: page)
    }

    /// How many revisions a file is made of. An incremental update ends in its
    /// own `%%EOF`, so counting them counts the writes.
    private static func revisions(of data: Data) -> Int {
        let needle = Array("%%EOF".utf8)
        let bytes = Array(data)
        var count = 0
        guard bytes.count >= needle.count else { return 0 }
        for start in 0 ... bytes.count - needle.count
        where Array(bytes[start ..< start + needle.count]) == needle {
            count += 1
        }
        return count
    }

    /// Everything a page's resources name in one category, resolved.
    private static func resources(
        _ category: String, of data: Data, page index: Int
    ) throws -> [String: PDFValue] {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        let resources = file.inherited("Resources", forPage: page).dictionaryValue ?? [:]
        return file.resolve(resources[category] ?? .null).dictionaryValue ?? [:]
    }

    /// The object number of the stream that opens a decorated page's content,
    /// recorded beside the decoration's own.
    private static func opening(of data: Data, page index: Int) throws -> Int? {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        let pieces = file.resolve(file.resolve(page).dictionaryValue?["PieceInfo"] ?? .null)
        let ours = pieces.dictionaryValue?[PDFDecorationWriter.producer] ?? .null
        return file.resolve(ours).dictionaryValue?["Open"]?.referenceValue?.number
    }

    /// How much deeper the graphics state stack is at the end of a page than at
    /// its start: every `q` the page's content opens, less every `Q` that
    /// closes one.
    ///
    /// Zero is the only answer a page should give. A stack that grows by one
    /// per edit reaches the spec's limit of 28 after a couple of dozen of them,
    /// and every preflight tool in the world reports it before then.
    private static func balance(of data: Data, page index: Int) throws -> Int {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        var depth = 0
        for number in file.contentStreamNumbers(forPage: page) {
            guard let stream = file.object(number).streamValue,
                  let bytes = file.decode(stream)
            else { continue }
            for operation in PDFContentStream.parse(Array(bytes)) {
                if operation.name == "q" { depth += 1 }
                if operation.name == "Q" { depth -= 1 }
            }
        }
        return depth
    }

    // MARK: - Putting one on

    @Test("Every decorated page names its own stream in its own /PieceInfo")
    func recordsEveryPage() throws {
        let font = try #require(Self.face)
        let original = Self.pages(5)
        let file = try PDFFile(data: original)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: PDFDecorationWriter.Pages.all.indices(of: 5), in: file
        )

        #expect(PageUnderTest.reopens(stamped, pages: 5))

        var seen = Set<Int>()
        for index in 0 ..< 5 {
            let named = try #require(try Self.decor(of: stamped, page: index), "page \(index + 1) records nothing")
            #expect(seen.insert(named).inserted, "two pages name the same stream")
            #expect(
                try Self.contents(of: stamped, page: index).contains(named),
                "the stream page \(index + 1) records isn’t among the ones it draws"
            )
        }
        #expect(PDFDecorationWriter.decoratedPages(in: try PDFFile(data: stamped)) == Array(0 ..< 5))
    }

    @Test("A page number token becomes that page’s number and no other")
    func substitutesTheRightNumber() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: PDFDecorationWriter.Pages.all.indices(of: 5),
            in: try PDFFile(data: Self.pages(5))
        )

        let third = Self.words(of: stamped, page: 2).joined(separator: " ")
        #expect(third.contains("3 of 5"), "page 3 of 5 says “\(third)”")
        for index in 0 ..< 5 {
            let said = Self.words(of: stamped, page: index).joined(separator: " ")
            #expect(said.contains("\(index + 1) of 5"))
            #expect(said.contains("Confidential"))
        }
    }

    @Test("Neither token is eaten by the other")
    func substitutesBothTokens() {
        #expect(
            PDFDecorationWriter.substituting("<<page>>/<<pages>>", page: 3, of: 12) == "3/12"
        )
        #expect(
            PDFDecorationWriter.substituting("<<pages>> <<page>>", page: 3, of: 12) == "12 3"
        )
        #expect(PDFDecorationWriter.substituting("no tokens", page: 3, of: 12) == "no tokens")
    }

    @Test("A page range decorates that range and nothing else")
    func honoursTheRange() throws {
        let font = try #require(Self.face)
        let wanted = PDFDecorationWriter.Pages.range(2, 4).indices(of: 5)
        #expect(wanted == [1, 2, 3])

        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: wanted, in: try PDFFile(data: Self.pages(5))
        )
        #expect(PDFDecorationWriter.decoratedPages(in: try PDFFile(data: stamped)) == [1, 2, 3])
        #expect(try Self.decor(of: stamped, page: 0) == nil)
        #expect(try Self.decor(of: stamped, page: 4) == nil)
    }

    @Test("Odd, even and all name the pages a print dialog would")
    func picksPages() {
        #expect(PDFDecorationWriter.Pages.all.indices(of: 4) == [0, 1, 2, 3])
        // Page one is odd, and page one is index zero.
        #expect(PDFDecorationWriter.Pages.odd.indices(of: 5) == [0, 2, 4])
        #expect(PDFDecorationWriter.Pages.even.indices(of: 5) == [1, 3])
        #expect(PDFDecorationWriter.Pages.range(3, 3).indices(of: 5) == [2])
        // Typed backwards, and past the end.
        #expect(PDFDecorationWriter.Pages.range(4, 2).indices(of: 5) == [1, 2, 3])
        #expect(PDFDecorationWriter.Pages.range(4, 99).indices(of: 5) == [3, 4])
        #expect(PDFDecorationWriter.Pages.range(0, 1).indices(of: 5) == [0])
    }

    @Test("One Self.face is embedded once and named from every page")
    func sharesOneEmbedding() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: PDFDecorationWriter.Pages.all.indices(of: 5),
            in: try PDFFile(data: Self.pages(5))
        )

        var added = Set<Int>()
        for index in 0 ..< 5 {
            let fonts = try Self.resources("Font", of: stamped, page: index)
            let ours = fonts.filter { $0.key.hasPrefix("BTE") }
            #expect(ours.count == 1, "page \(index + 1) gained \(ours.count) fonts")
            for entry in ours.values {
                added.insert(try #require(entry.referenceValue?.number))
            }
            // The page's own font is still there under its own name.
            #expect(fonts["F1"] != nil)
        }
        #expect(added.count == 1, "the same Self.face was embedded \(added.count) times")
    }

    @Test("A decorated page still opens, and the header is actually drawn")
    func drawsWhatItWrote() throws {
        let font = try #require(Self.face)
        let original = Self.pages(2)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0, 1], in: try PDFFile(data: original)
        )

        let before = try #require(RenderedPage(data: original, page: 0))
        let after = try #require(RenderedPage(data: stamped, page: 0))
        // The band the header was laid into, a little either side of it.
        let band = CGRect(x: 0, y: 740, width: 612, height: 40)
        #expect(before.ink(in: band) == 0, "the fixture already draws in the header band")
        #expect(after.ink(in: band) > 0, "the header was written into the file but not drawn")
    }

    // MARK: - Taking one off

    @Test("Removing leaves the page exactly as it was found")
    func removesCleanly() throws {
        let font = try #require(Self.face)
        let original = Self.pages(3)
        let file = try PDFFile(data: original)
        let before = (0 ..< 3).map { Self.words(of: original, page: $0) }

        let stamped = try PDFDecorationWriter.apply(Self.decoration(font), to: [0, 1, 2], in: file)
        #expect((0 ..< 3).map { Self.words(of: stamped, page: $0) } != before, "nothing was added")

        let stripped = try PDFDecorationWriter.remove(
            from: [0, 1, 2], in: try PDFFile(data: stamped)
        )
        #expect(PageUnderTest.reopens(stripped, pages: 3))
        #expect((0 ..< 3).map { Self.words(of: stripped, page: $0) } == before)

        for index in 0 ..< 3 {
            #expect(try Self.decor(of: stripped, page: index) == nil)
            #expect(
                try Self.dictionary(of: stripped, page: index)["PieceInfo"] == nil,
                "an empty /PieceInfo was left behind on page \(index + 1)"
            )
        }
        #expect(!PDFDecorationWriter.isDecorated(try PDFFile(data: stripped)))
    }

    @Test("The stream a removal drops is the one the page recorded")
    func dropsExactlyItsOwnStream() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0], in: try PDFFile(data: Self.pages(1))
        )
        let named = try #require(try Self.decor(of: stamped, page: 0))
        // Both halves of what the append put on the page: the `q` that holds
        // the page's own content and the stream that draws over it.
        let opening = try #require(
            try Self.opening(of: stamped, page: 0), "the opening stream is not recorded anywhere"
        )
        let drawn = try Self.contents(of: stamped, page: 0)

        let stripped = try PDFDecorationWriter.remove(from: [0], in: try PDFFile(data: stamped))
        let left = try Self.contents(of: stripped, page: 0)

        #expect(!left.contains(named))
        #expect(!left.contains(opening), "the `q` it opened the page with was left behind")
        #expect(
            left == drawn.filter { $0 != named && $0 != opening }, "something other than ours moved"
        )
    }

    @Test("A decoration is the last thing the page paints")
    func paintsLast() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0], in: try PDFFile(data: Self.pages(1))
        )
        // Over the page rather than under it, which is the whole of what makes
        // a stamp a stamp — and is why the sheet offers no "behind the content".
        #expect(try Self.contents(of: stamped, page: 0).last == (try Self.decor(of: stamped, page: 0)))
    }

    @Test("Stripping one of two pages that share a stamp leaves the other stamped")
    func stripsOnePageOfATwin() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0], in: try PDFFile(data: Self.pages(1))
        )
        // A duplicate copies the page's dictionary, so both of them name the
        // one decoration stream and both carry the one /PieceInfo entry. The
        // entry is not shared ground the way a font is: taking the stamp off
        // one page must not take it off the other.
        let twinned = try PDFPageOperations.duplicate(page: 0, in: try PDFFile(data: stamped))
        #expect(PageUnderTest.reopens(twinned, pages: 2))
        #expect(try Self.decor(of: twinned, page: 0) == (try Self.decor(of: twinned, page: 1)))

        let stripped = try PDFDecorationWriter.remove(from: [0], in: try PDFFile(data: twinned))
        #expect(PageUnderTest.reopens(stripped, pages: 2))
        #expect(try Self.decor(of: stripped, page: 0) == nil)
        #expect(try Self.decor(of: stripped, page: 1) != nil)
        #expect(Self.words(of: stripped, page: 1).joined(separator: " ").contains("Confidential"))
        #expect(!Self.words(of: stripped, page: 0).joined(separator: " ").contains("Confidential"))
    }

    @Test("Removing a decoration nobody put there writes nothing at all")
    func refusesAnEmptyRemoval() throws {
        let original = Self.pages(2)
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFDecorationWriter.remove(from: [0, 1], in: try PDFFile(data: original))
        }
    }

    @Test("Another application’s /PieceInfo is not ours to take off")
    func leavesForeignPieceInfoAlone() throws {
        let original = Self.foreign()
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFDecorationWriter.remove(from: [0], in: try PDFFile(data: original))
        }

        // And when there is something of ours beside it, only ours goes.
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0], in: try PDFFile(data: original)
        )
        let both = try Self.dictionary(of: stamped, page: 0)["PieceInfo"]
        #expect(try PDFFile(data: stamped).resolve(both).dictionaryValue?.count == 2)

        let stripped = try PDFDecorationWriter.remove(from: [0], in: try PDFFile(data: stamped))
        let file = try PDFFile(data: stripped)
        let pieces = try #require(
            file.resolve(try Self.dictionary(of: stripped, page: 0)["PieceInfo"]).dictionaryValue
        )
        #expect(pieces[PDFDecorationWriter.producer] == nil)
        let theirs = try #require(file.resolve(pieces["SomeOtherEditor"]).dictionaryValue)
        #expect(theirs["LastModified"] != nil)
        #expect(file.resolve(theirs["Private"]).dictionaryValue?["Version"]?.intValue == 7)
    }

    // MARK: - Changing one

    @Test("Changing a decoration replaces it, in one revision")
    func updatesInOneRevision() throws {
        let font = try #require(Self.face)
        let original = Self.pages(3)
        let started = Self.revisions(of: original)

        var first = Self.decoration(font)
        first.header.centred = "First wording"
        let stamped = try PDFDecorationWriter.apply(first, to: [0, 1, 2], in: try PDFFile(data: original))
        #expect(Self.revisions(of: stamped) == started + 1)

        var second = Self.decoration(font)
        second.header.centred = "Second wording"
        let updated = try PDFDecorationWriter.apply(
            second, to: [0, 1, 2], in: try PDFFile(data: stamped)
        )
        #expect(Self.revisions(of: updated) == started + 2, "an update is one write, not two")
        #expect(PageUnderTest.reopens(updated, pages: 3))

        for index in 0 ..< 3 {
            let said = Self.words(of: updated, page: index).joined(separator: " ")
            #expect(said.contains("Second wording"))
            #expect(!said.contains("First wording"), "the old header is still on page \(index + 1)")

            let before = try #require(try Self.decor(of: stamped, page: index))
            let after = try #require(try Self.decor(of: updated, page: index))
            #expect(before != after)
            #expect(!(try Self.contents(of: updated, page: index).contains(before)))
        }
    }

    /// The one thing an update must not do: leave the page a little deeper in
    /// the graphics state stack every time. `q` has no effect anybody can see,
    /// which is what makes an unbalanced one accumulate unnoticed until a
    /// preflight tool or the spec's own limit of 28 says so.
    @Test("Updating a decoration leaves the page's state stack where it found it")
    func updatesDoNotStackState() throws {
        let font = try #require(Self.face)
        let original = Self.pages(1)
        #expect(try Self.balance(of: original, page: 0) == 0, "the fixture is unbalanced already")
        let started = try Self.contents(of: original, page: 0)

        var data = original
        for round in 1 ... 3 {
            var decoration = Self.decoration(font)
            decoration.header.centred = "Round \(round)"
            data = try PDFDecorationWriter.apply(decoration, to: [0], in: try PDFFile(data: data))
            #expect(PageUnderTest.reopens(data, pages: 1))
            #expect(
                try Self.balance(of: data, page: 0) == 0,
                "round \(round) left the page holding a `q` nothing closes"
            )
            #expect(
                try Self.contents(of: data, page: 0).count == started.count + 2,
                "round \(round) left the streams of the round before it in the page"
            )
        }

        // And taking it off leaves the page drawing exactly what it drew before
        // any of it was put on.
        let stripped = try PDFDecorationWriter.remove(from: [0], in: try PDFFile(data: data))
        #expect(try Self.contents(of: stripped, page: 0) == started)
        #expect(try Self.balance(of: stripped, page: 0) == 0)
    }

    // MARK: - Watermarks

    @Test("A watermark’s opacity lands as an ExtGState the page can name")
    func writesOpacityAsAState() throws {
        let font = try #require(Self.face)
        var watermark = PDFDecorationWriter.Watermark(content: .text("DRAFT"))
        watermark.opacity = 0.2

        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font, watermark: watermark), to: [0, 1],
            in: try PDFFile(data: Self.pages(2))
        )
        #expect(PageUnderTest.reopens(stamped, pages: 2))

        var states = Set<Int>()
        for index in 0 ..< 2 {
            let table = try Self.resources("ExtGState", of: stamped, page: index)
            let file = try PDFFile(data: stamped)
            let ours = table.filter { file.resolve($0.value).dictionaryValue?["ca"] != nil }
            #expect(ours.count == 1, "page \(index + 1) gained \(ours.count) graphics states")

            for (_, value) in ours {
                let state = try #require(file.resolve(value).dictionaryValue)
                #expect(abs((state["ca"]?.doubleValue ?? 0) - 0.2) < 0.0001)
                #expect(abs((state["CA"]?.doubleValue ?? 0) - 0.2) < 0.0001)
                #expect(state["Type"]?.nameValue == "ExtGState")
                states.insert(try #require(value.referenceValue?.number))
            }
        }
        #expect(states.count == 1, "one opacity, written \(states.count) times")
    }

    @Test("A watermark at full opacity needs no graphics state")
    func skipsTheStateWhenOpaque() throws {
        let font = try #require(Self.face)
        var watermark = PDFDecorationWriter.Watermark(content: .text("DRAFT"))
        watermark.opacity = 1

        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font, watermark: watermark), to: [0], in: try PDFFile(data: Self.pages(1))
        )
        #expect(try Self.resources("ExtGState", of: stamped, page: 0).isEmpty)
        #expect(Self.words(of: stamped, page: 0).joined(separator: " ").contains("DRAFT"))
    }

    @Test("A watermark with nothing in it is skipped, not refused")
    func skipsAnEmptyWatermark() throws {
        let font = try #require(Self.face)
        // A header going on beside it is still worth writing, and no picture
        // was ever picked — so nothing may be asked of the image writer.
        var blank = Self.decoration(font)
        blank.watermark = PDFDecorationWriter.Watermark(content: .image(Data()))

        let stamped = try PDFDecorationWriter.apply(blank, to: [0], in: try PDFFile(data: Self.pages(1)))
        #expect(PageUnderTest.reopens(stamped, pages: 1))
        #expect(try Self.resources("XObject", of: stamped, page: 0).isEmpty)
        #expect(try Self.resources("ExtGState", of: stamped, page: 0).isEmpty)
        #expect(Self.words(of: stamped, page: 0).joined(separator: " ").contains("Confidential"))
    }

    @Test("A picture watermark goes in as an XObject the page draws")
    func writesAPictureWatermark() throws {
        let font = try #require(Self.face)
        let logo = try #require(Self.picture(40, 20))
        var watermark = PDFDecorationWriter.Watermark(content: .image(logo))
        watermark.opacity = 0.3

        var plain = PDFDecorationWriter.Decoration()
        plain.font = font
        plain.watermark = watermark

        let stamped = try PDFDecorationWriter.apply(
            plain, to: [0, 1], in: try PDFFile(data: Self.pages(2))
        )
        #expect(PageUnderTest.reopens(stamped, pages: 2))

        var pictures = Set<Int>()
        for index in 0 ..< 2 {
            let table = try Self.resources("XObject", of: stamped, page: index)
            #expect(table.count == 1)
            for value in table.values { pictures.insert(try #require(value.referenceValue?.number)) }
        }
        #expect(pictures.count == 1, "the picture was embedded \(pictures.count) times")

        let before = try #require(RenderedPage(data: Self.pages(2), page: 0))
        let after = try #require(RenderedPage(data: stamped, page: 0))
        let middle = CGRect(x: 200, y: 340, width: 200, height: 100)
        #expect(after.ink(in: middle) > before.ink(in: middle), "the watermark isn’t drawn")

        // And it comes off like any other decoration, picture and all.
        let stripped = try PDFDecorationWriter.remove(from: [0, 1], in: try PDFFile(data: stamped))
        let cleared = try #require(RenderedPage(data: stripped, page: 0))
        #expect(cleared.ink(in: middle) == before.ink(in: middle))
    }

    // MARK: - Pages that are not the way up they look

    @Test("A turned page is decorated along the edge the reader sees as the top")
    func laysOutInTheSpaceTheReaderSees() throws {
        let paper = CGRect(x: 0, y: 0, width: 612, height: 792)

        // Unturned, the page is its own display: nothing but the crop's origin.
        let flat = PDFDecorationWriter.turned(paper, by: 0)
        #expect(flat.box == paper)
        #expect(flat.transform == .identity)

        // Turned a quarter clockwise, the sheet is shown on its side, and the
        // bottom left of what the reader sees is the bottom right of the sheet.
        let quarter = PDFDecorationWriter.turned(paper, by: 90)
        #expect(quarter.box == CGRect(x: 0, y: 0, width: 792, height: 612))
        #expect(CGPoint.zero.applying(quarter.transform) == CGPoint(x: 612, y: 0))
        #expect(
            CGPoint(x: 792, y: 612).applying(quarter.transform) == CGPoint(x: 0, y: 792)
        )

        let half = PDFDecorationWriter.turned(paper, by: 180)
        #expect(half.box == paper)
        #expect(CGPoint.zero.applying(half.transform) == CGPoint(x: 612, y: 792))

        let three = PDFDecorationWriter.turned(paper, by: 270)
        #expect(three.box == CGRect(x: 0, y: 0, width: 792, height: 612))
        #expect(CGPoint.zero.applying(three.transform) == CGPoint(x: 0, y: 792))

        // Several turns over, and backwards, are the same quarter.
        #expect(PDFDecorationWriter.turned(paper, by: 450) == quarter)
        #expect(PDFDecorationWriter.turned(paper, by: -90) == three)
    }

    @Test("A header on a turned page is set along the edge shown as its top")
    func drawsAlongTheDisplayedTop() throws {
        let font = try #require(Self.face)
        var top = PDFDecorationWriter.Decoration()
        top.font = font
        top.size = 14
        top.header = .init(left: "", centred: "Along the top", right: "")

        for degrees in [90, 270] {
            let stamped = try PDFDecorationWriter.apply(
                top, to: [0], in: try PDFFile(data: Self.rotated(degrees))
            )
            #expect(PageUnderTest.reopens(stamped, pages: 1))

            let read = try #require(PageUnderTest(data: stamped, page: 0))
            let run = try #require(
                read.model.runs.first { $0.text.contains("Along the top") },
                "the header wasn’t written at \(degrees)°"
            )

            // A quarter turn puts the top of the page down one of the sheet's
            // long sides, so the baseline runs up or down the sheet rather than
            // across it — and it starts a margin in from that side rather than
            // a margin down from the sheet's own top.
            #expect(abs(abs(run.angle) - .pi / 2) < 0.001, "the baseline is still horizontal")
            let margin = degrees == 90 ? run.origin.x : 612 - run.origin.x
            #expect(abs(margin - 36) < 1, "\(degrees)° put the header at x \(run.origin.x)")
            // Centred across the page it is shown on, which is the sheet's long
            // side: 792 points, so the middle of the line is near 396.
            #expect(abs(run.bounds.midY - 396) < 12)
        }
    }

    // MARK: - Refusals

    @Test("A decoration with nothing in it is refused rather than written")
    func refusesAnEmptyDecoration() throws {
        let font = try #require(Self.face)
        var empty = PDFDecorationWriter.Decoration()
        empty.font = font
        empty.header = .init(left: "  ", centred: "", right: "\t")

        #expect(throws: PDFDecorationWriter.DecorationError.self) {
            _ = try PDFDecorationWriter.apply(empty, to: [0], in: try PDFFile(data: Self.pages(1)))
        }
    }

    @Test("Text with no Self.face to set it in is refused rather than dropped")
    func refusesWithoutAFont() throws {
        var faceless = PDFDecorationWriter.Decoration()
        faceless.header = .init(left: "Nowhere to go", centred: "", right: "")

        #expect(throws: PDFDecorationWriter.DecorationError.self) {
            _ = try PDFDecorationWriter.apply(faceless, to: [0], in: try PDFFile(data: Self.pages(1)))
        }
    }

    @Test("A page that isn’t in the document is refused")
    func refusesAMissingPage() throws {
        let font = try #require(Self.face)
        #expect(throws: PDFPageOperations.PageError.self) {
            _ = try PDFDecorationWriter.apply(
                Self.decoration(font), to: [7, 9], in: try PDFFile(data: Self.pages(2))
            )
        }
    }

    // MARK: - The stamp itself

    @Test("The date written into /PieceInfo is one the reader reads back")
    func writesADateBothEndsAgree() throws {
        let zone = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let moment = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 25, hour: 14, minute: 7, second: 9
        )))

        let text = PDFDecorationWriter.stamp(moment, in: zone)
        #expect(text == "D:20260825140709-05'00'")

        let read = try #require(PDFMetadata.date(from: text))
        #expect(abs(read.timeIntervalSince(moment)) < 1)
    }

    @Test("A decorated page carries the date it was decorated on")
    func recordsWhenItWasStamped() throws {
        let font = try #require(Self.face)
        let stamped = try PDFDecorationWriter.apply(
            Self.decoration(font), to: [0], in: try PDFFile(data: Self.pages(1))
        )
        let file = try PDFFile(data: stamped)
        let pieces = try #require(
            file.resolve(try Self.dictionary(of: stamped, page: 0)["PieceInfo"]).dictionaryValue
        )
        let ours = try #require(file.resolve(pieces[PDFDecorationWriter.producer]).dictionaryValue)
        let bytes = try #require(file.resolve(ours["LastModified"]).stringBytes)
        let written = try #require(PDFMetadata.date(from: String(decoding: bytes, as: UTF8.self)))
        #expect(abs(written.timeIntervalSinceNow) < 300)
    }
}
