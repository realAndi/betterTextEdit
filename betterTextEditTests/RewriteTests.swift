import Foundation
import PDFKit
import Testing

/// Writing a PDF out whole rather than appending to it.
///
/// A rewrite is the most destructive thing this engine does. Every other writer
/// leaves the original bytes exactly where they were, so a mistake shows up as
/// an edit that did not take; this one keeps only what it could reach, and a
/// mistake shows up as a document that has quietly lost a font, an outline, or
/// a page's second content stream. Nothing about the result announces that: the
/// file opens, the words are there, and what went missing went missing
/// silently.
///
/// So the tests are built around what has to *survive* rather than around what
/// the rewriter does. Every reference in the new file has to find an object.
/// Every object number between one and the last has to exist. Every stream's
/// bytes have to be the bytes that went in, to the byte, whatever is inside
/// them. And the whole thing has to be a fixed point — rewriting a rewrite has
/// to change nothing at all, which is the one property that catches an ordering
/// that depends on how a dictionary happened to hash.
///
/// Over that sits the claim the feature is actually for, checked against the
/// only other thing that measures it: what `PDFSpaceAudit` calls reclaimable is
/// what a rewrite hands back.
@Suite("Rewrite")
struct RewriteTests {
    // MARK: - Fixtures

    /// The bodies a hand-built document is assembled from.
    private enum Sample {
        static let catalog = "<< /Type /Catalog /Pages 2 0 R >>"
        static let pages = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"

        static func page(contents: String) -> String {
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents \(contents) >>
            """
        }

        static let marker = "Rewritten."
        static let content = HandBuiltPDF.stream("", """
        BT
        /F1 12 Tf
        72 700 Td
        (\(marker)) Tj
        ET
        """)
        static let font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"

        /// The shape a decoration this app retired leaves behind: a second
        /// content stream, still in the file, drawn by nothing.
        static let retired = "RETIRED-DECORATION"
        static let decoration = HandBuiltPDF.stream("", "% \(retired)\nq 0.9 g 0 0 100 100 re f Q")

        /// A document that never named the decoration at all.
        static let orphaned = [catalog, pages, page(contents: "4 0 R"), content, font, decoration]
        /// One that does, so an edit has something to stop naming.
        static let decorated = [catalog, pages, page(contents: "[4 0 R 6 0 R]"), content, font, decoration]
    }

    /// The page as an edit rewrites it: the same page, no longer drawing the
    /// decoration.
    private static let retyped = PDFValue.dictionary([
        "Type": .name("Page"),
        "Parent": .reference(number: 2, generation: 0),
        "MediaBox": .array([.integer(0), .integer(0), .integer(612), .integer(792)]),
        "Resources": .dictionary(["Font": .dictionary(["F1": .reference(number: 5, generation: 0)])]),
        "Contents": .reference(number: 4, generation: 0),
    ])

    /// A file of two revisions, the second having retired the decoration —
    /// written by the engine's own incremental writer, so the waste is the
    /// shape a real edit leaves rather than one arranged to be measured.
    private static func edited() throws -> (before: Data, after: Data) {
        let before = HandBuiltPDF(objects: Sample.decorated).data()
        var writer = PDFIncrementalWriter(file: try PDFFile(data: before))
        writer.set(3, to: retyped)
        return (before, try writer.build())
    }

    // MARK: - Reading a rewritten file back

    /// Every reference in a file, as the number and generation each one names.
    ///
    /// Out of the trailer and out of every object the table lists, so that
    /// nothing a reader could follow goes unchecked.
    private static func references(in file: PDFFile) -> [(number: Int, generation: Int)] {
        var out: [(number: Int, generation: Int)] = []

        func walk(_ value: PDFValue, depth: Int) {
            guard depth < 96 else { return }
            switch value {
            case let .reference(number, generation):
                out.append((number, generation))
            case let .array(items):
                for item in items { walk(item, depth: depth + 1) }
            case let .dictionary(entries):
                for entry in entries.values { walk(entry, depth: depth + 1) }
            case let .stream(stream):
                for entry in stream.dictionary.values { walk(entry, depth: depth + 1) }
            default:
                break
            }
        }

        walk(.dictionary(file.trailer), depth: 0)
        for number in numbers(of: file) { walk(file.object(number), depth: 0) }
        return out
    }

    /// The raw bytes of every stream in a file, still filtered.
    private static func streams(in file: PDFFile) -> [Data] {
        numbers(of: file).compactMap { file.object($0).streamValue?.raw }
    }

    private static func numbers(of file: PDFFile) -> [Int] {
        file.maximumObjectNumber >= 1 ? Array(1 ... file.maximumObjectNumber) : []
    }

    // MARK: - What is reached, and what is not

    @Test("An object nothing names is not copied across")
    func unreachableFallsAway() throws {
        let before = HandBuiltPDF(objects: Sample.orphaned).data()
        #expect(before.range(of: Data(Sample.retired.utf8)) != nil, "the fixture holds no orphan")

        let after = try PDFDocumentRewriter.rewrite(try PDFFile(data: before))
        #expect(after.range(of: Data(Sample.retired.utf8)) == nil)
        #expect(after.count < before.count)

        // Five objects rather than six, and the page still draws what it drew.
        let file = try PDFFile(data: after)
        #expect(file.maximumObjectNumber == 5)
        #expect(file.trailer["Size"]?.intValue == 6)
        #expect(file.pageCount == 1)
        #expect(after.range(of: Data(Sample.marker.utf8)) != nil)
    }

    /// A document whose second object is the orphan, so that dropping it moves
    /// every number after it.
    private static func sparse() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 3 0 R >>",
            Sample.decoration,
            "<< /Type /Pages /Kids [4 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 3 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>
            """,
            Sample.content,
            Sample.font,
        ]).data()
    }

    @Test("Numbering closes up behind what was dropped, and every reference follows it")
    func renumberingIsDense() throws {
        let file = try PDFFile(data: try PDFDocumentRewriter.rewrite(try PDFFile(data: Self.sparse())))
        #expect(file.maximumObjectNumber == 5)

        // The walk numbers what it meets, so the catalog is one and the rest
        // follow the order a reader would reach them in.
        #expect(file.object(1).dictionaryValue?["Type"]?.nameValue == "Catalog")
        #expect(file.object(1).dictionaryValue?["Pages"] == .reference(number: 2, generation: 0))
        #expect(file.object(2).dictionaryValue?["Kids"] == .array([.reference(number: 3, generation: 0)]))

        let page = try #require(file.object(3).dictionaryValue)
        #expect(page["Type"]?.nameValue == "Page")
        #expect(page["Contents"] == .reference(number: 4, generation: 0))
        #expect(page["Parent"] == .reference(number: 2, generation: 0))
        #expect(file.resolve(page["Resources"] ?? .null).dictionaryValue?["Font"]
            == .dictionary(["F1": .reference(number: 5, generation: 0)]))

        #expect(file.object(4).streamValue != nil)
        #expect(file.object(5).dictionaryValue?["Type"]?.nameValue == "Font")
    }

    @Test("A reference to an object the file doesn’t have becomes null")
    func danglingReferencesBecomeNull() throws {
        let before = HandBuiltPDF(objects: [
            Sample.catalog,
            Sample.pages,
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Contents 4 0 R /Missing 99 0 R >>
            """,
            Sample.content,
        ]).data()

        let file = try PDFFile(data: try PDFDocumentRewriter.rewrite(try PDFFile(data: before)))
        let page = try #require(file.resolve(try #require(file.pageReference(at: 0))).dictionaryValue)

        // Written out as the null the spec says it already meant, rather than
        // carried across as a reference to nothing or invented an object for.
        #expect(page["Missing"] == .null)
        #expect(file.maximumObjectNumber == 4)
    }

    // MARK: - What a stream is made of

    /// A page whose content stream holds everything a writer might be tempted
    /// to touch: a NUL, a lone carriage return, the word `endstream` sitting in
    /// the middle of the data, and three tokens that read as an object
    /// reference but are three operands.
    private static let hostile = "% \u{0} endstream 12 0 R\r\n"
        + "BT /F1 12 Tf 72 700 Td (\(Sample.marker)) Tj ET\r"

    private static func awkward() -> Data {
        HandBuiltPDF(objects: [
            Sample.catalog,
            Sample.pages,
            Sample.page(contents: "4 0 R"),
            HandBuiltPDF.stream("", hostile),
            Sample.font,
        ]).data()
    }

    @Test("A stream’s bytes are copied exactly, whatever is in them")
    func streamBytesSurvive() throws {
        let source = try PDFFile(data: Self.awkward())
        #expect(source.object(4).streamValue?.raw == Data(Self.hostile.utf8),
                "the fixture's own stream did not read back")

        let file = try PDFFile(data: try PDFDocumentRewriter.rewrite(source))
        #expect(Self.streams(in: file) == [Data(Self.hostile.utf8)])
        // The `12 0 R` in the data is data. Nothing dragged an object in after
        // it, and nothing renumbered it.
        #expect(file.maximumObjectNumber == 5)
    }

    @Test("Nothing re-encodes a stream", arguments: Corpus.files)
    func streamsAreNotReencoded(_ subject: CorpusFile) throws {
        let source = try PDFFile(data: subject.data)
        guard !source.isEncrypted else { return }

        let before = Set(Self.streams(in: source))
        let after = Self.streams(in: try PDFFile(data: try PDFDocumentRewriter.rewrite(source)))
        #expect(!after.isEmpty, "\(subject.name): a document of no streams at all")
        for stream in after {
            #expect(before.contains(stream), "\(subject.name): a stream came out different bytes")
        }
    }

    /// A stream that kept its length in an object of its own, which is legal,
    /// common in files written in a single pass, and the one thing about a
    /// stream a rewrite has to change.
    private static func indirectLength() -> Data {
        let body = "BT /F1 12 Tf 72 700 Td (\(Sample.marker)) Tj ET"
        return HandBuiltPDF(objects: [
            Sample.catalog,
            Sample.pages,
            Sample.page(contents: "4 0 R"),
            "<< /Length 6 0 R >>\nstream\n\(body)\nendstream",
            Sample.font,
            "\(body.utf8.count)",
        ]).data()
    }

    @Test("A stream that kept its length elsewhere states it itself")
    func indirectLengthIsResolved() throws {
        let source = try PDFFile(data: Self.indirectLength())
        #expect(source.object(4).streamValue?.dictionary["Length"] == .reference(number: 6, generation: 0),
                "the fixture's length is not indirect")

        let file = try PDFFile(data: try PDFDocumentRewriter.rewrite(source))
        // Five objects: the sixth held nothing but a number the stream now
        // carries, so nothing refers to it and nothing reached it.
        #expect(file.maximumObjectNumber == 5)

        let stream = try #require(Self.numbers(of: file).compactMap { file.object($0).streamValue }.first)
        #expect(stream.dictionary["Length"] == .integer(stream.raw.count))
        #expect(String(decoding: stream.raw, as: UTF8.self).contains(Sample.marker))
    }

    // MARK: - Objects that live inside other objects

    /// A PDF 1.5 file whose catalog, page tree and page are packed into an
    /// object stream and indexed by a cross-reference stream.
    ///
    /// Written by hand because nothing this engine produces has this shape:
    /// every writer here writes objects the plain way. Streams cannot be
    /// packed — an object stream holds no stream — so the page's content stays
    /// outside the container, which is what makes the file worth rewriting
    /// rather than merely parsing.
    private static func packed() -> Data {
        var out = Data("%PDF-1.5\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        let inside = [
            (number: 2, body: "<< /Type /Catalog /Pages 3 0 R >>"),
            (number: 3, body: "<< /Type /Pages /Kids [4 0 R] /Count 1 >>"),
            (number: 4, body: "<< /Type /Page /Parent 3 0 R /MediaBox [0 0 612 792] /Contents 5 0 R >>"),
        ]

        var payload = ""
        var pairs: [String] = []
        for object in inside {
            pairs.append("\(object.number) \(payload.utf8.count)")
            payload += object.body + "\n"
        }
        let header = pairs.joined(separator: " ") + "\n"
        let body = header + payload

        var offsets: [Int: Int] = [:]
        func object(_ number: Int, _ text: String) {
            offsets[number] = out.count
            out.append(Data("\(number) 0 obj\n\(text)\nendobj\n".utf8))
        }

        object(1, """
        << /Type /ObjStm /N \(inside.count) /First \(header.utf8.count) /Length \(body.utf8.count) >>
        stream
        \(body)
        endstream
        """)
        object(5, HandBuiltPDF.stream("", "BT /F1 12 Tf 72 700 Td (\(Sample.marker)) Tj ET"))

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
        return out
    }

    @Test("Objects packed into a container come out as objects of their own")
    func objectStreamsAreFlattened() throws {
        let source = try PDFFile(data: Self.packed())
        #expect(source.usesCrossReferenceStreams, "the fixture is not indexed by a stream")
        #expect(source.pageCount == 1, "the fixture's page is not reachable")

        let after = try PDFDocumentRewriter.rewrite(source)
        let file = try PDFFile(data: after)

        #expect(!file.usesCrossReferenceStreams)
        #expect(file.pageCount == 1)
        #expect(file.catalog["Type"]?.nameValue == "Catalog")

        // Four objects: the three that were inside the container, and the
        // content stream that was never in it. The container itself is named by
        // the cross-reference stream and by nothing else, and neither of them
        // survives a walk that starts at the trailer.
        #expect(file.maximumObjectNumber == 4)
        #expect(after.range(of: Data("ObjStm".utf8)) == nil)
        #expect(after.range(of: Data("/XRef".utf8)) == nil)
        #expect(after.range(of: Data(Sample.marker.utf8)) != nil)
    }

    // MARK: - What is refused

    /// A good file with `/Encrypt` spliced into its trailer.
    ///
    /// The trailer sits after the cross-reference table, so lengthening it
    /// moves no offset the table records and the file stays as readable as it
    /// was — which is the point. An encrypted file is one this engine can open
    /// and must not rewrite.
    private static func encrypted() -> Data {
        var out = HandBuiltPDF(objects: Sample.orphaned).data()
        guard let range = out.range(of: Data("/Root 1 0 R".utf8), options: .backwards) else { return out }
        out.replaceSubrange(range, with: Data("/Root 1 0 R /Encrypt 5 0 R".utf8))
        return out
    }

    @Test("An encrypted file is refused rather than quietly ruined")
    func encryptedIsRefused() throws {
        let source = try PDFFile(data: Self.encrypted())
        #expect(source.isEncrypted, "the fixture is not encrypted")

        #expect(throws: PDFDocumentRewriter.RewriteError.self) {
            try PDFDocumentRewriter.rewrite(source)
        }
    }

    // MARK: - The file around the objects

    @Test("The header says what the file is, and that it is not text")
    func headerIsWritten() throws {
        let source = try PDFFile(data: HandBuiltPDF(objects: Sample.orphaned).data())
        let out = try PDFDocumentRewriter.rewrite(source)
        let bytes = [UInt8](out)

        let version = "%PDF-\(source.version)\n"
        #expect(out.starts(with: Data(version.utf8)))

        // A comment of four bytes above 127, on its own line: what tells a
        // transfer in text mode to leave the line endings alone.
        let start = version.utf8.count
        #expect(bytes.count > start + 5)
        #expect(bytes[start] == 0x25)
        #expect(bytes[(start + 1) ... (start + 4)].allSatisfy { $0 >= 0x80 })
        #expect(bytes[start + 5] == 0x0A)

        // And a classic table at the offset the file ends by naming, whatever
        // the source was indexed by.
        let table = try #require(try PDFFile(data: out).startXref)
        #expect(Array(bytes[table ..< table + 4]) == Array("xref".utf8))
        #expect(out.suffix(6) == Data("%%EOF\n".utf8))
    }

    // MARK: - The same file every time

    @Test("Rewriting a rewrite changes nothing", arguments: Corpus.files)
    func rewritingIsIdempotent(_ subject: CorpusFile) throws {
        let source = try PDFFile(data: subject.data)
        guard !source.isEncrypted else { return }

        let once = try PDFDocumentRewriter.rewrite(source)
        let twice = try PDFDocumentRewriter.rewrite(try PDFFile(data: once))
        #expect(once == twice, "\(subject.name): a second rewrite moved bytes")

        // And the same bytes from the same input, which is the other half of
        // determinism: an ordering taken from a dictionary's hashing would
        // differ between two runs over one file rather than between two rounds.
        let again = try PDFDocumentRewriter.rewrite(try PDFFile(data: subject.data))
        #expect(again == once, "\(subject.name): two rewrites of one file disagreed")
    }

    @Test("Determinism holds over the awkward structures too")
    func handBuiltRewritesAreStable() throws {
        for fixture in [
            HandBuiltPDF(objects: Sample.orphaned).data(),
            Self.sparse(), Self.awkward(), Self.indirectLength(), Self.packed(),
        ] {
            let once = try PDFDocumentRewriter.rewrite(try PDFFile(data: fixture))
            let twice = try PDFDocumentRewriter.rewrite(try PDFFile(data: once))
            #expect(once == twice)
        }
    }

    // MARK: - Everything else

    @Test("Every reference in a rewritten file finds an object", arguments: Corpus.files)
    func nothingDangles(_ subject: CorpusFile) throws {
        let source = try PDFFile(data: subject.data)
        guard !source.isEncrypted else { return }

        let file = try PDFFile(data: try PDFDocumentRewriter.rewrite(source))
        let count = file.maximumObjectNumber
        #expect(count >= 1, "\(subject.name): nothing was written")

        // Dense from one: an object number the table lists and the file does
        // not define is a hole the renumbering left.
        for number in Self.numbers(of: file) {
            #expect(!file.object(number).isNull, "\(subject.name): object \(number) is missing")
        }

        for reference in Self.references(in: file) {
            #expect(reference.generation == 0,
                    "\(subject.name): \(reference.number) \(reference.generation) R in a fresh file")
            #expect(reference.number >= 1 && reference.number <= count,
                    "\(subject.name): \(reference.number) 0 R names nothing")
        }

        // Read back through the table it wrote rather than by scanning for the
        // objects, which is what `isRepaired` being set would mean.
        #expect(!file.isRepaired, "\(subject.name): the table did not agree with the file")
        #expect(!file.usesCrossReferenceStreams, "\(subject.name): a classic table was asked for")
    }

    @Test("The document that comes out is the document that went in", arguments: Corpus.files)
    func pagesSurvive(_ subject: CorpusFile) throws {
        let source = try PDFFile(data: subject.data)
        guard !source.isEncrypted else { return }

        let out = try PDFDocumentRewriter.rewrite(source)
        #expect(try PDFFile(data: out).pageCount == source.pageCount, "\(subject.name): pages lost")
        #expect(PDFDocument(data: out)?.pageCount == source.pageCount,
                "\(subject.name): PDFKit would not reopen the rewrite")
    }

    // MARK: - What the audit promised

    @Test("What the audit calls reclaimable is what a rewrite hands back")
    func auditAndRewriteReconcile() throws {
        let (_, after) = try Self.edited()
        let audited = PDFSpaceAudit.audit(try PDFFile(data: after))
        #expect(audited.revisions == 2)
        #expect(audited.reclaimable > 0, "the fixture has nothing to reclaim")

        let compacted = try PDFDocumentRewriter.rewrite(try PDFFile(data: after))
        // At least what the audit promised: the superseded page and the retired
        // stream both go, and the second cross-reference section with them.
        #expect(after.count - compacted.count >= audited.reclaimable)

        // And what is left has nothing left to reclaim, which is the same claim
        // said from the other end.
        let report = PDFSpaceAudit.audit(try PDFFile(data: compacted))
        #expect(report.total == compacted.count)
        #expect(report.reclaimable == 0)
        #expect(report.bytes(of: .superseded) == 0)
        #expect(report.bytes(of: .unreferenced) == 0)
        #expect(report.revisions == 1)
        #expect(report.appended == 0)

        // What was worth keeping is still here: the page's own operators and
        // the font it sets them in.
        #expect(report.bytes(of: .content) > 0)
        #expect(report.bytes(of: .fonts) > 0)
        #expect(compacted.range(of: Data(Sample.marker.utf8)) != nil)
        #expect(compacted.range(of: Data(Sample.retired.utf8)) == nil)
    }
}
