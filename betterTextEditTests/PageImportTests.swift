import Foundation
import PDFKit
import Testing

/// Three pages that lean on each other in every way pages do: links by page,
/// by name and to the web, a form field with a box on two of them, a hidden
/// layer, and bookmarks.
private func entangled() -> Data {
    let stream = HandBuiltPDF.stream
    func page(_ number: Int, _ annotations: String) -> String {
        "<< /Type /Page /Parent 2 0 R /Contents \(number) 0 R /Annots [\(annotations)] /StructParents 3 >>"
    }
    return HandBuiltPDF(objects: [
        """
        << /Type /Catalog /Pages 2 0 R /Outlines 20 0 R /AcroForm << /Fields [17 0 R 19 0 R] /DA (/Helv 0 Tf 0 g) \
        /DR << /Font << /Helv 9 0 R >> >> >> /Names << /Dests << /Names [(third) << /D [5 0 R /XYZ 0 700 0] >>] >> >> \
        /OCProperties << /OCGs [24 0 R 25 0 R] /D << /OFF [25 0 R] >> >> /StructTreeRoot 26 0 R >>
        """,
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /MediaBox [0 0 300 400] /Resources << /Font << /F1 9 0 R >> /Properties << /Seen 24 0 R /Unseen 25 0 R >> >> >>",
        page(6, "10 0 R 11 0 R 12 0 R 13 0 R 15 0 R"),
        page(7, "14 0 R 16 0 R 18 0 R"),
        page(8, ""),
        stream("", "BT /F1 12 Tf 20 300 Td (Page one) Tj ET"),
        stream("", "BT /F1 12 Tf 20 300 Td (Page two) Tj ET /OC /Unseen BDC BT /F1 12 Tf 20 200 Td (Hidden) Tj ET EMC"),
        stream("", "BT /F1 12 Tf 20 300 Td (Page three) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 0 10 10] /Dest [4 0 R /Fit] >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 10 10 20] /A << /S /GoTo /D (third) >> >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 20 10 30] /A << /S /URI /URI (https://example.com) >> >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 30 10 40] /Dest /missing >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 0 10 10] /Dest [3 0 R /Fit] >>",
        "<< /Type /Annot /Subtype /Widget /Rect [100 100 200 120] /Parent 17 0 R /P 3 0 R >>",
        "<< /Type /Annot /Subtype /Widget /Rect [100 100 200 120] /Parent 17 0 R /P 4 0 R >>",
        "<< /FT /Tx /T (name) /V (Ada) /Kids [15 0 R 16 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Rect [100 50 200 70] /P 4 0 R /Parent 19 0 R >>",
        "<< /FT /Sig /T (signed) /V << /Type /Sig /Reason (old) >> /Kids [18 0 R] >>",
        "<< /Type /Outlines /First 21 0 R /Last 22 0 R /Count 2 >>",
        "<< /Title (One) /Parent 20 0 R /Next 22 0 R /Dest [3 0 R /Fit] >>",
        "<< /Title (Rest) /Parent 20 0 R /Prev 21 0 R /First 23 0 R /Last 23 0 R /Count 1 /Dest [4 0 R /Fit] >>",
        "<< /Title (Three) /Parent 22 0 R /A << /S /GoTo /D (third) >> >>",
        "<< /Type /OCG /Name (Seen) >>",
        "<< /Type /OCG /Name (Unseen) >>",
        "<< /Type /StructTreeRoot >>",
    ]).data()
}

private func words(_ data: Data) -> [String] {
    guard let file = try? PDFFile(data: data) else { return [] }
    return file.pageReferences.map { PDFTextReader.read(page: $0, in: file).runs.map(\.text).joined(separator: "|") }
}

@Suite("Moving pages between files")
struct PageImportTests {
    private func annotations(_ file: PDFFile, _ page: Int) -> [[String: PDFValue]] {
        let entries = file.resolve(file.resolve(file.pageReference(at: page)).dictionaryValue?["Annots"]).asArray
        return entries.compactMap { file.resolve($0).dictionaryValue }
    }

    private func outline(of data: Data) -> [String] {
        // Held on to for as long as it's being read: an outline doesn't keep
        // the document it belongs to.
        guard let document = PDFDocument(data: data) else { return [] }
        return withExtendedLifetime(document) { outline(document.outlineRoot, in: document) }
    }

    private func outline(_ item: PDFOutline?, in document: PDFDocument) -> [String] {
        (0 ..< (item?.numberOfChildren ?? 0)).flatMap { index -> [String] in
            guard let child = item?.child(at: index) else { return [] }
            let page = child.destination?.page.map { document.index(for: $0) }.map { "→\($0 + 1)" } ?? ""
            return [(child.label ?? "") + page] + outline(child, in: document).map { "  " + $0 }
        }
    }

    @Test("Pulling out one page brings nothing of the others")
    func extractsAlone() throws {
        let data = try PDFPageImporter.extract([0], from: PDFFile(data: entangled()))
        #expect(PageUnderTest.reopens(data, pages: 1))
        #expect(words(data) == ["Page one"])

        let file = try PDFFile(data: data)
        // Every stream left in the file, looked through for the other pages.
        for number in 1 ... file.maximumObjectNumber {
            guard let stream = file.object(number).streamValue, let content = file.decode(stream) else { continue }
            #expect(content.range(of: Data("Page t".utf8)) == nil, "object \(number) is from a page left behind")
            #expect(content.range(of: Data("Hidden".utf8)) == nil)
        }
        #expect(PDFDocument(data: data)?.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 300, height: 400))
    }

    @Test("Links between pages taken still work, and the rest are gone")
    func links() throws {
        let file = try PDFFile(data: PDFPageImporter.extract([0, 2], from: PDFFile(data: entangled())))
        let links = annotations(file, 0).filter { $0["Subtype"]?.nameValue == "Link" }
        #expect(links.count == 2, "the web link and the one to page three")
        let target = links.compactMap { $0["Dest"]?.asArray.first?.referenceValue?.number }
        #expect(target == [file.pageReference(at: 1)?.referenceValue?.number])
        #expect(links.contains { file.resolve($0["A"]).dictionaryValue?["URI"]?.stringBytes == Data("https://example.com".utf8) })
    }

    @Test("Bookmarks follow their pages")
    func bookmarks() throws {
        let some = try PDFPageImporter.extract([2, 0], from: PDFFile(data: entangled()))
        #expect(outline(of: some) == ["One→2", "Rest→1", "  Three→1"])

        let file = try PDFFile(data: entangled())
        let joined = try PDFPageImporter.combine([.init(file, pages: [0], name: "First"), .init(file, name: "Sécond")])
        #expect(outline(of: joined)
            == ["First→1", "  One→1", "Sécond→2", "  One→2", "  Rest→3", "    Three→4"])
        #expect(words(joined).map { $0.components(separatedBy: "|")[0] } == ["Page one", "Page one", "Page two", "Page three"])
    }

    @Test("Two copies of a form stay two forms")
    func forms() throws {
        let file = try PDFFile(data: entangled())
        let joined = try PDFFile(data: PDFPageImporter.combine([.init(file), .init(file, pages: [0])]))
        let fields = PDFFormReader.read(joined)
        #expect(fields.filter { $0.kind != .signature }.map(\.name) == ["name", "name 2"])
        #expect(fields.first { $0.name == "name" }?.widgets.map(\.page) == [0, 1])
        #expect(fields.first { $0.name == "name 2" }?.widgets.map(\.page) == [3])

        let filled = try PDFFile(data: PDFFormWriter.set(.text("Grace"), on: try #require(fields.first { $0.name == "name 2" }), in: joined))
        #expect(PDFFormReader.read(filled).first { $0.name == "name" }?.value == "Ada")
        #expect(PDFFormReader.read(filled).first { $0.name == "name 2" }?.value == "Grace")
    }

    @Test("A signature isn't carried into a file it never vouched for")
    func signatures() throws {
        let file = try PDFFile(data: PDFPageImporter.extract([1], from: PDFFile(data: entangled())))
        #expect(file.signature == nil)
        for number in 1 ... file.maximumObjectNumber {
            #expect(file.object(number).dictionaryValue?["Reason"] == nil)
        }
    }

    @Test("A hidden layer stays hidden")
    func layers() throws {
        let data = try PDFPageImporter.extract([1], from: PDFFile(data: entangled()))
        let file = try PDFFile(data: data)
        let layers = try #require(file.resolve(file.catalog["OCProperties"]).dictionaryValue)
        let hidden = file.resolve(layers["D"]).dictionaryValue?["OFF"]?.asArray ?? []
        #expect(hidden.compactMap { file.resolve($0).dictionaryValue?["Name"]?.stringBytes } == [Data("Unseen".utf8)])
        let rendered = try #require(RenderedPage(data: data, page: 0))
        #expect(rendered.ink(in: CGRect(x: 15, y: 295, width: 80, height: 15)) > 0)
        #expect(rendered.ink(in: CGRect(x: 15, y: 195, width: 80, height: 15)) == 0, "the hidden layer is showing")
    }

    @Test("Pages go in where they're put, in one revision", arguments: [0, 1, 3])
    func inserting(_ position: Int) throws {
        let original = entangled()
        let other = try PDFFile(data: PDFPageImporter.extract([2, 2], from: PDFFile(data: original)))
        let data = try PDFPageImporter.insert([.init(other)], at: position, in: PDFFile(data: original))
        #expect(data.starts(with: original))
        #expect(PageUnderTest.reopens(data, pages: 5))
        var expected = ["Page one", "Page two|Hidden", "Page three"]
        expected.insert(contentsOf: ["Page three", "Page three"], at: position)
        #expect(words(data) == expected)
        let file = try PDFFile(data: data)
        #expect(PDFFormReader.read(file).first?.value == "Ada", "the document lost its own form")
    }

    @Test("Every document in the corpus can be combined with every other")
    func corpus() throws {
        let files = try Corpus.files.filter { !$0.isDamaged }.map { (try PDFFile(data: $0.data), $0) }
        let joined = try PDFPageImporter.combine(files.map { .init($0.0, name: $0.1.name) })
        #expect(PageUnderTest.reopens(joined, pages: files.reduce(0) { $0 + $1.0.pageCount }))
        #expect(words(joined) == files.flatMap { words($0.1.data) })
    }

    @Test("Several pages go at once, and never all of them")
    func deletes() throws {
        let file = try PDFFile(data: entangled())
        #expect(try words(PDFPageOperations.delete(pages: [0, 2], in: file)) == ["Page two|Hidden"])
        #expect(throws: PDFPageOperations.PageError.self) { _ = try PDFPageOperations.delete(pages: [0, 1, 2], in: file) }
        #expect(throws: PDFPageOperations.PageError.self) { _ = try PDFPageOperations.delete(pages: [7], in: file) }
    }

    @Test("Pages are named the way people name them", arguments: [
        ("1", [0]), ("1-3, 5", [0, 1, 2, 4]), (" 2 – 4 ;9", [1, 2, 3, 8]), ("3-1", [2, 1, 0]), ("2,2", [1, 1]),
        ("", nil), ("0", nil), ("11", nil), ("1-", nil), ("x", nil), ("1-2-3", nil), ("-2", nil),
    ] as [(String, [Int]?)])
    func names(_ phrase: String, _ pages: [Int]?) {
        #expect(PDFPageOperations.pages(named: phrase, of: 10) == pages)
    }

    @Test("Nothing to take, and nothing that's locked")
    func refuses() throws {
        let file = try PDFFile(data: entangled())
        #expect(throws: PDFPageImporter.ImportError.self) { _ = try PDFPageImporter.extract([], from: file) }
        #expect(throws: PDFPageImporter.ImportError.self) { _ = try PDFPageImporter.extract([9], from: file) }
    }
}
