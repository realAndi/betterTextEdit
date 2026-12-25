import Foundation
import PDFKit
import Testing

/// The half of an object's name that is not its number.
///
/// A PDF names an object by number *and* generation. A file written in one
/// pass is generation zero throughout, which is nearly every file and is why
/// nothing else in this suite has to think about it. A file that has lived
/// through deletions and had its free list reused carries objects at
/// generations above zero, and every reference into one names the generation
/// as well: write `4 0 obj` over a `4 3 obj` and the file still opens, still
/// has its pages, and still draws exactly what it drew before, because the
/// original is sitting where it always was and every `4 3 R` walks straight
/// past the replacement to reach it. There is nothing to see, which is why it
/// is worth a suite.
@Suite("Generations")
struct GenerationTests {
    /// A one-page file whose page and content stream can be put at whatever
    /// generation a test wants, with every reference into them spelled to
    /// match.
    private static func fixture(page: Int = 0, contents: Int = 0) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 \(page) R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 \(contents) R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (Objects here carry generations of their own.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ], generations: [0, 0, page, contents, 0]).data()
    }

    /// What object 4 is replaced with. Left uncompressed so that the bytes the
    /// writer appends can be stated exactly rather than approximately.
    private static let replacement = PDFValue.stream(PDFObjectWriter.stream(Data("""
    BT
    /F1 12 Tf
    72 700 Td
    (Rewritten through the incremental writer.) Tj
    ET
    """.utf8), compress: false))

    /// Where an appended object starts: the fixture ends on a newline, so the
    /// writer has none of its own to add first.
    private static func appended(_ updated: Data, after original: Data) -> Data {
        Data(updated.dropFirst(original.count))
    }

    // MARK: - Reading

    @Test("Generations are read out of a classic table")
    func classicTableRecordsGenerations() throws {
        let file = try PDFFile(data: Self.fixture(page: 2, contents: 3))
        #expect(!file.isRepaired)
        #expect(file.generation(of: 1) == 0, "the catalog was written at generation 0")
        #expect(file.generation(of: 3) == 2, "the page was written at generation 2")
        #expect(file.generation(of: 4) == 3, "the content stream was written at generation 3")

        // The reference the file hands out has to name the generation too, or
        // anything that writes the page back out invents one.
        let page = try #require(file.pageReference(at: 0))
        #expect(page.referenceValue?.generation == 2)
        #expect(file.contentStreamNumbers(forPage: page) == [4])
    }

    @Test("A cross-reference stream's third field is a generation")
    func crossReferenceStreamRecordsGenerations() throws {
        let file = try PDFFile(data: StreamedXRefPDF.oneGenerationalPage)
        #expect(file.usesCrossReferenceStreams)
        #expect(!file.isRepaired)
        #expect(file.pageCount == 1)
        #expect(file.generation(of: 3) == 4, "the page was written at generation 4")
        #expect(file.generation(of: 5) == 7, "the content stream was written at generation 7")
    }

    // MARK: - Writing

    @Test("A replaced object is written at the generation it already had")
    func replacementKeepsItsGeneration() throws {
        let original = Self.fixture(page: 2, contents: 3)
        let file = try PDFFile(data: original)

        var writer = PDFIncrementalWriter(file: file)
        writer.set(4, to: Self.replacement)
        let updated = try writer.build()
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")

        let object = Data("4 3 obj\n".utf8)
            + PDFObjectWriter.data(for: Self.replacement)
            + Data("\nendobj\n".utf8)
        #expect(
            Self.appended(updated, after: original).starts(with: object),
            "the appended object is not headed 4 3 obj"
        )

        // Twenty bytes, and the middle five are the generation.
        let row = "xref\n4 1\n" + String(format: "%010d %05d n \n", original.count, 3)
        let tail = String(decoding: updated.dropFirst(original.count + object.count), as: UTF8.self)
        #expect(tail.hasPrefix(row), "the xref row does not carry generation 3")
    }

    @Test("A reopened file finds the replacement at its own generation")
    func replacementIsFoundOnReopening() throws {
        let original = Self.fixture(page: 2, contents: 3)
        var writer = PDFIncrementalWriter(file: try PDFFile(data: original))
        writer.set(4, to: Self.replacement)
        let updated = try writer.build()

        let reopened = try PDFFile(data: updated)
        #expect(!reopened.isRepaired, "the appended section did not read back")
        #expect(reopened.generation(of: 4) == 3, "the replacement changed the object's identity")
        #expect(reopened.generation(of: 3) == 2, "the page's generation was disturbed")

        let page = try #require(reopened.pageReference(at: 0))
        let body = String(decoding: reopened.contentBytes(forPage: page) ?? Data(), as: UTF8.self)
        #expect(body.contains("Rewritten through"), "the page does not draw the replacement")
        #expect(PageUnderTest.reopens(updated, pages: 1), "PDFKit will not take the result")
    }

    @Test("A cross-reference stream row carries the generation too")
    func streamedTableKeepsItsGeneration() throws {
        let original = StreamedXRefPDF.oneGenerationalPage
        var writer = PDFIncrementalWriter(file: try PDFFile(data: original))
        writer.set(5, to: Self.replacement)
        let updated = try writer.build()
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")

        let tail = String(decoding: Self.appended(updated, after: original), as: UTF8.self)
        #expect(tail.contains("5 7 obj"), "the appended object is not headed 5 7 obj")

        // The row itself is binary, so it is read back rather than matched:
        // the generation reaching the reopened file is the writer having put
        // it in the third field and nowhere else.
        let reopened = try PDFFile(data: updated)
        #expect(reopened.usesCrossReferenceStreams, "the update answered in the wrong form")
        #expect(!reopened.isRepaired, "the appended section did not read back")
        #expect(reopened.generation(of: 5) == 7, "the row does not carry generation 7")

        let page = try #require(reopened.pageReference(at: 0))
        let body = String(decoding: reopened.contentBytes(forPage: page) ?? Data(), as: UTF8.self)
        #expect(body.contains("Rewritten through"), "the page does not draw the replacement")
    }

    @Test("Generation zero goes out as five zeros")
    func generationZeroIsUnchanged() throws {
        let original = Self.fixture()
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 4) == 0)

        var writer = PDFIncrementalWriter(file: file)
        writer.set(4, to: Self.replacement)
        let updated = try writer.build()

        // The shape every other fixture in the corpus is written in, stated
        // here because nothing else in the suite states it.
        let object = Data("4 0 obj\n".utf8)
            + PDFObjectWriter.data(for: Self.replacement)
            + Data("\nendobj\n".utf8)
        #expect(Self.appended(updated, after: original).starts(with: object))

        let row = "xref\n4 1\n" + String(format: "%010d %05d n \n", original.count, 0)
        let tail = String(decoding: updated.dropFirst(original.count + object.count), as: UTF8.self)
        #expect(tail.hasPrefix(row))
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }
}

// MARK: - A file indexed by a cross-reference stream

/// The PDF 1.5 form of `HandBuiltPDF`, written out by hand for the same reason.
///
/// A classic table spells a generation in five digits; a cross-reference stream
/// puts it in the last field of a type-1 row, as bytes. Nothing in the corpus
/// carries one — every generated file is written in a single pass and is
/// therefore generation zero throughout — so the only way to have a file whose
/// stream says otherwise is to write one.
///
/// It is also the only file in the suite indexed the PDF 1.5 way at all, so
/// `PageTests` builds its trees out of it too.
struct StreamedXRefPDF {
    var objects: [(generation: Int, body: String)]

    /// One page at generation 4, drawing a content stream at generation 7.
    static let oneGenerationalPage = StreamedXRefPDF(objects: [
        (0, "<< /Type /Catalog /Pages 2 0 R >>"),
        (0, "<< /Type /Pages /Kids [3 4 R] /Count 1 >>"),
        (4, """
        << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
        /Resources << /Font << /F1 4 0 R >> >> /Contents 5 7 R >>
        """),
        (0, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
        (7, HandBuiltPDF.stream("", """
        BT
        /F1 12 Tf
        72 700 Td
        (Indexed by a cross-reference stream.) Tj
        ET
        """)),
    ]).data()

    func data() -> Data {
        var out = Data("%PDF-1.5\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(out.count)
            out.append(Data("\(index + 1) \(object.generation) obj\n\(object.body)\nendobj\n".utf8))
        }

        // The stream is an object like any other, and has to index itself.
        let number = objects.count + 1
        let start = out.count

        // Object 0, the head of the free list, is always type 0 at generation
        // 65535 — and is the row that proves the widths are being read right.
        var rows = Data([0, 0, 0, 0, 0, 0xFF, 0xFF])
        func row(offset: Int, generation: Int) {
            rows.append(1) // in use, at an offset
            rows.append(UInt8(truncatingIfNeeded: offset >> 24))
            rows.append(UInt8(truncatingIfNeeded: offset >> 16))
            rows.append(UInt8(truncatingIfNeeded: offset >> 8))
            rows.append(UInt8(truncatingIfNeeded: offset))
            rows.append(UInt8(truncatingIfNeeded: generation >> 8))
            rows.append(UInt8(truncatingIfNeeded: generation))
        }
        for (index, offset) in offsets.enumerated() {
            row(offset: offset, generation: objects[index].generation)
        }
        row(offset: start, generation: 0)

        // No /Index, so the rows run from object 0 up to /Size, and no /Filter,
        // so /Length is the count of the bytes as they stand.
        out.append(Data("""
        \(number) 0 obj
        << /Type /XRef /Size \(number + 1) /W [1 4 2] /Root 1 0 R /Length \(rows.count) >>
        stream

        """.utf8))
        out.append(rows)
        out.append(Data("\nendstream\nendobj\nstartxref\n\(start)\n%%EOF\n".utf8))
        return out
    }
}
