import AppKit
import CoreGraphics
import Foundation
import PDFKit
import Testing

/// Bugs that got past the fixtures and turned up in files other programs wrote,
/// and the text a paragraph is typed into.
@Suite("Styled editing")
struct StyledEditingTests {
    private static func page(_ content: String, fonts: [String] = [], extra: [String] = [], annotations: String = "") -> Data {
        let own = ["Helvetica", "Helvetica-Bold", "Helvetica-Oblique"].enumerated()
            .map { "/F\($0.offset + 1) << /Type /Font /Subtype /Type1 /BaseFont /\($0.element) >>" }
        return HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 440 400] /Contents 4 0 R /Annots [\(annotations)] \
            /Resources << /Font << \((own + fonts).joined(separator: " ")) >> >> >>
            """,
            HandBuiltPDF.stream("", content),
        ] + extra).data()
    }

    private func edited(_ data: Data, _ old: String, _ new: String) throws -> PageUnderTest {
        let page = try #require(PageUnderTest(data: data, page: 0))
        let block = try #require(page.blocks.first { $0.text.contains(old) }, "no paragraph says “\(old)”")
        let out = try #require(try page.retyping(block.text.replacingOccurrences(of: old, with: new), in: block))
        return try #require(PageUnderTest(data: out, page: 0))
    }

    private func run(_ text: String, on page: PageUnderTest) throws -> PDFTextRun {
        try #require(page.model.runs.first { $0.text.contains(text) }, "“\(text)” isn't on the page")
    }

    // MARK: - How other programs write

    /// Ghostscript and XeTeX leave out every space the syntax lets them. A
    /// number written straight after `T*` joins on to it, and the matrix that
    /// was meant to place the text places nothing.
    @Test("Operators written with nothing between them stay separate")
    func tightOperators() throws {
        let before = Self.page("""
        BT/F1 12 Tf 16 TL 40 340 Td[(The committee met on Monday and the)]TJ/F2 12 Tf T*[(northern region)]TJ/F1 12 Tf \
        T*[(keeps its budget for the coming year)]TJ ET
        """)
        let after = try edited(before, "Monday", "another Monday")
        let words = after.blocks.map(\.text).joined(separator: " ")
        #expect(words.contains("another Monday"))
        // Each line starts at the left edge, a line apart, and in the column.
        let lines = after.lines.sorted { $0.origin.y > $1.origin.y }
        #expect(zip(lines, lines.dropFirst()).allSatisfy { abs($0.origin.y - $1.origin.y - 16) < 0.05 })
        for line in lines { #expect(abs(line.penLeft - 40) < 0.05, "“\(line.text)” starts at \(line.penLeft)") }
        #expect(try run("northern", on: after).font.isBold)
    }

    /// TeX states a width for every letter of the face, kept or not.
    @Test("A letter the subset left out is not written as though it were there")
    func missingFromSubset() throws {
        let program = "%!PS-AdobeFont-1.0: Bracken"
        // As TeX does it: every letter named, and a width for each.
        let letters = "abcdefghijklmnopqrstuvwxyz".map { "/\($0)" }.joined(separator: " ")
        let before = Self.page(
            "BT /F9 12 Tf 40 340 Td (the large sample) Tj ET",
            fonts: ["/F9 5 0 R"],
            extra: [
                """
                << /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+Bracken-Roman /FirstChar 32 /LastChar 126 \
                /Widths [\(Array(repeating: "500", count: 95).joined(separator: " "))] \
                /Encoding << /Type /Encoding /Differences [32 /space 97 \(letters)] >> /FontDescriptor 6 0 R >>
                """,
                """
                << /Type /FontDescriptor /FontName /ABCDEF+Bracken-Roman /Flags 4 /ItalicAngle 0 /Ascent 700 \
                /Descent -200 /CharSet (/space/t/h/e/l/a/r/g/s/m/p) /FontFile 7 0 R >>
                """,
                HandBuiltPDF.stream("/Length1 27 /Length2 0 /Length3 0", program),
            ]
        )
        let page = try #require(PageUnderTest(data: before, page: 0))
        let font = try run("large", on: page).font
        let setter = try #require(PDFTextSetter(font: nil, original: font))
        #expect(setter.canSet("the large sample"))
        #expect(!setter.canSet("big"), "the subset has no “b” or “i”")

        let after = try edited(before, "large", "big")
        #expect(after.blocks.map(\.text).joined().contains("the big sample"))
        #expect(try run("the", on: after).font.displayName == "Bracken-Roman")
        let stand = try run("big", on: after).font
        #expect(stand.displayName != "Bracken-Roman")
        #expect(stand.displayName.contains("Times"), "a roman stood in for by \(stand.displayName)")
    }

    /// Raised by more than a third of its line's size, which is further than
    /// two baselines can differ and be the same one.
    @Test("A footnote’s number moves with the sentence it is on")
    func footnoteMark() throws {
        let before = Self.page("""
        BT /F1 11 Tf 1 0 0 1 40 340 Tm (The data confirm it.) Tj ET
        BT /F1 8 Tf 1 0 0 1 134.3 344.2 Tm (1) Tj ET
        BT /F1 11 Tf 1 0 0 1 141.8 340 Tm (The rest follows.) Tj ET
        """)
        let page = try #require(PageUnderTest(data: before, page: 0))
        #expect(page.blocks.count == 1, "the mark was left in a line of its own")
        let old = try run("1", on: page)
        let after = try edited(before, "data", "newer data")
        let mark = try run("1", on: after), end = try run("confirm", on: after)
        #expect(mark.origin.x > old.origin.x + 20)
        #expect(abs(mark.origin.y - 344.2) < 0.05 && abs(mark.renderedSize - 8) < 0.01)
        #expect(abs(mark.origin.x - end.endpoint.x - (old.origin.x - (try run("confirm", on: page)).endpoint.x)) < 0.1)
    }

    /// A word typed at the end of one line that goes over on to the next is
    /// drawn by a run on the first line, which still has its own words to draw.
    @Test("A typed word that wraps doesn’t take the line it came from with it")
    func typedOverTheEdge() throws {
        let before = Self.page("""
        BT /F1 12 Tf 16 TL 40 340 Td (The committee met on Monday and the northern region) Tj \
        T* (should keep its budget for the coming year, as agreed.) Tj ET
        """)
        let after = try edited(before, "region", "region unanimously")
        let text = after.blocks.map(\.text).joined(separator: " ")
        #expect(text == "The committee met on Monday and the northern region unanimously should keep its budget "
            + "for the coming year, as agreed.")
    }

    @Test("Deleting a paragraph takes its underline and its link")
    func deletingTakesMarks() throws {
        let before = Self.page(
            "0.5 w 40 338 m 107 338 l S BT /F1 12 Tf 40 340 Td (Read the note) Tj ET 40 100 m 400 100 l S",
            annotations: "<< /Type /Annot /Subtype /Link /Rect [40 337 113 350] /A << /S /URI /URI (https://example.com) >> >>"
        )
        let page = try #require(PageUnderTest(data: before, page: 0))
        let wide = try run("Read", on: page).endpoint.x
        let data = Self.page(
            "0.5 w 40 338 m \(wide) 338 l S BT /F1 12 Tf 40 340 Td (Read the note) Tj ET 40 100 m 400 100 l S",
            annotations: "<< /Type /Annot /Subtype /Link /Rect [40 337 \(wide) 350] /A << /S /URI /URI (https://example.com) >> >>"
        )
        let fresh = try #require(PageUnderTest(data: data, page: 0))
        let deletion = try #require(PDFReflow.deletion(of: fresh.blocks[0]))
        let out = try fresh.applying(deletion)
        let after = try #require(RenderedPage(data: out, page: 0))
        #expect(after.ink(in: CGRect(x: 0, y: 300, width: 440, height: 80)) == 0, "something of it is still there")
        #expect(after.ink(in: CGRect(x: 0, y: 95, width: 440, height: 10)) > 0, "the rule across the page went too")
        #expect(PDFDocument(data: out)?.page(at: 0)?.annotations.isEmpty == true)
    }

    /// A rule that goes on past the words isn't theirs.
    @Test("A rule across the column stays where it is")
    func dividers() throws {
        let before = Self.page("0.5 w 40 336 m 400 336 l S BT /F1 12 Tf 40 340 Td (Findings so far) Tj ET")
        let after = try edited(before, "Findings", "All of the findings")
        #expect(after.model.marks.map(\.bounds) == [CGRect(x: 40, y: 336, width: 360, height: 0)])
    }

    // MARK: - The text it is typed into

    private static let mixed = page("""
    BT /F1 12 Tf 16 TL 40 340 Td (The committee met on Monday and the ) Tj /F2 12 Tf 0.8 0 0 rg (northern region) Tj \
    0 g /F1 12 Tf T* (should keep its ) Tj /F3 12 Tf (budget) Tj /F1 12 Tf ( for the coming year.) Tj ET
    """)

    @Test("A paragraph goes into a text view and comes back unchanged")
    func previewRoundTrip() throws {
        let page = try #require(PageUnderTest(data: Self.mixed, page: 0))
        let block = page.blocks[0]
        let text = NSMutableAttributedString(attributedString: PDFStyledPreview.text(PDFStyledText(block)))
        PDFStyledPreview.dress(
            text, as: block, looks: .init(block), paragraph: NSParagraphStyle(), zoom: 1.5
        )
        func font(_ word: String) -> NSFont? {
            text.attribute(.font, at: (text.string as NSString).range(of: word).location, effectiveRange: nil) as? NSFont
        }
        #expect(font("northern")?.fontName == "Helvetica-Bold")
        #expect(font("budget")?.fontName == "Helvetica-Oblique")
        #expect(font("Monday")?.pointSize == 18)

        let back = PDFStyledPreview.styled(text, over: block)
        #expect(back.elements.map(\.source) == PDFStyledText(block).elements.map(\.source))
        #expect(try PDFReflow.change(for: block, styled: back) == nil, "looking at a paragraph wrote a revision")
    }

    /// What AppKit does when a word is typed into the middle of a bold one: the
    /// new letters arrive carrying the attributes of the old.
    @Test("Letters that arrive carrying a style are set in it")
    func typedAttributes() throws {
        let page = try #require(PageUnderTest(data: Self.mixed, page: 0))
        let block = page.blocks[0]
        let text = NSMutableAttributedString(attributedString: PDFStyledPreview.text(PDFStyledText(block)))
        let at = NSMaxRange((text.string as NSString).range(of: "northern"))
        text.insert(NSAttributedString(string: " most", attributes: text.attributes(at: at - 1, effectiveRange: nil)), at: at)
        let change = try #require(try PDFReflow.change(for: block, styled: PDFStyledPreview.styled(text, over: block)))
        let after = try #require(PageUnderTest(data: page.applying(change), page: 0))
        let typed = try run("most", on: after)
        #expect(typed.font.isBold && typed.color.matches(PDFColor(red: 0.8, green: 0, blue: 0)))
        #expect(try !run("should", on: after).font.isBold)
    }

    @Test("Restyling some of a paragraph leaves the rest")
    func restylingSome() throws {
        let page = try #require(PageUnderTest(data: Self.mixed, page: 0))
        let block = page.blocks[0]
        var text = PDFStyledText(block)
        let range = PDFStyledPreview.characters((text.string as NSString).range(of: "Monday"), in: text.string)
        text.restyle(range, of: block, size: 15, color: PDFColor(red: 0, green: 0.5, blue: 0))
        let change = try #require(try PDFReflow.change(for: block, styled: text))
        let after = try #require(PageUnderTest(data: page.applying(change), page: 0))
        let monday = try run("Monday", on: after)
        #expect(monday.text == "Monday" && monday.renderedSize == 15 && monday.color.matches(PDFColor(red: 0, green: 0.5, blue: 0)))
        for (word, size) in [("committee", 12.0), ("northern", 12), ("budget", 12)] {
            #expect(try run(word, on: after).renderedSize == size)
        }
        #expect(try run("northern", on: after).color.matches(PDFColor(red: 0.8, green: 0, blue: 0)))
        #expect(try run("budget", on: after).font.isItalic)
    }

    // MARK: - A résumé out of Google Docs

    /// A bold title over lines of its own, each letter drawn by an operator of
    /// its own, in a bold whose subset holds only the letters the page uses and
    /// whose family this Mac may have in regular and nothing else.
    private static func resume(family: String = "Calibri") -> Data {
        func codes(_ text: String) -> String { text.unicodeScalars.map { String(format: "%04X", $0.value) }.joined() }
        func letters(_ text: String, _ font: String, x: Int, y: Int) -> String {
            var out = "", pen = x
            for letter in text {
                out += "BT /\(font) 12 Tf 1 0 0 1 \(pen) \(y) Tm <\(codes(String(letter)))> Tj ET\n"
                pen += 6
            }
            return out
        }
        let lines = [("Senior Engineer", "R1"), ("Acme Corporation of Ohio", "R2"), ("Led the platform team", "R2"), ("Reliable Systems", "R1")]
        let content = lines.enumerated().map { letters($0.element.0, $0.element.1, x: 40, y: 340 - $0.offset * 15) }.joined()
        func font(_ name: String, _ used: String, at first: Int, flags: Int) -> [String] {
            let own = Set(used.unicodeScalars.map(\.value)).sorted()
            return [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /AAAAAA+\(name) /Encoding /Identity-H \
                /DescendantFonts [\(first + 1) 0 R] /ToUnicode \(first + 2) 0 R >>
                """,
                """
                << /Type /Font /Subtype /CIDFontType2 /BaseFont /AAAAAA+\(name) /CIDSystemInfo << /Registry (Adobe) \
                /Ordering (Identity) /Supplement 0 >> /DW 0 /W [\(own.map { "\($0) [500]" }.joined(separator: " "))] \
                /FontDescriptor << /Type /FontDescriptor /FontName /AAAAAA+\(name) /Flags \(flags) /ItalicAngle 0 \
                /Ascent 750 /Descent -250 /StemV 80 >> >>
                """,
                HandBuiltPDF.stream("", "1 begincodespacerange <0000> <FFFF> endcodespacerange \(own.count) beginbfchar "
                    + own.map { String(format: "<%04X> <%04X>", $0, $0) }.joined(separator: " ") + " endbfchar"),
            ]
        }
        let bold = lines.filter { $0.1 == "R1" }.map(\.0).joined(), plain = lines.filter { $0.1 == "R2" }.map(\.0).joined()
        return page(
            content, fonts: ["/R1 5 0 R", "/R2 8 0 R"],
            extra: font("\(family)-Bold", bold, at: 5, flags: 32) + font(family, plain, at: 8, flags: 32)
        )
    }

    private func typing(_ typed: String, after word: String, in page: PageUnderTest) throws -> PageUnderTest {
        let block = try #require(page.blocks.first { $0.text.contains(word) })
        let out = try #require(try page.retyping(block.text.replacingOccurrences(of: word, with: word + typed), in: block))
        return try #require(PageUnderTest(data: out, page: 0))
    }

    /// Bold by its face, or by being outlined where there is no such face.
    private func isHeavy(_ run: PDFTextRun) -> Bool { run.font.isBold || run.renderMode == 2 }

    /// What was reported: a letter the bold subset hadn't got was set in the
    /// family's regular, and took the end of the word with it.
    @Test("Letters typed on to a bold word are bold, whatever the Mac has", arguments: ["Calibri", "Bracken"], ["ing", "zQ7"])
    func boldWithoutABold(_ family: String, _ typed: String) throws {
        let page = try #require(PageUnderTest(data: Self.resume(family: family), page: 0))
        let after = try typing(typed, after: "Engineer", in: page)
        let block = try #require(after.blocks.first { $0.text.contains("Engineer" + typed) })
        let runs = block.allRuns, elements = PDFStyledText(block).elements
        let word = block.text.range(of: "Engineer" + typed)!
        let start = block.text.distance(from: block.text.startIndex, to: word.lowerBound)
        for element in elements[start ..< start + 8 + typed.count] {
            #expect(isHeavy(runs[element.run]), "“\(element.character)” went light")
        }
        // And the two light lines under it still are.
        for run in after.model.runs where (305 ... 330).contains(run.origin.y) {
            #expect(!isHeavy(run), "“\(run.text)” went bold")
        }
    }

    /// A family with a regular and no bold anywhere, which is what a bold has
    /// to be made of by outlining the letters.
    @Test("A bold is made where there is none, and the text after it isn’t thickened")
    func thickened() throws {
        let regular = PDFFontEmbedder.Choice(
            postScriptName: "Helvetica", displayName: "Lonely Regular", familyName: "Lonely",
            isBold: false, isItalic: false, isFixedPitch: false
        )
        var font = PDFFontInfo()
        font.baseFont = "ABCDEF+Lonely-BoldItalic"
        font.isBold = true
        #expect(PDFFontEmbedder.closestMatch(to: font, among: [regular]) == regular)
        #expect(PDFFontEmbedder.Emphasis(for: font, in: regular) == .init(isThickened: true, isSlanted: true))

        let page = try #require(PageUnderTest(data: Self.resume(family: "Lonely"), page: 0))
        let block = try #require(page.blocks.first { $0.text.contains("Engineer") })
        let text = PDFStyledText(block).retyped(as: block.text.replacingOccurrences(of: "Engineer", with: "Engineerz"))
        let change = try #require(try PDFReflow.change(
            for: block, styled: text, fallback: PDFFontFallback(installed: [regular])
        ))
        let after = try #require(PageUnderTest(data: page.applying(change), page: 0))
        let word = after.model.runs.filter { abs($0.origin.y - 340) < 0.1 && $0.origin.x > 80 }
        #expect(word.allSatisfy { $0.renderMode == 2 && $0.lineWidth > 0.2 }, "part of the word was left as it was")
        #expect(word.map(\.text).joined().hasSuffix("Engineerz"))
        #expect(after.model.runs.filter { $0.origin.y < 330 }.allSatisfy { $0.renderMode == 0 && $0.lineWidth == 1 })
    }

    @Test("A face’s weight is read off its name where nothing else says")
    func namedWeights() {
        func isBold(_ name: String) -> Bool { var font = PDFFontInfo(); font.baseFont = name; return font.isNamedBold }
        for name in ["Calibri,Bold", "NimbusRomNo9L-Medi", "Lato-Black", "Avenir-Heavy", "SourceSans3-Semibold", "CMBX10"] {
            #expect(isBold(name), "\(name)")
        }
        for name in ["Calibri", "Avenir-Medium", "BlackadderITC-Regular", "CMR10", "Roboto-Light"] {
            #expect(!isBold(name), "\(name)")
        }
    }

    /// Google Docs gives its italics a stem wide enough for a bold, and
    /// Ghostscript gives one to everything.
    @Test("A face isn’t taken for a bold by the width of its stem")
    func heavyStem() throws {
        func font(_ name: String) throws -> PDFFontInfo {
            let data = Self.page("BT /F9 12 Tf 40 340 Td (some words) Tj ET", fonts: ["/F9 5 0 R"], extra: [
                "<< /Type /Font /Subtype /TrueType /BaseFont /AAAAAA+\(name) /FirstChar 32 /LastChar 126 "
                    + "/Widths [\(Array(repeating: "500", count: 95).joined(separator: " "))] /Encoding /WinAnsiEncoding "
                    + "/FontDescriptor << /Type /FontDescriptor /FontName /AAAAAA+\(name) /Flags 32 /ItalicAngle -12 /StemV 148 >> >>",
            ])
            return try run("some", on: try #require(PageUnderTest(data: data, page: 0))).font
        }
        #expect(try !font("HelveticaNeue-Italic").isBold)
        #expect(try !font("Georgia").isBold, "a plain name is a plain face")
        #expect(try font("HelveticaNeue-BoldItalic").isBold)
        #expect(try font("CIDFont+F2").isBold, "the stem is all there is to go on")
        let same = PDFFontEmbedder.Choice(
            postScriptName: "HelveticaNeue-Italic", displayName: "", familyName: "Helvetica Neue",
            isBold: false, isItalic: true, isFixedPitch: false
        )
        #expect(PDFFontEmbedder.Emphasis(for: try font("HelveticaNeue-Italic"), in: same) == .none)
    }

    @Test("A title in the middle of the page stays in the middle", arguments: ["Jo", "Alexandra Bartholomew"])
    func centredTitle(_ name: String) throws {
        // “Andrew Smith”, set to stand halfway across a page 440 wide.
        let probe = try #require(PageUnderTest(data: Self.page("BT /F2 20 Tf 0 340 Td (Andrew Smith) Tj ET"), page: 0))
        let width = try run("Andrew", on: probe).endpoint.x
        let before = Self.page("BT /F2 20 Tf \((440 - width) / 2) 340 Td (Andrew Smith) Tj ET "
            + "BT /F1 11 Tf 40 300 Td (A line at the margin, which stays at the margin.) Tj ET")
        let after = try edited(before, "Andrew", name)
        let title = try #require(after.lines.first { $0.text.contains(name) })
        #expect(abs(title.penCentre - 220) < 0.1, "its middle is at \(title.penCentre)")
        let margin = try edited(before, "margin,", "very edge of the page,")
        #expect(try abs(run("A line", on: margin).origin.x - 40) < 0.01)
    }

    // MARK: - What is one paragraph, and what is under it

    /// A résumé's worth of structure: a heading with a line under it, a title
    /// with a date across from it, and a list with hanging lines.
    ///
    /// The line under the heading is the way browsers draw one: a taller box
    /// seen through a slit. `extra` is drawn after everything else.
    private static func listing(extra: String = "", foot: Int = 60) -> Data {
        page("""
        BT /F2 11 Tf 1 0 0 1 40 360 Tm (Experience) Tj ET
        q 40 354 m 400 354 l 400 353 l 40 353 l W n 0.1 g 40 354 360 12 re 40 353 360 13 re f* Q
        BT /F2 10 Tf 1 0 0 1 40 338 Tm (Support Analyst) Tj 1 0 0 1 340 338 Tm (May 2024) Tj ET
        BT /F3 10 Tf 1 0 0 1 40 326 Tm (The Company) Tj ET
        BT /F1 10 Tf 1 0 0 1 41 312 Tm (\\225) Tj 1 0 0 1 50 312 Tm (Served as the first point of contact for people across the whole of the company,) Tj \
        1 0 0 1 50 300 Tm (from the first report through to the fix.) Tj ET
        BT /F1 10 Tf 1 0 0 1 41 286 Tm (\\225) Tj 1 0 0 1 50 286 Tm (Moved the name servers over without anyone noticing, which was the entire idea,) Tj \
        1 0 0 1 50 274 Tm (and wrote down how.) Tj ET
        BT /F2 11 Tf 1 0 0 1 40 254 Tm (Education) Tj ET
        q 40 248 m 400 248 l 400 247 l 40 247 l W n 0.1 g 40 248 360 12 re 40 247 360 13 re f* Q
        BT /F1 10 Tf 1 0 0 1 40 232 Tm (A degree in something else) Tj ET
        \(extra)
        BT /F1 8 Tf 1 0 0 1 200 \(foot) Tm (Page 1) Tj ET
        """)
    }

    @Test("An item of a list is a paragraph, and so is a heading")
    func listItems() throws {
        let page = try #require(PageUnderTest(data: Self.listing(), page: 0))
        let text = page.blocks.map(\.text)
        for whole in [
            "Experience", "Support Analyst", "The Company", "Education", "A degree in something else",
            "• Served as the first point of contact for people across the whole of the company, from the first report through to the fix.",
            "• Moved the name servers over without anyone noticing, which was the entire idea, and wrote down how.",
        ] { #expect(text.contains(whole), "no paragraph is “\(whole)” in \(text)") }
    }

    @Test("A line of prose that starts like a list isn’t one", arguments: ["1999. After that the", "- which nobody had"])
    func proseLikeALists(_ start: String) throws {
        let page = try #require(PageUnderTest(data: Self.page("""
        BT /F1 12 Tf 14 TL 40 340 Td (The committee was founded by its first members in the spring of that year, or) Tj \
        T* (\(start) rules were written down and voted on by all of them) Tj T* (at the next meeting.) Tj ET
        """), page: 0))
        #expect(page.blocks.count == 1, "split into \(page.blocks.map(\.text))")
    }

    /// The page after a paragraph is retyped, with what is under it moved the
    /// way the session moves it.
    private func reflowed(_ data: Data, _ old: String, _ new: String) throws -> (page: PageUnderTest, data: Data, flow: PDFPageFlow?) {
        let page = try #require(PageUnderTest(data: data, page: 0))
        let block = try #require(page.blocks.first { $0.text.contains(old) })
        let text = PDFStyledText(block).retyped(as: block.text.replacingOccurrences(of: old, with: new))
        let fallback = PDFFontFallback(for: block, in: page.model)
        let frame = PDFReflow.frame(for: block, styled: text, among: page.blocks, on: page.model.cropBox, fallback: fallback)
        let plan = try #require(try PDFReflow.plan(for: block, styled: text, frame: frame, fallback: fallback))
        let flow = PDFPageFlow(for: plan.setter, among: page.blocks, in: page.model)
        var edit = PDFTextRewriter.PageEdit(page: page.page, model: page.model, rewrites: [plan] + (try flow?.plans() ?? []))
        edit.flow = flow
        let out = try PDFTextRewriter.apply([edit], file: page.file).data
        return (try #require(PageUnderTest(data: out, page: 0)), out, flow)
    }

    private static let more = "from the first report through to the fix, and for some time after that as well, whenever there was"

    @Test("A paragraph that gains a line moves the rest of the column down, and not the foot of the page")
    func makesRoom() throws {
        let before = Self.listing()
        let (after, data, flow) = try reflowed(before, "from the first report through to the fix", Self.more)
        let drop = try #require(flow).drop
        #expect(abs(drop - 12) < 0.01)
        for (word, y) in [("Moved", 286.0), ("and wrote", 274), ("Education", 254), ("A degree", 232)] {
            let at = try run(word, on: after).origin.y
            #expect(abs(at - (y - 12)) < 0.05, "“\(word)” is at \(at)")
        }
        for (word, y) in [("Experience", 360.0), ("Support", 338), ("May", 338), ("Page 1", 60)] {
            let at = try run(word, on: after).origin.y
            #expect(abs(at - y) < 0.05, "“\(word)” moved to \(at)")
        }
        // The line under the heading went with it, slit and all, and left
        // nothing where it was.
        let was = try #require(RenderedPage(data: before, page: 0)), now = try #require(RenderedPage(data: data, page: 0))
        let there = CGRect(x: 300, y: 246.5, width: 80, height: 2)
        #expect(was.ink(in: there) > 50 && now.ink(in: there) == 0)
        #expect(now.ink(in: there.offsetBy(dx: 0, dy: -12)) == was.ink(in: there), "the line under the heading was lost")
        #expect(now.ink(in: CGRect(x: 300, y: 352.5, width: 80, height: 2)) == was.ink(in: CGRect(x: 300, y: 352.5, width: 80, height: 2)))
    }

    @Test("A paragraph that loses a line closes up behind it, and gaining it back undoes that")
    func closesUp() throws {
        let (after, data, flow) = try reflowed(Self.listing(), " from the first report through to the fix.", "")
        let drop = try #require(flow).drop, up = try run("Education", on: after).origin.y
        #expect(abs(drop + 12) < 0.01 && abs(up - 266) < 0.05)
        let (again, _, _) = try reflowed(data, "company,", "company, from the first report through to the fix.")
        let down = try run("Education", on: again).origin.y
        #expect(abs(down - 254) < 0.05)
        // From one line back to two, and the second still hangs.
        let second = try #require(again.lines.first { $0.text.contains("through to the fix") })
        #expect(abs(second.penLeft - 50) < 0.05, "the second line starts at \(second.penLeft)")
    }

    @Test("Pictures and drawings go with the text they are among")
    func movesDrawings() throws {
        // A round bullet drawn as four curves, and an upright bar, both beside
        // the last paragraph.
        let dot = "0 0 0.8 rg 34 234 m 36 234 37 235 37 236 c 37 238 36 239 34 239 c 32 239 31 238 31 236 c 31 235 32 234 34 234 c f"
        let (_, data, flow) = try reflowed(Self.listing(extra: dot), "from the first report through to the fix", Self.more)
        let graphics = try #require(flow).graphics
        #expect(graphics.count == 1)
        let now = try #require(RenderedPage(data: data, page: 0))
        #expect(now.ink(in: CGRect(x: 30, y: 233, width: 8, height: 7)) == 0)
        #expect(now.ink(in: CGRect(x: 30, y: 221, width: 8, height: 7)) > 40)
    }

    @Test("Nothing moves where it isn’t plain what should", arguments: [
        ("a frame round part of it", "1 w 30 220 m 30 320 l 410 320 l 410 220 l h S", 60),
        ("an upright between columns", "1 w 230 225 m 230 295 l S", 60),
        ("no room at the bottom", "BT /F1 10 Tf 12 TL 40 220 Td " + String(repeating: "(more text on the page) Tj T* ", count: 17) + "ET", 4),
    ])
    func leavesAlone(_ what: String, _ extra: String, _ foot: Int) throws {
        let (after, _, flow) = try reflowed(Self.listing(extra: extra, foot: foot), "from the first report through to the fix", Self.more)
        #expect(flow == nil, "\(what): something was moved")
        let at = try run("Education", on: after).origin.y
        #expect(abs(at - 254) < 0.05)
    }

    /// What a text view is told to do has to be what the file will say.
    @Test("The lines shown while typing are the lines written")
    func shownIsWritten() throws {
        let page = try #require(PageUnderTest(data: Self.page("""
        BT /F1 10 Tf 1 0 0 1 41 312 Tm (\\225) Tj 1 0 0 1 50 312 Tm (Served as the first point of contact for people across the whole of the company,) Tj \
        1 0 0 1 50 299 Tm (from the first report through to the fix.) Tj ET
        """), page: 0))
        let block = try #require(page.blocks.first { $0.text.contains("Served") })
        let text = PDFStyledText(block).retyped(as: block.text.replacingOccurrences(of: "from the first report through to the fix", with: Self.more))
        let plan = try #require(try PDFReflow.plan(for: block, styled: text))
        let shown = try #require(plan.setter.shown)
        let after = try #require(PageUnderTest(data: page.applying(.rewrite(plan)), page: 0))
        let letters = Array(text.string)
        #expect(shown.count == 3 && shown[0].origin.x < shown[1].origin.x, "the second line hangs under the first word")
        for line in shown {
            let words = String(letters[line.characters]).trimmingCharacters(in: .whitespaces)
            let written = try #require(after.lines.first { $0.text.trimmingCharacters(in: .whitespaces) == words }, "“\(words)” isn't a line")
            #expect(abs(written.penLeft - line.origin.x) < 0.05 && abs(written.origin.y - line.origin.y) < 0.05)
            #expect(abs(written.penRight - line.origin.x - line.width) < 0.05)
        }
        // And the page's own gap after the bullet.
        #expect(block.gaps.values.contains { $0 > 3 })
    }

    // MARK: - Every edit, at every word

    /// Hand-picked edits missed two that lost a word: one typed over the first
    /// word of a line after a break, and one typed in front of it. So all of
    /// them are made, everywhere, and what is asked is only that every letter
    /// that should be on the page is, once, at the weight it was.
    @Test("No edit at any word loses, repeats or lightens a letter", arguments: [
        "replace", "delete", "before", "after", "first letter", "last letter", "break", "join",
    ])
    func everyEdit(_ kind: String) throws {
        for (name, data) in [("résumé", Self.resume()), ("mixed", Self.mixed)] + Corpus.editable.filter({ !$0.isDamaged }).map({ ($0.name, $0.data) }) {
            let page = try #require(PageUnderTest(data: data, page: 0))
            for block in page.blocks {
                let elements = PDFStyledText(block).elements, runs = block.allRuns
                let fallback = PDFFontFallback(for: block, in: page.model)
                var words: [Range<Int>] = [], index = 0
                while index < elements.count {
                    var end = index
                    while end < elements.count, !elements[end].character.isWhitespace { end += 1 }
                    if end > index { words.append(index ..< end) }
                    index = max(end, index + 1)
                }
                for word in words {
                    var typed = elements.map { (character: $0.character, run: $0.run, change: $0.change) }
                    func letters(_ text: String, like index: Int) -> [(character: Character, run: Int, change: PDFStyleChange)] {
                        text.map { ($0, elements[index].run, PDFStyleChange()) }
                    }
                    switch kind {
                    case "replace": typed.replaceSubrange(word, with: letters("Jazzy", like: word.lowerBound))
                    case "delete": typed.removeSubrange(word)
                    case "before": typed.insert(contentsOf: letters("quite ", like: word.lowerBound), at: word.lowerBound)
                    case "after": typed.insert(contentsOf: letters("ings", like: word.upperBound - 1), at: word.upperBound)
                    case "first letter": typed.replaceSubrange(word.lowerBound ... word.lowerBound, with: letters("Z", like: word.lowerBound))
                    case "last letter": typed.remove(at: word.upperBound - 1)
                    case "break": typed.insert(contentsOf: letters("\n", like: word.lowerBound), at: word.lowerBound)
                    default:
                        guard word.lowerBound > 0 else { continue }
                        typed.remove(at: word.lowerBound - 1)
                    }
                    guard typed.contains(where: { !$0.character.isWhitespace }) else { continue }
                    let text = PDFStyledText(typed, over: block)
                    let frame = PDFReflow.frame(
                        for: block, styled: text, among: page.blocks, on: page.model.cropBox, fallback: fallback
                    )
                    let setter = try PDFParagraphSetter(text, in: block, frame: frame, fallback: fallback)
                    func ink(_ text: String) -> [Character] { text.filter { !$0.isWhitespace } }

                    let place = "\(name): \(kind) at “\(String(elements[word].map(\.character)))”"
                    #expect(ink(setter.lines.map(setter.text(of:)).joined()) == ink(text.string), "\(place) isn't laid out whole")

                    let (drawn, emptied) = setter.pieces()
                    let changed = Set(emptied.map(\.id)).union(drawn.map(\.run.id))
                    let left = runs.filter { !changed.contains($0.id) }
                    #expect(
                        ink(drawn.map(\.text).joined() + left.map(\.text).joined()).sorted() == ink(text.string).sorted(),
                        "\(place) isn't drawn whole"
                    )
                    let heavy = drawn.filter {
                        $0.emphasis.isThickened || $0.font?.isBold ?? ($0.reusing ?? $0.run.font).isBold
                    }.reduce(0) { $0 + ink($1.text).count } + left.filter(\.font.isBold).reduce(0) { $0 + ink($1.text).count }
                    let wanted = text.elements.filter { !$0.character.isWhitespace && runs[$0.run].font.isBold }.count
                    #expect(heavy == wanted, "\(place) changed what is bold")
                }
            }
        }
    }
}
