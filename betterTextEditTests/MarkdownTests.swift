import AppKit
import Foundation
import Testing

private typealias Kind = MarkdownDocument.Kind

private func words(_ text: AttributedString) -> String { String(text.characters) }

@Suite("Reading Markdown")
struct MarkdownParsingTests {
    private func kinds(_ source: String) -> [Kind] { MarkdownDocument(parsing: source).blocks.map(\.kind) }

    @Test("Headings are found however they're spelled, with their lines and links")
    func headings() {
        let document = MarkdownDocument(parsing: "Title\n===\n\ntext\n\n## A *Second* One!\n\n## A Second One\n")
        #expect(document.headings.map(\.title) == ["Title", "A Second One!", "A Second One"])
        #expect(document.headings.map(\.level) == [1, 2, 2])
        #expect(document.headings.map(\.line) == [1, 6, 8])
        #expect(document.headings.map(\.slug) == ["title", "a-second-one", "a-second-one-1"])
    }

    @Test("Lists nest, keep their numbers, and hold more than one paragraph")
    func lists() throws {
        let blocks = kinds("3. three\n   - inner\n     - deeper\n4. four\n\n   more\n")
        guard case let .list(ordered, items) = try #require(blocks.first) else { Issue.record("not a list"); return }
        #expect(ordered)
        #expect(items.map(\.number) == [3, 4])
        #expect(items[1].blocks.count == 2)
        guard case let .list(_, inner) = try #require(items[0].blocks.last).kind,
              case let .list(_, deepest) = try #require(inner[0].blocks.last).kind,
              case let .paragraph(text) = deepest[0].blocks[0].kind
        else { Issue.record("the nesting was lost"); return }
        #expect(words(text) == "deeper")
    }

    @Test("Task items know their state, and lose the brackets")
    func tasks() throws {
        guard case let .list(_, items) = try #require(kinds("- [ ] open\n- [x] done **now**\n- [link](x) plain\n- [ ]\n").first)
        else { Issue.record("not a list"); return }
        #expect(items.prefix(3).map(\.isDone) == [false, true, nil])
        guard case let .paragraph(text) = items[1].blocks[0].kind else { Issue.record("no text"); return }
        #expect(words(text) == "done now")
    }

    @Test("Ticking a box changes that box and nothing else")
    func toggling() {
        let source = "# T\n\n- [ ] a [x]\n> 1. [X] b\n\n- not one\n"
        #expect(MarkdownDocument.togglingTask(onLine: 3, in: source) == "# T\n\n- [x] a [x]\n> 1. [X] b\n\n- not one\n")
        #expect(MarkdownDocument.togglingTask(onLine: 4, in: source) == "# T\n\n- [ ] a [x]\n> 1. [ ] b\n\n- not one\n")
        #expect(MarkdownDocument.togglingTask(onLine: 6, in: source) == nil)
        #expect(MarkdownDocument.togglingTask(onLine: 99, in: source) == nil)
    }

    @Test("Every task's line is one that can be ticked")
    func taskLines() throws {
        let source = "---\ntitle: x\n---\n\n- [ ] one\n  - [x] two\n\n> - [ ] three\n"
        func lines(_ blocks: [MarkdownDocument.Block]) -> [Int] {
            blocks.flatMap { block -> [Int] in
                switch block.kind {
                case let .list(_, items): items.flatMap { ($0.isDone == nil ? [] : [$0.line]) + lines($0.blocks) }
                case let .quote(children): lines(children)
                default: []
                }
            }
        }
        let found = lines(MarkdownDocument(parsing: source).blocks)
        #expect(found == [5, 6, 8])
        for line in found { #expect(MarkdownDocument.togglingTask(onLine: line, in: source) != nil) }
    }

    @Test("Empty cells and empty rows keep their places")
    func tables() throws {
        let blocks = kinds("| a | b |\n|:-:|--:|\n|  | 2 |\n|  |  |\n| 3 |  |\n")
        guard case let .table(columns, header, rows) = try #require(blocks.first) else { Issue.record("not a table"); return }
        #expect(columns == [.center, .right])
        #expect(header.map(words) == ["a", "b"])
        #expect(rows.map { $0.map(words) } == [["", "2"], ["", ""], ["3", ""]])
    }

    @Test("Front matter is metadata, but a rule at the top is a rule")
    func frontMatter() {
        let document = MarkdownDocument(parsing: "---\ntitle: Hello\ndate: today\n---\n\n# Heading\n")
        #expect(document.blocks.first?.kind == .frontMatter("title: Hello\ndate: today"))
        #expect(document.headings.map(\.line) == [6])
        #expect(kinds("---\n\nJust text\n\n---\n").first == .rule)
    }

    @Test("Footnotes are raised in the text and kept apart below it")
    func footnotes() {
        let blocks = kinds("One[^1] and two[^note].\n\n[^1]: Short\n[^note]: A *longer* one\n\n`[^1]`\n")
        guard blocks.count == 4,
              case let .paragraph(text) = blocks[0], case let .footnote(first, short) = blocks[1],
              case let .footnote(second, long) = blocks[2], case let .paragraph(code) = blocks[3]
        else { Issue.record("read as \(blocks)"); return }
        #expect(words(text) == "One¹ and two⁽note⁾.")
        #expect([first, second] == ["1", "note"])
        #expect(words(short) == "Short")
        #expect(words(long) == "A longer one")
        #expect(words(code) == "[^1]")
    }

    @Test("Code keeps its text and language, and hides what's in it")
    func code() {
        let document = MarkdownDocument(parsing: "```swift title\n# not a heading\n\n[^1]: no\n```\n\n~~~\n```\n~~~\n")
        #expect(document.headings.isEmpty)
        #expect(document.blocks.map(\.kind) == [
            .code(language: "swift title", text: "# not a heading\n\n[^1]: no"), .code(language: "", text: "```"),
        ])
    }

    @Test("Pictures come out of the text, from Markdown and from HTML")
    func pictures() throws {
        guard case let .paragraph(text) = try #require(kinds("See ![a cat](cat.png) and <img src='dog.png' alt=\"dog\"> <kbd>K</kbd><br>end").first)
        else { Issue.record("not a paragraph"); return }
        let pieces = text.markdownPieces
        #expect(pieces.contains(.image(try #require(URL(string: "cat.png")), alt: "a cat")))
        #expect(pieces.contains(.image(try #require(URL(string: "dog.png")), alt: "dog")))
        guard case let .text(last) = try #require(pieces.last) else { Issue.record("no text"); return }
        #expect(words(last) == " K\nend")
        #expect(MarkdownHTMLTag.text(in: "<!-- no -->\n<p align=\"center\">A &amp; B</p>") == "A & B")
    }

    @Test("Words are counted in prose, not in code or metadata")
    func counting() {
        #expect(MarkdownDocument(parsing: "---\na: b c d\n---\n\n# Two words\n\n- three *more* here\n\n```\nnot these\n```\n").wordCount == 5)
        #expect(MarkdownDocument(parsing: "").wordCount == 0)
    }

    @Test("Links to files resolve beside the document, and web links don't")
    func localFiles() throws {
        let folder = URL(fileURLWithPath: "/tmp/notes", isDirectory: true)
        func resolve(_ link: String) throws -> String? {
            MarkdownDocument.localFile(for: try #require(URL(string: link)), in: folder)?.path
        }
        #expect(try resolve("other%20file.md#part") == "/tmp/notes/other file.md")
        #expect(try resolve("../up.png") == "/tmp/up.png")
        #expect(try resolve("https://example.com/a.md") == nil)
        #expect(try resolve("#heading") == nil)
    }

    @Test("A long document is read quickly enough to keep up with")
    func speed() {
        let section = "## Heading\n\nSome *text* with `code` and a [link](http://x.y).\n\n- a\n  - b\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n"
        let clock = ContinuousClock()
        var document = MarkdownDocument()
        let time = clock.measure { document = MarkdownDocument(parsing: String(repeating: section, count: 1000)) }
        #expect(document.headings.count == 1000)
        #expect(time < .seconds(4), "took \(time)")
    }
}

@Suite("Markdown as HTML")
struct MarkdownHTMLTests {
    private func html(_ source: String) -> String { MarkdownHTML.body(MarkdownDocument(parsing: source)) }

    @Test("Each kind of block has its element")
    func blocks() {
        #expect(html("# A *b*\n\ntext & <more>") .hasPrefix("<h1 id=\"a-b\">A <em>b</em></h1>\n<p>text &amp; "))
        #expect(html("1. a\n   - b") == "<ol>\n<li>a\n<ul>\n<li>b</li>\n</ul></li>\n</ol>")
        #expect(html("- [x] a") == "<ul>\n<li class=\"task\"><input type=\"checkbox\" disabled checked> a</li>\n</ul>")
        #expect(html("> q") == "<blockquote>\n<p>q</p>\n</blockquote>")
        #expect(html("```c\na < b\n```") == "<pre><code class=\"language-c\">a &lt; b</code></pre>")
        #expect(html("[a](b.md \"t\") ![p](i.png)") == "<p><a href=\"b.md\">a</a> <img src=\"i.png\" alt=\"p\"></p>")
        #expect(html("| a |\n|--:|\n| 1 |").contains("<td style=\"text-align: right\">1</td>"))
    }

    @Test("The page is titled by its first heading, safely")
    func page() {
        let page = MarkdownHTML.page(MarkdownDocument(parsing: "# A < B\n"), title: "file")
        #expect(page.contains("<title>A &lt; B</title>"))
        #expect(MarkdownHTML.page(MarkdownDocument(parsing: "x"), title: "file").contains("<title>file</title>"))
    }
}

@MainActor
@Suite("Markdown as formatted text")
struct MarkdownRichTextTests {
    private func attributed(_ source: String, directory: URL? = nil) -> NSAttributedString {
        MarkdownRichText.attributed(MarkdownDocument(parsing: source), directory: directory, width: 468)
    }

    private func style(of text: String, in attributed: NSAttributedString) throws -> NSParagraphStyle {
        let range = (attributed.string as NSString).range(of: text)
        try #require(range.location != NSNotFound, "“\(text)” isn’t there")
        return try #require(attributed.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)
    }

    @Test("No Markdown is left showing")
    func noSyntax() {
        let text = attributed("# Title\n\n**bold** and `code` and ~~gone~~ [link](https://x.y)\n\n> quote\n\n- [ ] task\n\n---\n").string
        for mark in ["#", "**", "`", "~~", "](", ">", "[ ]", "---"] { #expect(!text.contains(mark), "found \(mark)") }
        #expect(text.contains("☐\ttask"))
    }

    @Test("Headings, lists and tables are the real thing")
    func structure() throws {
        let text = attributed("## Head\n\n1. one\n   - inner\n2. two\n\n| a | b |\n|---|--:|\n| 1 | 2 |\n")
        #expect(try style(of: "Head", in: text).headerLevel == 2)
        #expect(try style(of: "one", in: text).textLists.count == 1)
        #expect(try style(of: "inner", in: text).textLists.count == 2)
        #expect(try style(of: "one", in: text).textLists[0] === style(of: "two", in: text).textLists[0])
        #expect(text.string.contains("\t2.\ttwo"))
        let cell = try style(of: "2", in: attributed("| a | b |\n|---|--:|\n| 1 | 2 |\n"))
        #expect((cell.textBlocks.last as? NSTextTableBlock)?.startingColumn == 1)
        #expect(cell.alignment == .right)
    }

    @Test("Pictures beside the document are put in, and missing ones are named")
    func pictures() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 936, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("a b.png"))

        let text = attributed("![x](a%20b.png)\n\n![lost cat](nope.png)", directory: folder)
        let attachment = try #require(text.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        #expect(attachment.bounds.width == 468)
        #expect(attachment.bounds.height == 50)
        #expect(text.string.contains("lost cat"))
    }

    @Test("What goes out as formatted text comes back as the same Markdown")
    func roundTrip() {
        let source = "# Title\n\nSome **bold**, *italic* and `code`.\n\n> Said\n>\n> twice\n\n## Part\n\n- one\n  - two\n- three\n\n1. a\n   - inner\n2. b\n\n- [ ] do\n- [x] done\n  - [ ] more\n\n| x | y |\n| --- | --- |\n| 1 | 2 |\n\n```\nlet a = 1\nlet b = 2\n```\n"
        #expect(RichTextMarkdown.convert(attributed(source)) == source)
    }

    @Test("A Word document made from Markdown reads back with its structure")
    func word() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".docx")
        defer { try? FileManager.default.removeItem(at: file) }
        let text = attributed("# Title\n\nHello [there](https://example.com).\n\n1. one\n2. two\n\n> said\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```\ncode\n```\n")
        try DocxWriter.write(text, to: file, layout: PageLayout(), documentAttributes: [:], carryingPartsFrom: nil)

        let read = try DocxReader.read(file).text
        #expect(try style(of: "Title", in: read).headerLevel == 1)
        #expect(try style(of: "one", in: read).textLists.count == 1)
        #expect(try style(of: "1", in: read).textBlocks.isEmpty == false || read.string.contains("1.\tone"))
        let link = (read.string as NSString).range(of: "there")
        #expect("\(read.attribute(.link, at: link.location, effectiveRange: nil) ?? "")".hasPrefix("https://example.com"))
        for word in ["said", "code"] { #expect(read.string.contains(word)) }
    }

    @Test("A picture takes its own height on a page laid out like Word")
    func pictureHeight() throws {
        let text = NSMutableAttributedString(string: "above\n", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: NSSize(width: 100, height: 90), flipped: false) { _ in true }
        attachment.bounds = NSRect(x: 0, y: 0, width: 100, height: 90)
        text.append(NSAttributedString(attachment: attachment))
        text.append(NSAttributedString(string: "\nbelow", attributes: [.font: NSFont.systemFont(ofSize: 12)]))

        let storage = NSTextStorage(attributedString: text)
        let manager = WordLayoutManager()
        manager.usesWordMetrics = true
        let container = NSTextContainer(size: NSSize(width: 400, height: 10000))
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let picture = manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: 6), effectiveRange: nil)
        #expect(picture.height >= 90)
    }

    @Test("A printed page has room for the whole of the last line", arguments: [true, false], ["", "\n"])
    func lastLine(wordMetrics: Bool, ending: String) throws {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 10
        let text = NSAttributedString(string: "first\nthe very end" + ending, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .paragraphStyle: style,
        ])
        var layout = PageLayout()
        layout.usesWordMetrics = wordMetrics
        let operation = PDFExporter.operation(for: text, layout: layout, printInfo: PDFExporter.printInfo(for: layout))
        let view = try #require(operation.view as? NSTextView)
        let manager = try #require(view.layoutManager)
        let last = manager.glyphIndexForCharacter(at: ("first\nthe very end" as NSString).length - 1)
        let foot = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).minY + manager.defaultLineHeight(for: .systemFont(ofSize: 12))
        #expect(view.frame.height >= foot - 1, "the page stops at \(view.frame.height), the line at \(foot)")
    }
}
