import Foundation
import PDFKit
import Testing

/// Where a file's bytes went.
///
/// An audit is a report nobody can check by looking, which makes it the kind of
/// feature that goes wrong quietly: a bin that misses a category, or an object
/// counted in two places, still produces a bar and a set of plausible numbers.
/// So the tests are built the other way round from the report. The fixture
/// states exactly what is in the file — one image, one embedded face, a page's
/// content, a stream a second revision abandoned — and every bin is held to the
/// bytes those objects actually occupy, worked out from the strings the fixture
/// was written from rather than from what the audit says about them.
///
/// Over that sits the one invariant that makes the whole report worth reading:
/// the bins add up to the file's length, on the fixtures and on every document
/// in the corpus. It is not a formality. Extents come from a scan, and two
/// objects whose extents overlapped — a stream whose length lied, an `obj` in
/// the middle of somebody's compressed data — would double-count bytes and push
/// the total past the file. That is precisely the failure a stacked bar hides.
@Suite("Space")
struct SpaceTests {
    // MARK: - A file with one of everything

    /// The objects the original revision is written from, in order.
    ///
    /// Object 9 is the interesting one. It is a second content stream on the
    /// page — the shape a header, a watermark or any other decoration this
    /// engine appends takes — and the second revision writes a page that no
    /// longer names it. Nothing removes the stream itself, because an
    /// incremental update cannot remove anything, which is exactly the space
    /// this feature exists to find.
    private enum Original {
        static let catalog = "<< /Type /Catalog /Pages 2 0 R >>"
        static let pages = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
        static let page = """
        << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
        /Resources << /Font << /F1 5 0 R >> /XObject << /Im1 8 0 R >> >> \
        /Contents [4 0 R 9 0 R] >>
        """
        static let content = HandBuiltPDF.stream("", """
        BT
        /F1 12 Tf
        72 700 Td
        (Audited.) Tj
        ET
        """)
        static let font = """
        << /Type /Font /Subtype /TrueType /BaseFont /AAAAAA+Helvetica \
        /FirstChar 32 /LastChar 122 /FontDescriptor 6 0 R >>
        """
        static let descriptor = """
        << /Type /FontDescriptor /FontName /AAAAAA+Helvetica /Flags 32 \
        /ItalicAngle 0 /Ascent 718 /Descent -207 /CapHeight 718 /StemV 88 \
        /FontBBox [-166 -225 1000 931] /FontFile2 7 0 R >>
        """
        /// A font program: a stream with a length and nothing else to go on,
        /// which is why the audit has to find it through the descriptor.
        static let program = HandBuiltPDF.stream("/Length1 600", String(repeating: "F", count: 600))
        /// Sixteen square of grey, spelled in hex so the fixture stays text.
        static let image = HandBuiltPDF.stream(
            "/Type /XObject /Subtype /Image /Width 16 /Height 16 "
                + "/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /ASCIIHexDecode",
            String(repeating: "00", count: 256) + ">"
        )
        static let decoration = HandBuiltPDF.stream("", "q 1 0 0 1 0 0 cm 0.9 g Q")

        static let all = [
            catalog, pages, page, content, font, descriptor, program, image, decoration,
        ]
    }

    /// The page as the second revision writes it: the same page, without the
    /// decoration in its `/Contents`.
    private static let retyped = PDFValue.dictionary([
        "Type": .name("Page"),
        "Parent": .reference(number: 2, generation: 0),
        "MediaBox": .array([.integer(0), .integer(0), .integer(612), .integer(792)]),
        "Resources": .dictionary([
            "Font": .dictionary(["F1": .reference(number: 5, generation: 0)]),
            "XObject": .dictionary(["Im1": .reference(number: 8, generation: 0)]),
        ]),
        "Contents": .reference(number: 4, generation: 0),
    ])

    private static func original() -> Data {
        HandBuiltPDF(objects: Original.all).data()
    }

    /// The same file with the decoration retired, as an incremental update —
    /// the engine's own writer, so the second revision is the shape a real edit
    /// leaves rather than one written to be measured.
    private static func edited() throws -> (before: Data, after: Data) {
        let before = original()
        var writer = PDFIncrementalWriter(file: try PDFFile(data: before))
        writer.set(3, to: retyped)
        return (before, try writer.build())
    }

    /// The bytes one of the fixture's objects occupies: from its own number to
    /// the `endobj` that closes it, which is the extent the audit measures. The
    /// line break after `endobj` is syntax between objects and is not part of
    /// either.
    private static func extent(_ number: Int, _ body: String) -> Int {
        "\(number) 0 obj\n\(body)\nendobj".utf8.count
    }

    /// The same for an object the incremental writer appended.
    private static func extent(_ number: Int, value: PDFValue) -> Int {
        PDFObjectWriter.indirectObject(number: number, value: value).count - 1
    }

    // MARK: - The bins

    @Test("Every object lands in the bin it belongs to, to the byte")
    func binsAreExact() throws {
        let (_, after) = try Self.edited()
        let report = PDFSpaceAudit.audit(try PDFFile(data: after))

        #expect(report.bytes(of: .images) == Self.extent(8, Original.image))
        #expect(report.bytes(of: .fonts) == Self.extent(5, Original.font)
            + Self.extent(6, Original.descriptor)
            + Self.extent(7, Original.program))
        #expect(report.bytes(of: .content) == Self.extent(4, Original.content))
        // The catalog, the page tree, and the page the second revision wrote.
        #expect(report.bytes(of: .structure) == Self.extent(1, Original.catalog)
            + Self.extent(2, Original.pages)
            + Self.extent(3, value: Self.retyped))
        #expect(report.bytes(of: .superseded) == Self.extent(3, Original.page))
        #expect(report.bytes(of: .unreferenced) == Self.extent(9, Original.decoration))

        #expect(report.count(of: .images) == 1)
        #expect(report.count(of: .fonts) == 3)
        #expect(report.count(of: .content) == 1)
        #expect(report.count(of: .structure) == 3)
        #expect(report.count(of: .superseded) == 1)
        #expect(report.count(of: .unreferenced) == 1)
    }

    @Test("The bins add up to the file")
    func binsAddUp() throws {
        let (before, after) = try Self.edited()
        for data in [before, after] {
            let report = PDFSpaceAudit.audit(try PDFFile(data: data))
            #expect(report.total == data.count)
            #expect(report.groups.reduce(0) { $0 + $1.bytes } == report.total)
            // Everything the objects did not account for, which is the tables,
            // the trailers and the whitespace between them.
            #expect(report.bytes(of: .overhead) > 0)
        }
    }

    @Test("An image is stated as its pixels, its filter and the page that draws it")
    func imagesAreDescribed() throws {
        let (_, after) = try Self.edited()
        let report = PDFSpaceAudit.audit(try PDFFile(data: after))

        let items = try #require(report.group(.images)?.items)
        #expect(items.count == 1)
        #expect(items.first?.number == 8)
        #expect(items.first?.detail == "16 × 16, ASCIIHexDecode")
        #expect(items.first?.pages == [0])
    }

    @Test("An embedded font carries the name of the face it is")
    func fontProgramsAreNamed() throws {
        let (_, after) = try Self.edited()
        let report = PDFSpaceAudit.audit(try PDFFile(data: after))

        let items = try #require(report.group(.fonts)?.items)
        #expect(Set(items.map(\.number)) == [5, 6, 7])
        // The program among them: the largest, and named by its descriptor
        // rather than by anything in itself.
        let program = try #require(items.first { $0.number == 7 })
        #expect(program.detail == "AAAAAA+Helvetica")
    }

    // MARK: - What an edit cost

    @Test("A file written once has one revision and nothing to reclaim")
    func oneRevisionIsClean() throws {
        let report = PDFSpaceAudit.audit(try PDFFile(data: Self.original()))

        #expect(report.revisions == 1)
        #expect(report.appended == 0)
        #expect(report.reclaimable == 0)
        #expect(report.bytes(of: .superseded) == 0)
        #expect(report.bytes(of: .unreferenced) == 0)
        // The decoration is still drawn here, so it is content rather than
        // waste — the same object, in a different bin, on the strength of one
        // reference.
        #expect(report.bytes(of: .content) == Self.extent(4, Original.content)
            + Self.extent(9, Original.decoration))
    }

    @Test("The second revision is counted, and measured from the end of the first")
    func revisionsAreCounted() throws {
        let (before, after) = try Self.edited()
        let report = PDFSpaceAudit.audit(try PDFFile(data: after))

        #expect(report.revisions == 2)
        #expect(report.appended == after.count - before.count)
    }

    @Test("Reclaimable is the retired stream and the page it hung off")
    func reclaimableIsWaste() throws {
        let (_, after) = try Self.edited()
        let report = PDFSpaceAudit.audit(try PDFFile(data: after))

        #expect(report.reclaimable == Self.extent(9, Original.decoration)
            + Self.extent(3, Original.page))
        #expect(report.reclaimable == report.bytes(of: .superseded)
            + report.bytes(of: .unreferenced))
        // And it is a fraction of the file rather than most of it, which is the
        // sanity check on a number offered as "about this much could go".
        #expect(report.reclaimable < report.total / 2)
    }

    // MARK: - Objects with no extent of their own

    @Test("An object stream is counted whole, and its contents are not slandered")
    func containersAreCountedWhole() throws {
        let fixture = Self.packed()
        let file = try PDFFile(data: fixture.data)
        #expect(file.usesCrossReferenceStreams, "the fixture is not indexed by a stream")
        #expect(file.pageCount == 1, "the fixture's page is not reachable")

        let report = PDFSpaceAudit.audit(file)
        #expect(report.total == fixture.data.count)
        #expect(report.groups.reduce(0) { $0 + $1.bytes } == report.total)

        // The container is structure, whole, and once — never mind that three
        // objects are inside it and that nothing in the file refers to it.
        #expect(report.bytes(of: .structure) == fixture.extents[1])
        #expect(report.count(of: .structure) == 1)
        #expect(report.bytes(of: .unreferenced) == 0)
        #expect(report.group(.structure)?.items.first?.detail == "3 objects inside")
        #expect(report.containers == 1)
        #expect(report.contained == 3)

        // The stream that stayed outside is binned as what it is, and the
        // cross-reference stream is overhead like the table it replaces.
        #expect(report.bytes(of: .content) == fixture.extents[5])
        #expect(report.bytes(of: .overhead) == report.total
            - (fixture.extents[1] ?? 0) - (fixture.extents[5] ?? 0))
        #expect(report.revisions == 1)
    }

    // MARK: - Everything else

    @Test("The bins add up on every document in the corpus", arguments: Corpus.files)
    func corpusAddsUp(_ subject: CorpusFile) throws {
        let report = PDFSpaceAudit.audit(try PDFFile(data: subject.data))

        #expect(report.total == subject.data.count, "\(subject.name): the wrong total")
        #expect(
            report.groups.reduce(0) { $0 + $1.bytes } == report.total,
            "\(subject.name): the bins do not add up"
        )
        #expect(report.revisions >= 1, "\(subject.name): no revision at all")
        #expect(report.appended <= report.total, "\(subject.name): more appended than there is")
        #expect(
            report.reclaimable == report.bytes(of: .superseded) + report.bytes(of: .unreferenced),
            "\(subject.name): reclaimable is not the waste"
        )

        for group in report.groups {
            #expect(group.bytes > 0, "\(subject.name): an empty bin was listed")
            #expect(
                group.items.reduce(0) { $0 + $1.bytes } <= group.bytes,
                "\(subject.name): a bin's items outweigh it"
            )
            #expect(
                group.items.count <= group.count,
                "\(subject.name): more items than objects"
            )
        }
    }

    @Test("Nothing is counted twice", arguments: Corpus.files)
    func objectsAreCountedOnce(_ subject: CorpusFile) throws {
        let report = PDFSpaceAudit.audit(try PDFFile(data: subject.data))
        let offsets = report.groups.flatMap { $0.items.map(\.offset) }
        #expect(Set(offsets).count == offsets.count, "\(subject.name): one object in two bins")
    }

    // MARK: - A file whose objects live inside another object

    /// A fixture and the extents its own layout says the audit should measure.
    private struct Packed {
        var data: Data
        var extents: [Int: Int]
    }

    /// A PDF 1.5 file whose catalog, page tree and page are packed into an
    /// object stream, indexed by a cross-reference stream.
    ///
    /// Written out by hand for the reason every other structure here is: no
    /// generated file carries one, because everything this engine writes is
    /// written the plain way. Streams cannot be packed — an object stream holds
    /// no stream — so the page's content stays outside it, which is what makes
    /// the file worth auditing rather than just parsing.
    private static func packed() -> Packed {
        var out = Data("%PDF-1.5\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        let inside = [
            (number: 2, body: "<< /Type /Catalog /Pages 3 0 R >>"),
            (number: 3, body: "<< /Type /Pages /Kids [4 0 R] /Count 1 >>"),
            (number: 4, body: "<< /Type /Page /Parent 3 0 R /MediaBox [0 0 612 792] /Contents 5 0 R >>"),
        ]

        // The container's body: a header of `number offset` pairs, and then the
        // objects themselves, with /First saying where the pairs stop.
        var payload = ""
        var pairs: [String] = []
        for object in inside {
            pairs.append("\(object.number) \(payload.utf8.count)")
            payload += object.body + "\n"
        }
        let header = pairs.joined(separator: " ") + "\n"
        let body = header + payload

        var extents: [Int: Int] = [:]
        var offsets: [Int: Int] = [:]

        func object(_ number: Int, _ text: String) {
            offsets[number] = out.count
            let written = "\(number) 0 obj\n\(text)\nendobj\n"
            extents[number] = written.utf8.count - 1
            out.append(Data(written.utf8))
        }

        object(1, """
        << /Type /ObjStm /N \(inside.count) /First \(header.utf8.count) /Length \(body.utf8.count) >>
        stream
        \(body)
        endstream
        """)
        object(5, HandBuiltPDF.stream("", "BT ET"))

        // The cross-reference stream indexes the container at an offset, the
        // three objects inside it by container and position, and itself.
        let start = out.count
        var rows = Data([0, 0, 0, 0, 0, 0xFF, 0xFF])
        func row(_ type: UInt8, _ second: Int, _ third: Int) {
            rows.append(type)
            rows.append(UInt8(truncatingIfNeeded: second >> 24))
            rows.append(UInt8(truncatingIfNeeded: second >> 16))
            rows.append(UInt8(truncatingIfNeeded: second >> 8))
            rows.append(UInt8(truncatingIfNeeded: second))
            rows.append(UInt8(truncatingIfNeeded: third >> 8))
            rows.append(UInt8(truncatingIfNeeded: third))
        }
        row(1, offsets[1] ?? 0, 0)
        for index in inside.indices { row(2, 1, index) }
        row(1, offsets[5] ?? 0, 0)
        row(1, start, 0)

        out.append(Data("""
        6 0 obj
        << /Type /XRef /Size 7 /W [1 4 2] /Root 2 0 R /Length \(rows.count) >>
        stream

        """.utf8))
        out.append(rows)
        out.append(Data("\nendstream\nendobj\nstartxref\n\(start)\n%%EOF\n".utf8))
        return Packed(data: out, extents: extents)
    }
}
