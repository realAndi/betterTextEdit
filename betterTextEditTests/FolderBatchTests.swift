import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Working a folder of documents with nobody watching.
///
/// The thing that makes a batch worth testing is precisely that nobody is
/// looking at it. Every other feature in this engine is checked by a person the
/// moment it runs — a header goes on and the page shows it — and this one is
/// checked by nobody until forty files have already been written. So the three
/// questions here are the ones that only matter when unattended: does each
/// operation actually do to a file what its menu item does, does anything ever
/// land on top of something that was already there, and does one bad file take
/// the folder down with it.
///
/// Nothing here asks Vision anything or draws a page. Both of those are handed
/// in as functions — which is the whole reason the runner takes them that way —
/// so what is exercised is every line between the folder and the writers, on
/// values a test can state.
@Suite("Folder Batch")
struct FolderBatchTests {
    // MARK: - Fixtures

    /// A page with a grey rectangle on it and not one character anywhere — a
    /// scan, as far as anything reading it can tell.
    private static func scan(pages count: Int = 1) -> Data {
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [\((0 ..< count).map { "\(3 + $0 * 2) 0 R" }.joined(separator: " "))] /Count \(count) >>",
        ]
        for index in 0 ..< count {
            objects.append("""
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents \(4 + index * 2) 0 R >>
            """)
            objects.append(HandBuiltPDF.stream("", "0.85 g 36 36 540 720 re f"))
        }
        return HandBuiltPDF(objects: objects).data()
    }

    /// A page somebody typed: a heading over a paragraph, so an extraction has
    /// an outline to find and a recognizer has nothing to do.
    private static func printed() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 18 Tf
            72 700 Td
            (Quarterly Report) Tj
            ET
            BT
            /F1 10 Tf
            14 TL
            72 660 Td
            (The committee reviewed the operating results for the quarter) Tj
            T*
            (and found them consistent with the guidance issued in March.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        ]).data()
    }

    /// The same page with a square annotation standing over it, which is what a
    /// flatten has to find and take off.
    private static func annotated() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [6 0 R] >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (Please complete the form below.) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            """
            << /Type /Annot /Subtype /Square /Rect [72 600 272 660] /F 4 /AP << /N 7 0 R >> >>
            """,
            HandBuiltPDF.stream(
                "/Type /XObject /Subtype /Form /FormType 1 /BBox [0 0 200 60] /Resources << >>",
                "1 0 0 RG 2 w 1 1 198 58 re S"
            ),
        ]).data()
    }

    /// Words for a recognizer to have found, placed where the grey rectangle is.
    private static let recognized = [
        PDFRecognizedLine(
            text: "Invoice number 4417",
            box: CGRect(x: 72, y: 700, width: 240, height: 14),
            confidence: 0.95
        ),
        PDFRecognizedLine(
            text: "Payable on receipt",
            box: CGRect(x: 72, y: 660, width: 200, height: 12),
            confidence: 0.9
        ),
    ]

    /// A recognizer that answers with the same two lines for every page it is
    /// shown, and records which pages it was shown.
    private final class Reader {
        private(set) var asked: [Int] = []

        var recognizing: PDFBatchRunner.Recognizing {
            { [self] _, pages in
                asked.append(contentsOf: pages)
                return Dictionary(
                    uniqueKeysWithValues: pages.map { ($0, FolderBatchTests.recognized) }
                )
            }
        }
    }

    /// A renderer that hands back a stated number of bytes per page rather than
    /// a picture. What the pictures *are* is PDFKit's business; what this suite
    /// is holding the runner to is that there is one per page and that each
    /// lands under the right name.
    private static let rendering: PDFBatchRunner.Rendering = { _, index in
        Data("page \(index)".utf8)
    }

    // MARK: - A folder to work in

    /// A directory of its own per test, thrown away afterwards.
    private static func folder(
        _ files: [String: Data], subfolder: [String: Data] = [:]
    ) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bte-batch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: root.appendingPathComponent(name))
        }
        if !subfolder.isEmpty {
            let inner = root.appendingPathComponent("inside", isDirectory: true)
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            for (name, data) in subfolder {
                try data.write(to: inner.appendingPathComponent(name))
            }
        }
        return root
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    // MARK: - One document at a time

    @Test("Making a scan searchable writes a copy with an invisible layer in it")
    func searchable() throws {
        let file = try PDFFile(data: Self.scan())
        let reader = Reader()

        let products = try PDFBatchRunner.products(
            .makeSearchable(recognize: reader.recognizing), in: file, named: "Invoice"
        )

        #expect(reader.asked == [0])
        #expect(products.count == 1)
        let product = try #require(products.first)
        #expect(product.name == "Invoice (searchable)")
        #expect(product.pathExtension == "pdf")

        // The layer is real text as far as a reader is concerned, which is the
        // whole point of writing one.
        let reopened = try #require(PDFDocument(data: product.bytes))
        #expect(reopened.pageCount == 1)
        #expect(reopened.page(at: 0)?.string?.contains("Invoice number 4417") == true)
    }

    @Test("A document that already reads has nothing recognised into it")
    func searchableSkipsText() throws {
        let file = try PDFFile(data: Self.printed())
        let reader = Reader()

        let products = try PDFBatchRunner.products(
            .makeSearchable(recognize: reader.recognizing), in: file, named: "Report"
        )

        #expect(products.isEmpty)
        // Not merely dropped afterwards: the recognizer was never asked, which
        // is the difference between a skip and a second of work per page.
        #expect(reader.asked.isEmpty)
    }

    @Test("A preset stamps every document it is run over")
    func decorate() throws {
        let file = try PDFFile(data: Self.printed())
        var decoration = PDFDecorationWriter.Decoration()
        decoration.header.right = "Page <<page>> of <<pages>>"
        decoration.font = try #require(
            PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
                ?? PDFFontEmbedder.availableFonts().first
        )

        let products = try PDFBatchRunner.products(
            .decorate(PDFDecorationPreset(name: "Running head", decoration: decoration)),
            in: file, named: "Report"
        )

        let product = try #require(products.first)
        #expect(products.count == 1)
        #expect(product.name == "Report (stamped)")
        #expect(product.pathExtension == "pdf")

        let stamped = try PDFFile(data: product.bytes)
        #expect(PDFDecorationWriter.isDecorated(stamped))
        #expect(PDFDecorationWriter.decoratedPages(in: stamped) == [0])
    }

    @Test("A preset scoped past the end of a document leaves it alone")
    func decorateOutOfRange() throws {
        let file = try PDFFile(data: Self.printed())
        var decoration = PDFDecorationWriter.Decoration()
        decoration.footer.centred = "Draft"
        decoration.font = PDFFontEmbedder.availableFonts().first

        let products = try PDFBatchRunner.products(
            .decorate(PDFDecorationPreset(
                name: "Later pages", decoration: decoration, pages: .range(5, 8)
            )),
            in: file, named: "Report"
        )

        #expect(products.isEmpty)
    }

    @Test("Extracting text writes the document's outline beside it")
    func extractText() throws {
        let file = try PDFFile(data: Self.printed())

        let markdown = try #require(
            try PDFBatchRunner.products(.extractText(.markdown), in: file, named: "Report").first
        )
        #expect(markdown.name == "Report")
        #expect(markdown.pathExtension == "md")
        let text = String(decoding: markdown.bytes, as: UTF8.self)
        #expect(text.contains("# Quarterly Report"))

        let plain = try #require(
            try PDFBatchRunner.products(.extractText(.plain), in: file, named: "Report").first
        )
        #expect(plain.pathExtension == "txt")
        // The same reading, spelled without the markup — so the heading is
        // there and the hash is not.
        let said = String(decoding: plain.bytes, as: UTF8.self)
        #expect(said.contains("Quarterly Report"))
        #expect(!said.contains("#"))
    }

    @Test("A document with nothing to read produces no text file")
    func extractTextFromScan() throws {
        let file = try PDFFile(data: Self.scan())
        #expect(try PDFBatchRunner.products(.extractText(.markdown), in: file, named: "Scan").isEmpty)
    }

    @Test("Flattening draws the annotation in and takes it off")
    func flatten() throws {
        let file = try PDFFile(data: Self.annotated())

        let product = try #require(
            try PDFBatchRunner.products(.flatten([.annotations, .fields]), in: file, named: "Form")
                .first
        )
        #expect(product.name == "Form (flattened)")

        let flattened = try PDFFile(data: product.bytes)
        let page = try #require(flattened.pageReference(at: 0))
        #expect(PDFAnnotationWriter.annotations(ofPage: page, in: flattened).isEmpty)
        #expect(!PDFFlattener.has([.annotations, .fields], in: flattened))
    }

    @Test("A document with nothing on it to flatten is left alone")
    func flattenNothing() throws {
        let file = try PDFFile(data: Self.printed())
        #expect(try PDFBatchRunner.products(.flatten(.annotations), in: file, named: "Report").isEmpty)
    }

    @Test("Exporting pages names one picture per page, padded to sort")
    func images() throws {
        let file = try PDFFile(data: Self.scan(pages: 12))

        let products = try PDFBatchRunner.products(
            .exportPagesAsImages(render: Self.rendering), in: file, named: "Scan"
        )

        #expect(products.count == 12)
        #expect(products.first?.name == "Scan page 01")
        #expect(products.last?.name == "Scan page 12")
        #expect(products.allSatisfy { $0.pathExtension == "png" })
        #expect(String(decoding: products[3].bytes, as: UTF8.self) == "page 3")
    }

    @Test("A page that will not draw is absent rather than fatal")
    func imagesPartial() throws {
        let file = try PDFFile(data: Self.scan(pages: 3))
        let render: PDFBatchRunner.Rendering = { _, index in
            index == 1 ? nil : Data("drawn".utf8)
        }

        let products = try PDFBatchRunner.products(
            .exportPagesAsImages(render: render), in: file, named: "Scan"
        )

        #expect(products.map(\.name) == ["Scan page 1", "Scan page 3"])
    }

    /// Only the opening is exercised here, never the drawing: what a page looks
    /// like is PDFKit's business, and a bundle that runs without a window
    /// server is no place to ask. What is being held to is the cache in front
    /// of it, which is a question about files rather than about pictures.
    @Test("A rasterizer holds on to the file its cache is keyed on")
    func rasterizerKeepsWhatItKeyedOn() throws {
        let rasterizer = PDFBatchRasterizer()

        weak var released: PDFFile?
        do {
            let file = try PDFFile(data: Self.scan(pages: 1))
            released = file
            #expect(rasterizer.document(of: file)?.pageCount == 1)
        }

        // A run opens one file per document and lets it go at the end of the
        // turn, so an identity kept without the object behind it names an
        // address the next document is free to be allocated at — and every
        // page after that would be drawn from the document before it.
        #expect(released != nil, "the cache let go of the file it is keyed on")

        let next = try PDFFile(data: Self.scan(pages: 3))
        #expect(rasterizer.document(of: next)?.pageCount == 3)
    }

    // MARK: - Naming, and never overwriting

    @Test("A name already taken is answered with the next one free")
    func unique() throws {
        let root = try Self.folder(["Report (flattened).pdf": Data("x".utf8)])
        defer { try? FileManager.default.removeItem(at: root) }

        let first = PDFBatchRunner.unique(named: "Report (flattened)", extension: "pdf", in: root)
        #expect(first.lastPathComponent == "Report (flattened) 2.pdf")

        try Data("x".utf8).write(to: first)
        #expect(
            PDFBatchRunner.unique(named: "Report (flattened)", extension: "pdf", in: root)
                .lastPathComponent == "Report (flattened) 3.pdf"
        )

        // A name nothing has claimed comes back unadorned, so the ordinary case
        // is not "Report 2" on an empty folder.
        #expect(
            PDFBatchRunner.unique(named: "Report", extension: "md", in: root)
                .lastPathComponent == "Report.md"
        )
    }

    @Test("A second run over the same folder replaces nothing")
    func noClobber() throws {
        let root = try Self.folder(["Form.pdf": Self.annotated()])
        defer { try? FileManager.default.removeItem(at: root) }

        let original = try Data(contentsOf: root.appendingPathComponent("Form.pdf"))
        let operation = PDFBatchRunner.Operation.flatten(.annotations)

        let first = PDFBatchRunner.run(operation, over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false))
        #expect(first.written.map(\.lastPathComponent) == ["Form (flattened).pdf"])

        let second = PDFBatchRunner.run(operation, over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false))
        #expect(second.written.map(\.lastPathComponent) == ["Form (flattened) 2.pdf"])

        // The original is byte for byte what it was, and so is the first
        // output: a batch adds files and touches none.
        #expect(try Data(contentsOf: root.appendingPathComponent("Form.pdf")) == original)
        #expect(Self.names(in: root) == [
            "Form (flattened) 2.pdf", "Form (flattened).pdf", "Form.pdf",
        ])
    }

    @Test("A run passes over the copies an earlier run of it made")
    func skipsOwnOutput() throws {
        let root = try Self.folder([
            "Scan.pdf": Self.scan(),
            "Scan (searchable).pdf": Self.scan(),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = Reader()
        let report = PDFBatchRunner.run(
            .makeSearchable(recognize: reader.recognizing),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false)
        )

        // Both were reached; only the one that is not this operation's own
        // output was worked, so the folder cannot grow a "(searchable)
        // (searchable)" on every run.
        #expect(report.outcomes.count == 2)
        #expect(report.written.map(\.lastPathComponent) == ["Scan (searchable) 2.pdf"])
    }

    @Test("A numbered copy an earlier run made is still that run's own output")
    func skipsNumberedOwnOutput() throws {
        let root = try Self.folder([
            "Scan.pdf": Self.scan(),
            "Scan (searchable).pdf": Self.scan(),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = Reader()
        let operation = PDFBatchRunner.Operation.makeSearchable(recognize: reader.recognizing)

        // The first run's output has to dodge a name already taken, so it lands
        // as "Scan (searchable) 2.pdf" — numbered after the suffix rather than
        // before it, which is the name the next run has to recognise.
        let first = PDFBatchRunner.run(operation, over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false))
        #expect(first.written.map(\.lastPathComponent) == ["Scan (searchable) 2.pdf"])
        #expect(PDFBatchRunner.isOwnOutput(
            root.appendingPathComponent("Scan (searchable) 2.pdf"), of: operation
        ))
        // A number is only a collision when the suffix is in front of it: a
        // document somebody named "Scan 2" is a document, not an output.
        #expect(!PDFBatchRunner.isOwnOutput(
            root.appendingPathComponent("Scan 2.pdf"), of: operation
        ))

        _ = PDFBatchRunner.run(operation, over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false))
        #expect(!Self.names(in: root).contains { $0.contains("(searchable) 2 (searchable)") },
                "the folder held \(Self.names(in: root))")
    }

    // MARK: - Which files are in scope

    @Test("The folder is read flat unless the folders inside it are asked for")
    func listing() throws {
        let root = try Self.folder(
            ["b.pdf": Self.printed(), "a.pdf": Self.printed(), "notes.txt": Data("x".utf8)],
            subfolder: ["c.pdf": Self.printed()]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let flat = PDFBatchRunner.pdfs(in: root, includingSubfolders: false)
        #expect(flat.map(\.lastPathComponent) == ["a.pdf", "b.pdf"])

        let deep = PDFBatchRunner.pdfs(in: root, includingSubfolders: true)
        #expect(deep.map(\.lastPathComponent) == ["a.pdf", "b.pdf", "c.pdf"])
    }

    // MARK: - When one of them goes wrong

    @Test("One unreadable file costs that file and nothing else")
    func failureIsCollected() throws {
        let root = try Self.folder([
            "good.pdf": Self.annotated(),
            "broken.pdf": Data("this was never a PDF".utf8),
            "later.pdf": Self.annotated(),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let report = PDFBatchRunner.run(
            .flatten(.annotations),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false)
        )

        #expect(report.outcomes.count == 3)
        #expect(report.failures.count == 1)
        #expect(report.failures.first?.source.lastPathComponent == "broken.pdf")
        #expect(report.failures.first?.message?.isEmpty == false)
        // The file after the bad one was still worked, which is the whole claim.
        #expect(report.written.map(\.lastPathComponent).sorted() == [
            "good (flattened).pdf", "later (flattened).pdf",
        ])
        #expect(!report.wasCancelled)
    }

    @Test("A document with nothing to do is a skip rather than a failure")
    func skipIsNotFailure() throws {
        let root = try Self.folder(["plain.pdf": Self.printed()])
        defer { try? FileManager.default.removeItem(at: root) }

        let report = PDFBatchRunner.run(
            .flatten(.annotations),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false)
        )

        #expect(report.failures.isEmpty)
        #expect(report.skipped.count == 1)
        #expect(report.written.isEmpty)
        #expect(Self.names(in: root) == ["plain.pdf"])
    }

    @Test("Stopping takes effect between documents and reports what was reached")
    func cancellation() throws {
        let root = try Self.folder([
            "a.pdf": Self.annotated(),
            "b.pdf": Self.annotated(),
            "c.pdf": Self.annotated(),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let stop = PDFBatchStop()
        var reached = 0
        let report = PDFBatchRunner.run(
            .flatten(.annotations),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false),
            progress: { _, _ in
                reached += 1
                // Raised while the first document is being worked, so the stop
                // is read before the second is started and after the first is
                // finished.
                if reached == 1 { stop.raise() }
            },
            isCancelled: { stop.isRaised }
        )

        #expect(report.wasCancelled)
        #expect(report.outcomes.count == 1)
        // What was written before Stop stays written — a run that unwound
        // itself would be one that could not be stopped safely halfway.
        #expect(report.written.map(\.lastPathComponent) == ["a (flattened).pdf"])
        #expect(Self.names(in: root).contains("a (flattened).pdf"))
        #expect(!Self.names(in: root).contains("b (flattened).pdf"))
    }

    @Test("A stop raised before anything starts writes nothing at all")
    func cancelledBeforeStarting() throws {
        let root = try Self.folder(["a.pdf": Self.annotated()])
        defer { try? FileManager.default.removeItem(at: root) }

        let stop = PDFBatchStop()
        stop.raise()
        let report = PDFBatchRunner.run(
            .flatten(.annotations),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false),
            isCancelled: { stop.isRaised }
        )

        #expect(report.wasCancelled)
        #expect(report.outcomes.isEmpty)
        #expect(Self.names(in: root) == ["a.pdf"])
    }

    // MARK: - Presets

    @Test("A preset survives being written down and read back")
    func presetRoundTrip() throws {
        var decoration = PDFDecorationWriter.Decoration()
        decoration.header.left = "Confidential"
        decoration.footer.right = "<<page>> of <<pages>>"
        decoration.size = 11
        decoration.margin = 42
        decoration.color = PDFColor(red: 0.2, green: 0.4, blue: 0.6)
        decoration.font = PDFFontEmbedder.availableFonts().first
        decoration.watermark = PDFDecorationWriter.Watermark(
            content: .text("DRAFT"), angle: 30, opacity: 0.25, size: 72
        )

        // A whole second, because the dates go out as ISO 8601 and that spells
        // no fraction of one. A preset stamped at half past the second would
        // come back a different value, and the round trip is the claim.
        let preset = PDFDecorationPreset(
            name: "House style", decoration: decoration, pages: .range(2, 6),
            created: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let data = try #require(PDFDecorationPresets.encoded([preset]))

        #expect(PDFDecorationPresets.decoded(data) == [preset])
    }

    @Test("A picture watermark is kept in the preset rather than pointed at")
    func presetCarriesItsPicture() throws {
        var decoration = PDFDecorationWriter.Decoration()
        decoration.watermark = PDFDecorationWriter.Watermark(
            content: .image(Data([0x89, 0x50, 0x4E, 0x47]))
        )

        let preset = PDFDecorationPreset(name: "Stamp", decoration: decoration)
        let data = try #require(PDFDecorationPresets.encoded([preset]))
        let read = try #require(PDFDecorationPresets.decoded(data).first)

        guard case let .image(bytes)? = read.decoration.watermark?.content else {
            Issue.record("the picture did not come back as a picture")
            return
        }
        #expect(bytes == Data([0x89, 0x50, 0x4E, 0x47]))
    }

    @Test("Saving under a name already used replaces that preset")
    func presetsReplaceByName() {
        var first = PDFDecorationWriter.Decoration()
        first.header.left = "One"
        var second = PDFDecorationWriter.Decoration()
        second.header.left = "Two"
        var other = PDFDecorationWriter.Decoration()
        other.header.left = "Elsewhere"

        let kept = PDFDecorationPresets.merging(
            PDFDecorationPreset(name: "House", decoration: second),
            into: [
                PDFDecorationPreset(name: "House", decoration: first),
                PDFDecorationPreset(name: "Other", decoration: other),
            ]
        )

        #expect(kept.count == 2)
        // Newest first, and one row per name — a menu with two "House" in it
        // is a choice nobody can make.
        #expect(kept.first?.decoration.header.left == "Two")
        #expect(kept.last?.name == "Other")
    }

    @Test("A page range past the end of a document names no pages")
    func rangePastTheEnd() {
        #expect(PDFDecorationWriter.Pages.range(5, 8).indices(of: 1).isEmpty)
        #expect(PDFDecorationWriter.Pages.range(2, 3).indices(of: 5) == [1, 2])
        #expect(PDFDecorationWriter.Pages.range(3, 9).indices(of: 4) == [2, 3])
    }

    // MARK: - A whole run, end to end

    @Test("A folder of scans comes out searchable, one file each")
    func wholeFolder() throws {
        let root = try Self.folder([
            "one.pdf": Self.scan(pages: 2),
            "two.pdf": Self.scan(),
            "typed.pdf": Self.printed(),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = Reader()
        var seen: [String] = []
        let report = PDFBatchRunner.run(
            .makeSearchable(recognize: reader.recognizing),
            over: PDFBatchRunner.pdfs(in: root, includingSubfolders: false),
            progress: { _, url in seen.append(url.lastPathComponent) }
        )

        #expect(seen == ["one.pdf", "two.pdf", "typed.pdf"])
        #expect(report.outcomes.count == 3)
        #expect(report.failures.isEmpty)
        #expect(report.skipped.count == 1)
        #expect(report.written.map(\.lastPathComponent) == [
            "one (searchable).pdf", "two (searchable).pdf",
        ])
        // Every page of the two-page scan was offered, and the typed one never
        // reached the recognizer.
        #expect(reader.asked == [0, 1, 0])
    }
}
