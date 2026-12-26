import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Everything a file says, wherever it says it: its raw bytes, every stream it
/// has unpacked, every string, and what two readers get out of its pages.
private func everything(in data: Data, password: String = "") throws -> String {
    var text = String(decoding: data, as: UTF8.self)
    let file = try PDFFile(data: data, password: password)
    func gather(_ value: PDFValue, _ depth: Int = 0) {
        guard depth < 40 else { return }
        switch value {
        case let .string(bytes): text += "\n" + PDFMetadata.string(from: bytes) + "\n" + String(decoding: bytes, as: UTF8.self)
        case let .array(items): items.forEach { gather($0, depth + 1) }
        case let .dictionary(entries): entries.values.forEach { gather($0, depth + 1) }
        case let .stream(stream):
            gather(.dictionary(stream.dictionary), depth + 1)
            if let body = file.decode(stream) { text += "\n" + String(decoding: body, as: UTF8.self) }
        default: break
        }
    }
    for number in 1 ... max(file.maximumObjectNumber, 1) { gather(file.object(number)) }
    gather(.dictionary(file.trailer))
    for page in file.pageReferences { text += "\n" + PDFTextReader.read(page: page, in: file).runs.map(\.text).joined() }
    let document = PDFDocument(data: data)
    _ = document?.unlock(withPassword: password)
    return text + "\n" + (document?.string ?? "")
}

private func runs(_ data: Data, page: Int = 0) throws -> [PDFTextRun] {
    let file = try PDFFile(data: data)
    return PDFTextReader.read(page: try #require(file.pageReference(at: page)), in: file).runs
}

/// Where some words are on a page, by PDFKit's reckoning rather than ours.
private func place(_ words: String, in data: Data, page: Int = 0) throws -> CGRect {
    let document = try #require(PDFDocument(data: data))
    let page = try #require(document.page(at: page))
    let found = try #require(document.findString(words, withOptions: []).first { $0.pages.first == page }, "“\(words)” isn’t there to redact")
    return found.bounds(for: page)
}

/// Whether two renderings agree everywhere but in some areas.
private func matches(_ a: RenderedPage, _ b: RenderedPage, except areas: [CGRect]) -> Int {
    guard a.width == b.width, a.height == b.height else { return .max }
    var different = 0
    for y in 0 ..< a.height {
        for x in 0 ..< a.width {
            let point = CGPoint(x: (CGFloat(x) + 0.5) / a.scale, y: (CGFloat(a.height - 1 - y) + 0.5) / a.scale)
            if areas.contains(where: { $0.insetBy(dx: -1.5, dy: -1.5).contains(point) }) { continue }
            let i = (y * a.width + x) * 4
            if (0 ..< 3).contains(where: { abs(Int(a.pixels[i + $0]) - Int(b.pixels[i + $0])) > 24 }) { different += 1 }
        }
    }
    return different
}

private func document(
    _ content: String, resources: String = "", annotations: String = "", catalog: String = "", more: [String] = [], pages: Int = 1
) -> Data {
    let kids = (0 ..< pages).map { "\(4 + $0) 0 R" }.joined(separator: " ")
    let page = "<< /Type /Page /Parent 2 0 R /Contents 3 0 R /Annots [\(annotations)] >>"
    return HandBuiltPDF(objects: [
        "<< /Type /Catalog /Pages 2 0 R \(catalog) >>",
        """
        << /Type /Pages /Kids [\(kids)] /Count \(pages) /MediaBox [0 0 400 300] /Resources << /Font << \
        /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> >> \(resources) >> >>
        """,
        HandBuiltPDF.stream("", content),
    ] + Array(repeating: page, count: pages) + more).data()
}

@Suite("Redaction")
struct RedactionTests {
    // MARK: - Words

    @Test("The words are gone from the file, and the rest hasn't moved")
    func text() throws {
        let original = document("BT /F1 14 Tf 30 200 Td (Pay Ada Lovelace 400 pounds) Tj 0 -20 Td (By Friday) Tj ET")
        let mark = try place("Ada Lovelace", in: original)
        let redacted = try PDFRedactor.redact([0: [mark]], in: PDFFile(data: original))

        let said = try everything(in: redacted)
        for word in ["Ada", "Lovelace", "Lovel", "416461"] { #expect(!said.contains(word), "“\(word)” is still in the file") }
        #expect(!redacted.starts(with: original.prefix(200)), "the original is still in front of it")

        let before = try runs(original), after = try runs(redacted)
        #expect(after.map(\.text).joined().filter { !$0.isWhitespace } == "Pay400poundsByFriday")
        // “400” starts where it did.
        let was = try #require(before.first).glyphOrigins[17], now = try #require(after.first)
        #expect(now.glyphOrigins.contains { abs($0.x - was.x) < 0.02 && abs($0.y - was.y) < 0.02 })

        let page = try #require(RenderedPage(data: redacted, page: 0))
        #expect(page.ink(in: mark.insetBy(dx: 1, dy: 1)) > Int(mark.width * mark.height * 4 * 0.9), "there’s no box over it")
        #expect(try matches(#require(RenderedPage(data: original, page: 0)), page, except: [mark]) < 12)
    }

    @Test("Every way of showing text is covered", arguments: [
        "BT /F1 14 Tf 30 200 Td [(Se) -30 (cr) 20 (et)] TJ ( stays) Tj ET",
        "BT /F1 14 Tf 16 TL 30 216 Td (Secret stays) ' ET",
        "BT /F1 14 Tf 16 TL 30 216 Td 2 1 (Secret stays) \" ET",
        "BT /F1 14 Tf 3 Tr 30 200 Td (Secret stays) Tj ET",
        "BT /F1 14 Tf 80 Tz 1 Tc 4 Tw 30 200 Td (Secret stays) Tj ET",
        "q 0 1 -1 0 250 40 cm BT /F1 14 Tf 30 60 Td (Secret stays) Tj ET Q",
        "BT /F1 1 Tf 14 0 0 14 30 200 Tm (Secret stays) Tj ET",
        "/Span << /ActualText (Secret stays) >> BDC BT /F1 14 Tf 30 200 Td (Secret stays) Tj ET EMC",
    ])
    func showing(_ content: String) throws {
        let original = document(content)
        let letters = try runs(original).flatMap { zip($0.glyphs, $0.glyphOrigins) }.prefix(6)
        let last = try #require(letters.last), first = try #require(letters.first)
        let mark = CGRect(x: first.1.x, y: first.1.y, width: 1, height: 1)
            .union(CGRect(x: last.1.x, y: last.1.y, width: 1, height: 1)).insetBy(dx: -3, dy: -3)
        let said = try everything(in: PDFRedactor.redact([0: [mark]], in: PDFFile(data: original)))
        #expect(!said.contains("Secret") && !said.contains("ecre"))
        #expect(said.contains("stay"))
    }

    @Test("Nothing survives from the versions before")
    func history() throws {
        var data = document("BT /F1 14 Tf 30 200 Td (Secret plan) Tj ET")
        // Two ordinary edits, each of which leaves the old text behind it.
        for _ in 0 ..< 2 { data = try PDFPageOperations.rotate(page: 0, by: 180, in: PDFFile(data: data)) }
        let redacted = try PDFRedactor.redact([0: [CGRect(x: 25, y: 190, width: 200, height: 30)]], in: PDFFile(data: data))
        #expect(try !everything(in: redacted).contains("Secret"))
        #expect(String(decoding: redacted, as: UTF8.self).components(separatedBy: "%%EOF").count == 2)
    }

    @Test("Anywhere in the corpus, a paragraph comes out and the page stays put", arguments: Corpus.files.filter { !$0.isDamaged })
    func corpus(_ subject: CorpusFile) throws {
        for page in PageUnderTest.pages(of: subject.data).prefix(2) {
            guard let block = page.unfilteredBlocks.max(by: { $0.text.count < $1.text.count }), block.text.count > 8 else { continue }
            let index = page.file.pageReferences.firstIndex(of: page.page) ?? 0
            let mark = block.bounds.insetBy(dx: -1, dy: -1)
            let redacted = try PDFRedactor.redact([index: [mark]], in: page.file)

            #expect(PageUnderTest.reopens(redacted, pages: page.file.pageCount))
            let left = try runs(redacted, page: index)
            for run in left where !run.text.allSatisfy(\.isWhitespace) {
                #expect(!mark.insetBy(dx: 2, dy: 2).contains(CGPoint(x: run.origin.x + 0.5, y: run.origin.y + 1)), "“\(run.text)” is still under the mark")
            }
            let before = try #require(RenderedPage(data: subject.data, page: index, scale: 1))
            let after = try #require(RenderedPage(data: redacted, page: index, scale: 1))
            let changed = matches(before, after, except: [mark])
            #expect(changed < before.width * before.height / 2000, "\(changed) pixels changed outside the mark")
        }
    }

    // MARK: - Pictures

    /// Four pixels square: a red half, and a blue half that spells something.
    private static let picture = HandBuiltPDF.stream(
        "/Type /XObject /Subtype /Image /Width 4 /Height 4 /BitsPerComponent 8 /ColorSpace /DeviceRGB",
        String(repeating: "REDredBLUblu", count: 4)
    )

    @Test("A picture loses the pixels under the mark, in the picture")
    func pixels() throws {
        let original = document("q 200 0 0 200 50 50 cm /P Do Q", resources: "/XObject << /P 5 0 R >>", more: [Self.picture])
        let mark = CGRect(x: 150, y: 50, width: 100, height: 200)
        let redacted = try PDFRedactor.redact([0: [mark]], in: PDFFile(data: original))
        let said = try everything(in: redacted)
        #expect(!said.contains("BLUblu"), "the original picture is still in the file")

        // Lift the box off and look at what's underneath.
        let file = try PDFFile(data: redacted)
        let pictures = (1 ... file.maximumObjectNumber).compactMap { PDFPicture(.reference(number: $0, generation: 0), in: file) }
        #expect(pictures.count == 1)
        let found = try #require(pictures.first)
        let bitmap = try #require(found.drawn())
        let bytes = try #require(bitmap.data).bindMemory(to: UInt8.self, capacity: bitmap.bytesPerRow * 4)
        for row in 0 ..< 4 {
            for column in 2 ..< 4 { #expect(bytes[row * bitmap.bytesPerRow + column * 4 + 2] == 0, "blue at \(column),\(row)") }
            #expect(bytes[row * bitmap.bytesPerRow] > 60, "the red half went too")
        }
    }

    @Test("A page that draws the same picture keeps it, and one that only lists it doesn't")
    func sharedPictures() throws {
        // Both pages share one list of resources, and one stream of content.
        let both = document("q 200 0 0 200 50 50 cm /P Do Q", resources: "/XObject << /P 6 0 R >>", more: [Self.picture], pages: 2)
        let mark = CGRect(x: 0, y: 0, width: 400, height: 300)
        #expect(try everything(in: PDFRedactor.redact([0: [mark]], in: PDFFile(data: both))).contains("BLUblu"))
        #expect(try !everything(in: PDFRedactor.redact([0: [mark], 1: [mark]], in: PDFFile(data: both))).contains("BLUblu"))

        var listed = try PDFFile(data: both)
        var writer = PDFIncrementalWriter(file: listed)
        var second = try #require(listed.object(5).dictionaryValue)
        second["Contents"] = writer.add(.stream(PDFObjectWriter.stream(Data("0 0 10 10 re f".utf8))))
        writer.set(5, to: .dictionary(second))
        listed = try PDFFile(data: writer.build())
        #expect(try !everything(in: PDFRedactor.redact([0: [mark]], in: listed)).contains("BLUblu"), "kept by a page that never draws it")
    }

    @Test("Text drawn through a form goes from the form, and only for this page")
    func forms() throws {
        let form = HandBuiltPDF.stream(
            "/Type /XObject /Subtype /Form /BBox [0 0 300 50] /Matrix [1 0 0 1 20 100]",
            "BT /F1 14 Tf 10 20 Td (Secret stays) Tj ET"
        )
        let original = document("/X Do", resources: "/XObject << /X 6 0 R >>", more: [form], pages: 2)
        let mark = try place("Secret", in: original)
        let one = try PDFRedactor.redact([0: [mark]], in: PDFFile(data: original))
        #expect(try runs(one).map(\.text).joined().trimmingCharacters(in: .whitespaces) == "stays")
        #expect(try runs(one, page: 1).map(\.text).joined() == "Secret stays")
        #expect(try !everything(in: PDFRedactor.redact([0: [mark], 1: [mark]], in: PDFFile(data: original))).contains("Secret"))
    }

    // MARK: - Shapes

    @Test("Lines and shapes are cut where they cross the mark")
    func paths() throws {
        let original = document("""
        1 0 0 rg 20 20 360 40 re f 0 0 1 RG 4 w 20 150 m 380 150 l S 0 1 0 rg 150 200 30 30 re f \
        q 0 0 400 300 re W n 0.5 g 300 200 m 380 200 l 340 260 l h B Q
        """)
        let mark = CGRect(x: 100, y: 10, width: 100, height: 260)
        let redacted = try PDFRedactor.redact([0: [mark]], in: PDFFile(data: original), color: PDFColor(red: 1, green: 1, blue: 1))
        let before = try #require(RenderedPage(data: original, page: 0)), after = try #require(RenderedPage(data: redacted, page: 0))
        #expect(matches(before, after, except: [mark]) < 20)

        // The box is white here, so anything left under it would have to be
        // found in the operators instead.
        let file = try PDFFile(data: redacted)
        let first = try #require(file.pageReference(at: 0))
        let content = [UInt8](try #require(file.contentBytes(forPage: first)))
        var box = CGRect.null
        var pieces: [CGRect] = []
        for operation in PDFContentStream.parse(content) {
            let n = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
            switch operation.name {
            case "m": if !box.isNull { pieces.append(box) }; box = CGRect(x: n[0], y: n[1], width: 0, height: 0)
            case "l": box = box.union(CGRect(x: n[0], y: n[1], width: 0, height: 0))
            case "f*", "S": pieces.append(box); box = .null
            default: break
            }
        }
        #expect(pieces.count >= 4)
        for piece in pieces { #expect(piece.maxX <= 100.1 || piece.minX >= 199.9, "\(piece) still crosses the mark") }
    }

    // MARK: - What isn't on the page

    @Test("Comments and fields under the mark go, with what they say")
    func annotations() throws {
        let original = document(
            "BT /F1 14 Tf 30 200 Td (Hello) Tj ET", annotations: "5 0 R 6 0 R 7 0 R 8 0 R",
            catalog: "/AcroForm << /Fields [7 0 R 8 0 R] >> /StructTreeRoot << /Type /StructTreeRoot /K << /Alt (Secret alt) >> >>",
            more: [
                "<< /Type /Annot /Subtype /Text /Rect [100 100 120 120] /Contents (Secret comment) >>",
                "<< /Type /Annot /Subtype /Popup /Rect [300 10 390 60] /Parent 5 0 R /Contents (Secret popup) >>",
                "<< /Type /Annot /Subtype /Widget /FT /Tx /T (ssn) /V (Secret value) /Rect [130 100 200 120] >>",
                "<< /Type /Annot /Subtype /Widget /FT /Tx /T (city) /V (London) /Rect [130 10 200 30] >>",
            ]
        )
        let redacted = try PDFRedactor.redact([0: [CGRect(x: 90, y: 90, width: 120, height: 40)]], in: PDFFile(data: original))
        let said = try everything(in: redacted)
        #expect(!said.contains("Secret"))
        #expect(PDFFormReader.read(try PDFFile(data: redacted)).map(\.name) == ["city"])
        #expect(said.contains("Hello") && said.contains("London"))
    }

    @Test("A protected file stays protected")
    func protected() throws {
        let plain = document("BT /F1 14 Tf 30 200 Td (Secret stays) Tj ET")
        let mark = try place("Secret", in: plain)
        let locked = try PDFDocumentRewriter.rewrite(PDFFile(data: plain), protecting: .new(user: "u", owner: "o", permissions: .all))
        let redacted = try PDFRedactor.redact([0: [mark]], in: PDFFile(data: locked, password: "o"))
        #expect(try PDFFile(data: redacted).isEncrypted)
        let said = try everything(in: redacted, password: "u")
        #expect(!said.contains("Secret") && said.contains("stays"))
    }

    @Test("Marking nothing is refused")
    func nothing() throws {
        let file = try PDFFile(data: document("BT ET"))
        #expect(throws: PDFRedactor.RedactionError.self) { _ = try PDFRedactor.redact([:], in: file) }
        #expect(throws: PDFRedactor.RedactionError.self) { _ = try PDFRedactor.redact([0: [.zero]], in: file) }
    }
}
