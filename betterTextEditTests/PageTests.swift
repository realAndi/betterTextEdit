import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Changing which pages a document has, rather than what is drawn on one.
///
/// The thing being guarded here is not visible on any page. A page tree lets
/// `/Resources`, `/MediaBox`, `/CropBox` and `/Rotate` be stated on an ancestor
/// and inherited, so a page that changes parent changes what it inherits — and
/// the file that results is perfectly valid, opens everywhere, and draws a page
/// of the wrong size with none of its fonts. Nothing announces it. So the
/// fixtures here are hand-built, with a nested tree that states a smaller box
/// and its own resources one level down, and the tests ask the reopened file
/// what each page is rather than whether the edit went through.
@Suite("Pages")
struct PageTests {
    // MARK: - Fixtures

    /// Pages under one flat `/Pages` node, each drawing a word of its own.
    ///
    /// Hand-built rather than rendered: what is under test is the structure,
    /// and a generated file has whatever tree its writer felt like producing.
    private static func flat(
        _ words: [String] = ["First", "Second", "Third"], rotate: Int? = nil
    ) -> Data {
        let font = 3 + words.count * 2
        let kids = words.indices.map { "\(3 + $0 * 2) 0 R" }.joined(separator: " ")
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [\(kids)] /Count \(words.count)"
                + (rotate.map { " /Rotate \($0)" } ?? "") + " >>",
        ]
        for (index, word) in words.enumerated() {
            objects.append("""
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 \(font) 0 R >> >> /Contents \(4 + index * 2) 0 R >>
            """)
            objects.append(HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (\(word) page.) Tj
            ET
            """))
        }
        objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        return HandBuiltPDF(objects: objects).data()
    }

    /// The same flat tree, indexed the PDF 1.5 way.
    ///
    /// The cross-reference stream an update appends is an object like any
    /// other, and has to take a number nothing else in the file is using. Every
    /// other writer in the engine allocates at least one object of its own — a
    /// content stream, a font, an annotation — so any number past the highest
    /// one *written* was free by accident. The page operations are where the
    /// accident runs out: a turn replaces the page dictionary and nothing else,
    /// and a delete on a flat tree replaces only the root.
    private static func streamed(_ words: [String] = ["First", "Second"]) -> Data {
        let font = 3 + words.count * 2
        let kids = words.indices.map { "\(3 + $0 * 2) 0 R" }.joined(separator: " ")
        var objects: [(generation: Int, body: String)] = [
            (0, "<< /Type /Catalog /Pages 2 0 R >>"),
            (0, "<< /Type /Pages /Kids [\(kids)] /Count \(words.count) >>"),
        ]
        for (index, word) in words.enumerated() {
            objects.append((0, """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 \(font) 0 R >> >> /Contents \(4 + index * 2) 0 R >>
            """))
            objects.append((0, HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (\(word) page.) Tj
            ET
            """)))
        }
        objects.append((0, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"))
        return StreamedXRefPDF(objects: objects).data()
    }

    /// Three pages, two of them a level down under a node that states a smaller
    /// `/MediaBox` and the `/Resources` they draw with.
    ///
    /// This is the file every reordering bug is found in. The first page hangs
    /// off the root and inherits from it; the other two inherit from a branch
    /// that a flattened tree no longer has, so moving either of them anywhere
    /// at all has to bring the box and the fonts along.
    private static let smallBox = CGRect(x: 0, y: 0, width: 300, height: 400)

    private static func nested() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            """
            << /Type /Pages /Kids [3 0 R 4 0 R] /Count 3 /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 9 0 R >> >> >>
            """,
            "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
            """
            << /Type /Pages /Parent 2 0 R /Kids [5 0 R 8 0 R] /Count 2 \
            /MediaBox [0 0 300 400] /Resources << /Font << /F1 9 0 R >> >> >>
            """,
            "<< /Type /Page /Parent 4 0 R /Contents 7 0 R >>",
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (First page.) Tj
            ET
            """),
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            40 300 Td
            (Second page.) Tj
            ET
            """),
            "<< /Type /Page /Parent 4 0 R /Contents 10 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            40 300 Td
            (Third page.) Tj
            ET
            """),
        ]).data()
    }

    /// What each page says, read the way the editor reads a page.
    private static func text(of data: Data) -> [String] {
        PageUnderTest.pages(of: data).map { $0.blocks.map(\.text).joined(separator: " ") }
    }

    /// The angle a page is drawn at, inherited or stated.
    private static func rotation(of data: Data, page index: Int) throws -> Int {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        return file.inherited("Rotate", forPage: page).intValue ?? 0
    }

    /// The rectangle a page states for one of its boxes, exactly as written —
    /// nil where the page states none, whatever it may inherit.
    private static func stated(
        _ box: PDFPageOperations.Box, of data: Data, page index: Int
    ) throws -> CGRect? {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        let corners = file.resolve(file.resolve(page).dictionaryValue?[box.rawValue] ?? .null)
            .asArray.compactMap { file.resolve($0).doubleValue }
        guard corners.count == 4 else { return nil }
        return CGRect(
            x: corners[0], y: corners[1],
            width: corners[2] - corners[0], height: corners[3] - corners[1]
        )
    }

    /// The paper a page is on and the window a reader shows of it — inherited
    /// or stated, which is the only reading that matters to a reader.
    private static func boxes(of data: Data, page index: Int) throws -> (media: CGRect, crop: CGRect) {
        let file = try PDFFile(data: data)
        let page = try #require(file.pageReference(at: index))
        return (file.mediaBox(forPage: page), file.cropBox(forPage: page))
    }

    private static func root(of data: Data) throws -> [String: PDFValue] {
        let file = try PDFFile(data: data)
        return try #require(file.resolve(file.catalog["Pages"]).dictionaryValue)
    }

    // MARK: - Deleting

    @Test("A page deleted from the middle takes nothing else with it")
    func deleteMiddlePage() throws {
        let original = Self.flat()
        let updated = try PDFPageOperations.delete(page: 1, in: try PDFFile(data: original))

        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 2), "PDFKit will not take the result")
        #expect(Self.text(of: updated) == ["First page.", "Third page."])

        let root = try Self.root(of: updated)
        #expect(root["Count"]?.intValue == 2, "the tree still counts the deleted page")
        #expect(root["Kids"]?.arrayValue?.count == 2)
    }

    @Test("A document cannot be left with no pages")
    func theLastPageIsRefused() throws {
        let file = try PDFFile(data: Self.flat(["Only"]))
        #expect(file.pageCount == 1)
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.delete(page: 0, in: file)
        }
    }

    @Test("A page that isn’t there cannot be deleted")
    func aPagePastTheEndIsRefused() throws {
        let file = try PDFFile(data: Self.flat())
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.delete(page: 3, in: file)
        }
    }

    // MARK: - Reordering

    @Test("A page moved to the end is read at the end")
    func reorderForwards() throws {
        let updated = try PDFPageOperations.move(page: 0, to: 2, in: try PDFFile(data: Self.flat()))
        #expect(PageUnderTest.reopens(updated, pages: 3))
        #expect(Self.text(of: updated) == ["Second page.", "Third page.", "First page."])
    }

    @Test("A page moved to the front is read at the front")
    func reorderBackwards() throws {
        let updated = try PDFPageOperations.move(page: 2, to: 0, in: try PDFFile(data: Self.flat()))
        #expect(PageUnderTest.reopens(updated, pages: 3))
        #expect(Self.text(of: updated) == ["Third page.", "First page.", "Second page."])
    }

    @Test("A page moved where it already is writes nothing")
    func reorderToTheSamePlace() throws {
        let file = try PDFFile(data: Self.flat())
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            try PDFPageOperations.move(page: 1, to: 1, in: file)
        }
    }

    // MARK: - Duplicating

    @Test("A duplicated page renders exactly as its original does")
    func duplicatePage() throws {
        let original = Self.flat()
        let updated = try PDFPageOperations.duplicate(page: 1, in: try PDFFile(data: original))

        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 4))
        #expect(Self.text(of: updated) == [
            "First page.", "Second page.", "Second page.", "Third page.",
        ])

        // Extracting the same words is not the same as drawing the same page:
        // a twin that lost its resources extracts perfectly and comes back
        // blank. So the two are looked at.
        let left = try #require(RenderedPage(data: updated, page: 1, scale: 1))
        let right = try #require(RenderedPage(data: updated, page: 2, scale: 1))
        #expect(left.pixels == right.pixels, "the twin does not draw what its original draws")
        #expect(right.ink(in: CGRect(x: 0, y: 0, width: 612, height: 792)) > 0, "nothing was drawn")

        // The twin is a second page object naming the first one's stream, which
        // is what makes duplicating cost a dictionary rather than a page.
        let file = try PDFFile(data: updated)
        let one = try #require(file.pageReference(at: 1))
        let two = try #require(file.pageReference(at: 2))
        #expect(one != two, "the tree names one object twice")
        #expect(
            file.contentStreamNumbers(forPage: one) == file.contentStreamNumbers(forPage: two),
            "the content stream was copied rather than shared"
        )
    }

    @Test("Retyping a twin's own content leaves the other alone")
    func twinsComeApartOnTheirOwnContent() throws {
        // Sharing a stream is not sharing an edit. A rewrite of what a page
        // draws itself puts the result in a fresh stream and points only that
        // page at it, so the twins separate the moment either is retyped.
        let duplicated = try PDFPageOperations.duplicate(page: 0, in: try PDFFile(data: Self.flat()))
        let page = try #require(PageUnderTest(data: duplicated, page: 0))
        let block = try #require(page.blocks.first)
        let replacement = try #require(Retyping.lastLineReversed(block))
        let retyped = try #require(try page.applying(replacement, to: block))

        let text = Self.text(of: retyped)
        #expect(text[0] != "First page.", "nothing was rewritten")
        #expect(text[1] == "First page.", "the twin was retyped along with it")
        #expect(text[2] == "Second page.", "a page nobody touched changed")
    }

    @Test("Twins do share a form they are both drawn through")
    func twinsShareAFormTheyDrawThrough() throws {
        // The other half of the same rule, and the reason duplication is
        // documented as sharing rather than as copying: a form XObject is
        // rewritten where it stands, and both pages reach it through the
        // `/Resources` they have in common.
        let subject = try #require(Corpus.files.first { $0.name == "form-nested" })
        let duplicated = try PDFPageOperations.duplicate(page: 0, in: try PDFFile(data: subject.data))
        let page = try #require(PageUnderTest(data: duplicated, page: 0))
        let block = try #require(page.tallestBlock)
        let replacement = try #require(Retyping.lastLineReversed(block))
        let retyped = try #require(try page.applying(replacement, to: block))

        let text = Self.text(of: retyped)
        #expect(text.count == 2)
        #expect(text[0] != Self.text(of: duplicated)[0], "nothing was rewritten")
        #expect(text[0] == text[1], "the twins disagree about a form they share")
    }

    // MARK: - Inserting

    @Test("An inserted page is blank, and the size of the one before it")
    func insertBlankPage() throws {
        let original = Self.flat()
        let updated = try PDFPageOperations.insertBlank(after: 0, in: try PDFFile(data: original))

        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 4))
        #expect(Self.text(of: updated) == ["First page.", "", "Second page.", "Third page."])

        let file = try PDFFile(data: updated)
        let blank = try #require(file.pageReference(at: 1))
        let neighbour = try #require(file.pageReference(at: 0))
        #expect(file.mediaBox(forPage: blank) == file.mediaBox(forPage: neighbour))

        let rendered = try #require(RenderedPage(data: updated, page: 1, scale: 1))
        #expect(rendered.ink(in: CGRect(x: 0, y: 0, width: 612, height: 792)) == 0, "not blank")
    }

    @Test("A page inserted beside a smaller one is the smaller size")
    func insertBlankPageTakesTheNeighboursBox() throws {
        let updated = try PDFPageOperations.insertBlank(after: 1, in: try PDFFile(data: Self.nested()))
        #expect(PageUnderTest.reopens(updated, pages: 4))

        let file = try PDFFile(data: updated)
        let blank = try #require(file.pageReference(at: 2))
        #expect(file.mediaBox(forPage: blank) == Self.smallBox, "the blank page took the wrong box")
        // Stated on the page rather than inherited: the node that said 300 by
        // 400 is not in the flattened tree any more.
        #expect(file.resolve(blank).dictionaryValue?["MediaBox"] != nil)
    }

    // MARK: - Rotating

    @Test("A rotation is stated on the page and survives reopening")
    func rotationPersists() throws {
        let original = Self.flat()
        let turned = try PDFPageOperations.rotate(page: 0, by: 90, in: try PDFFile(data: original))
        #expect(PageUnderTest.reopens(turned, pages: 3))
        #expect(try Self.rotation(of: turned, page: 0) == 90)
        #expect(PDFDocument(data: turned)?.page(at: 0)?.rotation == 90, "PDFKit disagrees")
        #expect(try Self.rotation(of: turned, page: 1) == 0, "a page nobody turned")

        let again = try PDFPageOperations.rotate(page: 0, by: 90, in: try PDFFile(data: turned))
        #expect(try Self.rotation(of: again, page: 0) == 180, "the turns did not add up")

        // Anticlockwise, and a turn stated as more than a full circle.
        let back = try PDFPageOperations.rotate(page: 0, by: -90, in: try PDFFile(data: original))
        #expect(try Self.rotation(of: back, page: 0) == 270)
        let round = try PDFPageOperations.rotate(page: 0, by: 450, in: try PDFFile(data: original))
        #expect(try Self.rotation(of: round, page: 0) == 90)
    }

    @Test("A quarter turn is added to the angle the page inherits")
    func rotationIsAddedToWhatIsInherited() throws {
        let file = try PDFFile(data: Self.flat(rotate: 90))
        #expect(try Self.rotation(of: Self.flat(rotate: 90), page: 0) == 90, "the fixture inherits nothing")

        let turned = try PDFPageOperations.rotate(page: 0, by: 90, in: file)
        #expect(PageUnderTest.reopens(turned, pages: 3))
        #expect(try Self.rotation(of: turned, page: 0) == 180)
        // Stated on the page, which is what takes the angle out of the
        // ancestor's hands for anything that moves the page later.
        let reopened = try PDFFile(data: turned)
        let page = try #require(reopened.pageReference(at: 0))
        #expect(reopened.resolve(page).dictionaryValue?["Rotate"]?.intValue == 180)
        #expect(try Self.rotation(of: turned, page: 1) == 90, "a page that still inherits")
    }

    @Test("A turn that comes to nothing writes nothing")
    func afullCircleIsRefused() throws {
        let file = try PDFFile(data: Self.flat())
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            try PDFPageOperations.rotate(page: 0, by: 360, in: file)
        }
    }

    // MARK: - Cropping

    private static let letter = CGRect(x: 0, y: 0, width: 612, height: 792)

    @Test("A crop is stated on the page and survives reopening")
    func cropPersists() throws {
        let original = Self.flat()
        let crop = CGRect(x: 72, y: 72, width: 300, height: 400)
        let cropped = try PDFPageOperations.crop(page: 0, to: crop, in: try PDFFile(data: original))

        #expect(cropped.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(cropped, pages: 3))
        #expect(try Self.stated(.crop, of: cropped, page: 0) == crop)
        #expect(try Self.boxes(of: cropped, page: 0).crop == crop)
        // The box the viewer shows a page through is PDFKit's reading of it,
        // and a crop nobody but this engine can see is a crop nobody sees.
        #expect(PDFDocument(data: cropped)?.page(at: 0)?.bounds(for: .cropBox) == crop, "PDFKit disagrees")

        // The paper is untouched: a crop is a window onto a page rather than a
        // resize of it, and the operators go on meaning what they meant.
        #expect(try Self.boxes(of: cropped, page: 0).media == Self.letter)
        #expect(Self.text(of: cropped) == ["First page.", "Second page.", "Third page."])

        // And a page nobody cropped is left saying nothing about it.
        #expect(try Self.stated(.crop, of: cropped, page: 1) == nil)
        #expect(try Self.boxes(of: cropped, page: 1).crop == Self.letter)
    }

    @Test("A crop brings the paper it was measured against down with it")
    func cropMaterialisesTheInheritedBox() throws {
        let file = try PDFFile(data: Self.nested())
        let before = try #require(file.pageReference(at: 1))
        #expect(file.resolve(before).dictionaryValue?["MediaBox"] == nil, "the fixture states its own box")
        #expect(file.mediaBox(forPage: before) == Self.smallBox)

        let crop = CGRect(x: 20, y: 20, width: 200, height: 300)
        let cropped = try PDFPageOperations.crop(page: 1, to: crop, in: file)
        #expect(PageUnderTest.reopens(cropped, pages: 3))
        #expect(try Self.stated(.crop, of: cropped, page: 1) == crop)

        let reopened = try PDFFile(data: cropped)
        let after = try #require(reopened.pageReference(at: 1))
        let dictionary = try #require(reopened.resolve(after).dictionaryValue)
        #expect(dictionary["MediaBox"] != nil, "the paper the crop was measured against was left upstairs")
        #expect(reopened.mediaBox(forPage: after) == Self.smallBox, "the page changed size")
        // Nothing else came down with it. A crop moves no page, so what the
        // page still inherits it still inherits — and a copy of the resources
        // on every cropped page is a copy nobody asked for.
        #expect(dictionary["Resources"] == nil, "a crop copied the resources onto the page")

        // Extracting the words proves the operators are there; only looking at
        // the page proves it can still draw them.
        let rendered = try #require(RenderedPage(data: cropped, page: 1, scale: 1))
        #expect(rendered.ink(in: Self.smallBox) > 0, "the cropped page draws nothing")
    }

    @Test("A crop wider than the page is trimmed to the page")
    func cropIsHeldToThePaper() throws {
        let file = try PDFFile(data: Self.flat())

        let everything = try PDFPageOperations.crop(
            page: 0, to: CGRect(x: -100, y: -100, width: 1000, height: 1000), in: file
        )
        #expect(PageUnderTest.reopens(everything, pages: 3))
        #expect(try Self.stated(.crop, of: everything, page: 0) == Self.letter)

        // And a crop hanging off one corner keeps the corner it is on.
        let corner = try PDFPageOperations.crop(
            page: 0, to: CGRect(x: 400, y: 400, width: 400, height: 600), in: file
        )
        #expect(PageUnderTest.reopens(corner, pages: 3))
        #expect(
            try Self.stated(.crop, of: corner, page: 0) == CGRect(x: 400, y: 400, width: 212, height: 392)
        )
    }

    @Test("A crop that misses the page is refused")
    func aCropOffThePageIsRefused() throws {
        let file = try PDFFile(data: Self.flat())
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.crop(
                page: 0, to: CGRect(x: 700, y: 800, width: 100, height: 100), in: file
            )
        }
        // An edge is not an overlap: a crop of no width shows nothing at all.
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.crop(
                page: 0, to: CGRect(x: 612, y: 0, width: 50, height: 100), in: file
            )
        }
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.crop(page: 3, to: Self.letter, in: file)
        }
    }

    @Test("A box dragged from either corner is the same box")
    func cropCornersComeInAnyOrder() throws {
        let file = try PDFFile(data: Self.flat())
        let upward = try PDFPageOperations.crop(
            page: 0, to: CGRect(x: 100, y: 100, width: 200, height: 300), in: file
        )
        let downward = try PDFPageOperations.crop(
            page: 0, to: CGRect(x: 300, y: 400, width: -200, height: -300), in: file
        )
        #expect(try Self.stated(.crop, of: upward, page: 0) == CGRect(x: 100, y: 100, width: 200, height: 300))
        #expect(
            try Self.stated(.crop, of: downward, page: 0) == Self.stated(.crop, of: upward, page: 0),
            "the two drags describe different boxes"
        )
    }

    @Test("The print boxes come along when they are asked for")
    func croppingTheWholeFamily() throws {
        let crop = CGRect(x: 50, y: 50, width: 400, height: 600)
        let family = try PDFPageOperations.crop(
            page: 0, to: crop, setting: PDFPageOperations.Box.allCases, in: try PDFFile(data: Self.flat())
        )
        #expect(PageUnderTest.reopens(family, pages: 3))
        for box in PDFPageOperations.Box.allCases {
            #expect(try Self.stated(box, of: family, page: 0) == crop, "/\(box.rawValue) was left behind")
        }

        // And a crop that says nothing about them says nothing about them: the
        // three are the printer's, and a file that never stated them is not
        // one to start.
        let alone = try PDFPageOperations.crop(page: 0, to: crop, in: try PDFFile(data: Self.flat()))
        #expect(try Self.stated(.trim, of: alone, page: 0) == nil)
        #expect(try Self.stated(.crop, of: alone, page: 0) == crop)
    }

    @Test("A page already cropped to this is not written again")
    func aCropThatChangesNothingWritesNothing() throws {
        let crop = CGRect(x: 72, y: 72, width: 300, height: 400)
        let cropped = try PDFPageOperations.crop(
            page: 0, to: crop, in: try PDFFile(data: Self.flat())
        )
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            try PDFPageOperations.crop(page: 0, to: crop, in: try PDFFile(data: cropped))
        }
    }

    @Test("Cropping every page is one revision, not one per page")
    func croppingEveryPage() throws {
        let original = Self.flat()
        let crop = CGRect(x: 36, y: 36, width: 540, height: 720)
        let cropped = try PDFPageOperations.cropAll(to: crop, in: try PDFFile(data: original))

        #expect(cropped.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(cropped, pages: 3))
        for index in 0 ..< 3 {
            #expect(try Self.stated(.crop, of: cropped, page: index) == crop, "page \(index + 1) was missed")
        }
        #expect(Self.text(of: cropped) == ["First page.", "Second page.", "Third page."])

        // One appended section past the original's, which is what makes
        // cropping a document one thing to undo rather than three.
        let appended = String(decoding: cropped.dropFirst(original.count), as: UTF8.self)
        #expect(
            appended.components(separatedBy: "startxref").count - 1 == 1,
            "the pages were written as separate revisions, which is three steps to undo"
        )
    }

    @Test("Every page is held to its own paper, or none of them is cropped")
    func croppingPagesOfDifferentSizes() throws {
        let file = try PDFFile(data: Self.nested())
        let cropped = try PDFPageOperations.cropAll(
            to: CGRect(x: 0, y: 0, width: 400, height: 500), in: file
        )
        #expect(PageUnderTest.reopens(cropped, pages: 3))
        #expect(try Self.stated(.crop, of: cropped, page: 0) == CGRect(x: 0, y: 0, width: 400, height: 500))
        #expect(try Self.stated(.crop, of: cropped, page: 1) == Self.smallBox, "the small page kept a crop off it")
        #expect(try Self.stated(.crop, of: cropped, page: 2) == Self.smallBox)

        // A rectangle on the big page and nowhere near the small ones takes the
        // document with it rather than quietly cropping one page in three.
        #expect(throws: PDFPageOperations.PageError.self) {
            try PDFPageOperations.cropAll(to: CGRect(x: 450, y: 600, width: 100, height: 100), in: file)
        }
    }

    @Test("The version a crop is undone to is the file it was made from")
    func croppingIsUndone() throws {
        // Undo belongs to the session, which is not compiled in here. What
        // makes it work is the engine's: every earlier version is still a whole
        // file sitting inside the latest one, so stepping back to those bytes
        // is stepping back to the page as it was.
        let original = Self.flat()
        let first = CGRect(x: 72, y: 72, width: 300, height: 400)
        let second = CGRect(x: 10, y: 10, width: 100, height: 100)

        let once = try PDFPageOperations.crop(page: 0, to: first, in: try PDFFile(data: original))
        let twice = try PDFPageOperations.crop(page: 0, to: second, in: try PDFFile(data: once))
        #expect(twice.prefix(once.count) == once, "the version before the second crop is gone")
        #expect(try Self.boxes(of: twice, page: 0).crop == second)

        #expect(PageUnderTest.reopens(once, pages: 3), "the step back won’t reopen")
        #expect(try Self.boxes(of: once, page: 0).crop == first, "the step back lands on the wrong crop")
        #expect(PageUnderTest.reopens(original, pages: 3))
        #expect(try Self.stated(.crop, of: original, page: 0) == nil, "the file it started from changed")
        #expect(try Self.boxes(of: original, page: 0).crop == Self.letter)
    }

    // MARK: - Files indexed by a cross-reference stream

    @Test("A turn on a streamed file is not written over an object in use")
    func rotatingAStreamedFile() throws {
        let original = Self.streamed()
        let file = try PDFFile(data: original)
        #expect(file.usesCrossReferenceStreams, "the fixture is not indexed by a stream")
        let highest = file.maximumObjectNumber

        let turned = try PDFPageOperations.rotate(page: 0, by: 90, in: file)
        #expect(PageUnderTest.reopens(turned, pages: 2), "PDFKit will not take the result")
        #expect(try Self.rotation(of: turned, page: 0) == 90)

        // The whole of the danger: a file that opens, has its pages, and has
        // quietly lost whatever the appended table was written on top of.
        #expect(
            Self.text(of: turned) == ["First page.", "Second page."],
            "an object the document was still using was written over"
        )
        let reopened = try PDFFile(data: turned)
        #expect(reopened.maximumObjectNumber > highest, "the table took a number the file was using")

        // And the same thing said outright: every object the file already had
        // still reads back as what it was, bar the page that was turned.
        let page = try #require(file.pageReference(at: 0)?.referenceValue?.number)
        for object in 1 ... highest where object != page {
            #expect(reopened.object(object) == file.object(object), "object \(object) was written over")
        }
    }

    @Test("Deleting and reordering a streamed file leave its objects alone")
    func editingTheTreeOfAStreamedFile() throws {
        let file = try PDFFile(data: Self.streamed(["First", "Second", "Third"]))

        let deleted = try PDFPageOperations.delete(page: 2, in: file)
        #expect(PageUnderTest.reopens(deleted, pages: 2), "PDFKit will not take the delete")
        #expect(Self.text(of: deleted) == ["First page.", "Second page."])

        let moved = try PDFPageOperations.move(page: 0, to: 2, in: file)
        #expect(PageUnderTest.reopens(moved, pages: 3), "PDFKit will not take the move")
        #expect(Self.text(of: moved) == ["Second page.", "Third page.", "First page."])
    }

    @Test("An appended section still says how many objects the file has")
    func sizeCoversTheWholeFile() throws {
        // /Size is one more than the highest object number in the file, which
        // is not one more than the highest in the update: a reader that takes
        // it at its word treats every object at or above it as free, and after
        // a turn that is most of the document.
        let file = try PDFFile(data: Self.flat())
        let turned = try PDFPageOperations.rotate(page: 0, by: 90, in: file)

        let reopened = try PDFFile(data: turned)
        #expect(
            reopened.trailer["Size"]?.intValue ?? 0 > file.maximumObjectNumber,
            "the appended trailer names fewer objects than the file has"
        )
    }

    // MARK: - Nested trees

    @Test("A page moved out of a branch keeps the box and the fonts it inherited")
    func movingMaterialisesWhatWasInherited() throws {
        let original = Self.nested()
        let file = try PDFFile(data: original)
        #expect(file.pageCount == 3)
        #expect(file.mediaBox(forPage: try #require(file.pageReference(at: 1))) == Self.smallBox)
        let before = Self.text(of: original)
        #expect(before == ["First page.", "Second page.", "Third page."])

        let updated = try PDFPageOperations.move(page: 1, to: 0, in: file)
        #expect(PageUnderTest.reopens(updated, pages: 3))
        #expect(Self.text(of: updated) == [before[1], before[0], before[2]])

        let reopened = try PDFFile(data: updated)
        let moved = try #require(reopened.pageReference(at: 0))
        let dictionary = try #require(reopened.resolve(moved).dictionaryValue)
        #expect(dictionary["MediaBox"] != nil, "the box was not brought along")
        #expect(dictionary["Resources"] != nil, "the resources were not brought along")
        #expect(reopened.mediaBox(forPage: moved) == Self.smallBox, "the page changed size")

        // Extracting the words proves the operators are still there; only
        // looking at the page proves it can still draw them.
        let rendered = try #require(RenderedPage(data: updated, page: 0, scale: 1))
        #expect(rendered.ink(in: Self.smallBox) > 0, "the moved page draws nothing")

        // A page that was already a kid of the root inherits from the node this
        // rewrite kept, so it is left exactly as it was.
        let stayed = try #require(reopened.pageReference(at: 1))
        #expect(reopened.resolve(stayed).dictionaryValue?["MediaBox"] == nil, "rewritten for nothing")
        #expect(reopened.mediaBox(forPage: stayed) == CGRect(x: 0, y: 0, width: 612, height: 792))

        let root = try Self.root(of: updated)
        #expect(root["Count"]?.intValue == 3, "the flattened tree miscounts")
        #expect(root["Kids"]?.arrayValue?.count == 3, "the tree is still nested")
    }

    @Test("Deleting from a nested tree leaves the others their own size")
    func deletingFromANestedTree() throws {
        let file = try PDFFile(data: Self.nested())
        let updated = try PDFPageOperations.delete(page: 0, in: file)
        #expect(PageUnderTest.reopens(updated, pages: 2))
        #expect(Self.text(of: updated) == ["Second page.", "Third page."])

        let reopened = try PDFFile(data: updated)
        for index in 0 ..< 2 {
            let page = try #require(reopened.pageReference(at: index))
            #expect(reopened.mediaBox(forPage: page) == Self.smallBox, "page \(index) changed size")
        }
        #expect(try Self.root(of: updated)["Count"]?.intValue == 2)
    }

    @Test("A duplicate of a nested page draws with the resources it inherited")
    func duplicatingFromANestedTree() throws {
        let file = try PDFFile(data: Self.nested())
        let updated = try PDFPageOperations.duplicate(page: 1, in: file)
        #expect(PageUnderTest.reopens(updated, pages: 4))
        #expect(Self.text(of: updated) == [
            "First page.", "Second page.", "Second page.", "Third page.",
        ])

        let left = try #require(RenderedPage(data: updated, page: 1, scale: 1))
        let right = try #require(RenderedPage(data: updated, page: 2, scale: 1))
        #expect(left.pixels == right.pixels, "the twin does not draw what its original draws")
        #expect(right.ink(in: Self.smallBox) > 0, "the twin lost its fonts")
    }

    // MARK: - Every document there is

    @Test("Every document survives a page being duplicated", arguments: Corpus.files)
    func duplicateAcrossTheCorpus(_ subject: CorpusFile) throws {
        // A damaged file refuses every write, which `CorpusTests` covers.
        guard !subject.isDamaged else { return }

        let before = Self.text(of: subject.data)
        let updated = try PDFPageOperations.duplicate(page: 0, in: try PDFFile(data: subject.data))
        #expect(updated.prefix(subject.data.count) == subject.data, "\(subject.name): not a prefix")
        #expect(PageUnderTest.reopens(updated, pages: before.count + 1), "\(subject.name): won’t reopen")

        let after = Self.text(of: updated)
        #expect(after.count == before.count + 1, "\(subject.name): pages lost")
        #expect(after.first == before.first, "\(subject.name): the page that was copied changed")
        #expect(after.dropFirst().first == before.first, "\(subject.name): the twin says something else")
        #expect(Array(after.dropFirst(2)) == Array(before.dropFirst()), "\(subject.name): the rest moved")
    }

    @Test("Every document of more than one page survives a delete", arguments: Corpus.files)
    func deleteAcrossTheCorpus(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }
        let before = Self.text(of: subject.data)
        guard before.count > 1 else { return }

        let updated = try PDFPageOperations.delete(page: 0, in: try PDFFile(data: subject.data))
        #expect(PageUnderTest.reopens(updated, pages: before.count - 1), "\(subject.name): won’t reopen")
        #expect(Self.text(of: updated) == Array(before.dropFirst()), "\(subject.name): the rest changed")
    }

    @Test("Every document survives being cropped", arguments: Corpus.files)
    func cropAcrossTheCorpus(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        let file = try PDFFile(data: subject.data)
        let before = Self.text(of: subject.data)
        let paper = try (0 ..< file.pageCount).map {
            file.mediaBox(forPage: try #require(file.pageReference(at: $0)))
        }
        let crop = try #require(paper.first).insetBy(dx: 40, dy: 40)
        // A document of mixed page sizes can have a page this rectangle misses
        // altogether, and missing one is refused by design rather than skipped.
        guard paper.allSatisfy({ !crop.intersection($0).isEmpty }) else { return }

        let cropped = try PDFPageOperations.cropAll(to: crop, in: file)
        #expect(cropped.prefix(subject.data.count) == subject.data, "\(subject.name): not a prefix")
        #expect(
            PageUnderTest.reopens(cropped, pages: PageUnderTest.pageCount(of: subject.data)),
            "\(subject.name): won’t reopen"
        )

        let reopened = try PDFFile(data: cropped)
        for index in paper.indices {
            let page = try #require(reopened.pageReference(at: index))
            #expect(
                reopened.cropBox(forPage: page) == crop.intersection(paper[index]),
                "\(subject.name): page \(index + 1) is shown through the wrong box"
            )
        }
        #expect(Self.text(of: cropped) == before, "\(subject.name): the text changed")
    }

    @Test("Every document survives a blank page and a turn", arguments: Corpus.files)
    func insertAndRotateAcrossTheCorpus(_ subject: CorpusFile) throws {
        guard !subject.isDamaged else { return }

        let file = try PDFFile(data: subject.data)
        let before = PageUnderTest.pageCount(of: subject.data)
        let box = file.mediaBox(forPage: try #require(file.pageReference(at: 0)))

        let added = try PDFPageOperations.insertBlank(after: 0, in: file)
        #expect(PageUnderTest.reopens(added, pages: before + 1), "\(subject.name): won’t reopen")
        let reopened = try PDFFile(data: added)
        let blank = try #require(reopened.pageReference(at: 1))
        #expect(reopened.mediaBox(forPage: blank) == box, "\(subject.name): the blank page is the wrong size")
        #expect(PageUnderTest(data: added, page: 1)?.blocks.isEmpty == true, "\(subject.name): not blank")

        let turned = try PDFPageOperations.rotate(page: 0, by: 90, in: file)
        #expect(PageUnderTest.reopens(turned, pages: before), "\(subject.name): a turn lost a page")
        let angle = file.inherited("Rotate", forPage: try #require(file.pageReference(at: 0))).intValue ?? 0
        #expect(
            try Self.rotation(of: turned, page: 0) == (angle + 90) % 360,
            "\(subject.name): the turn did not add up"
        )
    }
}
