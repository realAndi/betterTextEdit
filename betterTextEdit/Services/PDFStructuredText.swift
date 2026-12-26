import AppKit
import CoreGraphics
import Foundation

/// Reading a PDF out as a document rather than as a wall of words.
///
/// Extracting text from a PDF is easy and nearly useless: PDFKit will hand back
/// every character on a page in a few lines of code, and what comes out has no
/// headings, no lists, and no paragraphs — because none of those are in the
/// file. A PDF records glyphs at points. A heading is a line somebody set
/// larger; a bullet is a character somebody typed with the rest of the item
/// indented past it. The structure is real, and it is in the geometry rather
/// than in any tag.
///
/// So the classification here is geometric and nothing else. No font names are
/// consulted — "Helvetica-Bold" says nothing, since a body face can be bold and
/// a heading face can be light — and no `/StructTreeRoot` is read, because the
/// files that carry one are the files that need this least. What is read is the
/// same paragraph model the editor puts on screen: sizes against the page's own
/// prevailing size, markers at the head of a paragraph, and the hanging indent
/// that tells a list item from a sentence that begins with a dash.
///
/// Everything below the reading is a pure function of the block model, which is
/// what makes three output formats one feature rather than three. Markdown,
/// Rich Text and plain text disagree about how to spell a heading and agree
/// entirely about what one is.
enum PDFStructuredText {
    // MARK: - What a paragraph turned out to be

    /// The kinds of thing a document is made of, as far as geometry can tell.
    enum Kind: Equatable {
        /// Levels run from 1, and stop at three: past that the distinctions are
        /// being made by a hundredth of a point rather than by a writer.
        case heading(level: Int)
        case bullet
        /// The number as the page states it, not a position in a run — a list
        /// that starts at seven because it carried over from the page before
        /// starts at seven here.
        case numbered(Int)
        case body
        /// Where one page stopped and the next began. Carries no text: it is a
        /// place rather than a thing.
        case pageBreak
    }

    /// One classified piece of a document.
    struct Block: Equatable {
        var kind: Kind
        /// The words, with any list marker taken off — the marker is the kind,
        /// and leaving it in the text would set it twice in every format that
        /// spells one itself.
        var text: String
        /// Which page it came off, counting from zero. A page break carries the
        /// number of the page it opens.
        var page: Int
    }

    /// One page's paragraphs, ready to be classified against the rest of the
    /// document.
    struct Page {
        var number: Int
        var paragraphs: [PDFTextBlock]
    }

    // MARK: - Reading a document

    /// Reads a whole file into classified blocks, in reading order.
    static func read(_ file: PDFFile) -> [Block] {
        var pages: [Page] = []
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            pages.append(Page(
                number: index,
                paragraphs: paragraphs(of: PDFTextReader.read(page: page, in: file))
            ))
        }
        return read(pages)
    }

    /// The same, for pages already read.
    ///
    /// Heading levels are settled across the whole document rather than a page
    /// at a time. Whether a paragraph *is* a heading is a local question — it
    /// is bigger than the text around it — but which level it is only means
    /// anything against the other headings, and a document whose second-level
    /// heading became a first-level one on the page that happened to carry no
    /// title would be an outline nobody could follow.
    static func read(_ pages: [Page]) -> [Block] {
        var sizes: Set<CGFloat> = []
        for page in pages {
            guard let body = bodySize(of: page.paragraphs) else { continue }
            for block in page.paragraphs where isHeading(block, over: body) {
                sizes.insert(rounded(block.renderedSize))
            }
        }
        let ranked = Array(sizes.sorted(by: >).prefix(headingLevels))

        var out: [Block] = []
        for page in pages {
            let body = bodySize(of: page.paragraphs)
            // Held back until the page turns out to have something on it. A
            // blank page — the back of a duplexed sheet, a separator — is not a
            // break in the reading, and two breaks running would read as one
            // empty page's worth of nothing.
            var pending = !out.isEmpty
            for block in page.paragraphs {
                let pieces = classify(block, body: body, ranked: ranked, page: page.number)
                guard !pieces.isEmpty else { continue }
                if pending {
                    out.append(Block(kind: .pageBreak, text: "", page: page.number))
                    pending = false
                }
                out.append(contentsOf: pieces)
            }
        }
        return out
    }

    // MARK: - What a page offers

    /// The paragraphs of one page an export reads, in reading order.
    ///
    /// Two things, and the second is the reason this is not simply
    /// `PDFReplace.blocks(of:)`. The ink is what the editor offers — text the
    /// engine can read back to characters and would let you retype. Under a
    /// scan there is also the invisible layer, which is real text: it is what
    /// ⌘F searches and what a drag selects, and an export that left it out
    /// would hand back an empty document for every scanned page in the file.
    ///
    /// The layer is never exported over ink that is itself being exported. A
    /// page can carry both — this engine's own `PDFOCRWriter` declines to write
    /// a recognized line over drawn words for exactly the same reason, and a
    /// layer written by something else has no such scruple — and a page whose
    /// words came out twice is the one failure of an export nobody would think
    /// to check for, because both copies read correctly.
    ///
    /// Note which way round the test runs. It is the *exported* ink that
    /// suppresses a hidden paragraph, not every visible glyph on the page: a
    /// scan stamped in a font that states no way back from its own codes has
    /// text the editor will not offer, and there the invisible layer is the
    /// only readable copy there is.
    static func paragraphs(of model: PDFPageText) -> [PDFTextBlock] {
        let ink = PDFReplace.blocks(of: model)
        let hidden = layer(of: model, clearOf: ink)
        guard !hidden.isEmpty else { return ink }
        return ordered(ink + hidden)
    }

    /// How much of a hidden paragraph has to lie under exported ink for it to
    /// count as the same words twice.
    ///
    /// A share rather than containment, for the reason a link uses one: a
    /// recognizer's box and the box the glyphs actually drew are drawn to two
    /// different ideas of where a line stops, and boxes that merely graze each
    /// other are a paragraph beside another rather than a copy of it.
    ///
    /// The share is of everything the ink covers between it, not of the most
    /// any one paragraph covers. The two groupings need not agree on where a
    /// paragraph stops — a recognizer reading a row of table cells as one line
    /// is the ordinary case — and asked one block at a time, a hidden
    /// paragraph lying under four ink ones that each cover a quarter of it is
    /// covered by none of them.
    private static let covered: CGFloat = 0.5

    private static func layer(of model: PDFPageText, clearOf ink: [PDFTextBlock]) -> [PDFTextBlock] {
        // Mode 3 is the whole of what makes a layer, and a face that states no
        // way back from its own codes spells words nothing here can be held to
        // — which under a scan is not a stamp to work around but a layer not
        // worth reading.
        let runs = model.runs.filter {
            !$0.isVisible && $0.font.hasReliableUnicode && $0.text.contains { !$0.isWhitespace }
        }
        guard !runs.isEmpty else { return [] }

        return PDFTextBlocks.group(PDFTextLines.group(runs)).filter { block in
            let area = block.bounds.width * block.bounds.height
            guard area > 0 else { return true }
            let shared = ink
                .map { $0.bounds.intersection(block.bounds) }
                .filter { !$0.isNull && !$0.isEmpty }
            return union(of: shared) < area * covered
        }
    }

    /// The area these rectangles cover between them, overlap counted once.
    ///
    /// Summing the intersections would count a page's own overlapping
    /// paragraphs twice over and suppress a layer nothing is really under.
    /// Swept in columns rather than approximated: the boxes are one page's
    /// paragraphs, so there are tens of them and the sweep is not worth
    /// avoiding.
    private static func union(of rects: [CGRect]) -> CGFloat {
        guard !rects.isEmpty else { return 0 }
        let edges = Set(rects.flatMap { [$0.minX, $0.maxX] }).sorted()
        var total: CGFloat = 0

        for (left, right) in zip(edges, edges.dropFirst()) {
            let width = right - left
            guard width > 0 else { continue }
            let spans = rects
                .filter { $0.minX <= left && $0.maxX >= right }
                .map { (low: $0.minY, high: $0.maxY) }
                .sorted { $0.low < $1.low }

            var height: CGFloat = 0
            var open: (low: CGFloat, high: CGFloat)?
            for span in spans {
                if let current = open, span.low <= current.high {
                    open = (current.low, max(current.high, span.high))
                } else {
                    if let current = open { height += current.high - current.low }
                    open = span
                }
            }
            if let current = open { height += current.high - current.low }
            total += width * height
        }
        return total
    }

    /// Down the page, then across — the order `PDFTextBlocks` leaves its own
    /// grouping in, restated here because two orderings merged are not ordered.
    ///
    /// This is where a two-column page is read wrongly, and knowingly. A
    /// paragraph is placed by its first baseline, so two columns hand their
    /// paragraphs over interleaved — left, right, left, right — rather than one
    /// column and then the other. Guessing at columns from the gaps between
    /// paragraphs is a guess that is wrong on tables, on figure captions and on
    /// any page with a sidebar, and a wrong guess reorders sentences silently.
    /// So the order is the one the page's own geometry states, and a two-column
    /// document exports as the paragraphs it has in the order their tops occur.
    private static func ordered(_ blocks: [PDFTextBlock]) -> [PDFTextBlock] {
        blocks.sorted {
            abs($0.lines[0].origin.y - $1.lines[0].origin.y) > 1
                ? $0.lines[0].origin.y > $1.lines[0].origin.y
                : $0.lines[0].origin.x < $1.lines[0].origin.x
        }
    }

    // MARK: - Classifying one paragraph

    /// How much bigger than the page's own body text a paragraph has to be set
    /// to read as a heading. The same margin `RichTextMarkdown` holds a Word
    /// document to, so a report converted from either arrives with the same
    /// outline.
    private static let headingRatio: CGFloat = 1.12

    /// The most lines a heading may run to.
    ///
    /// A paragraph of prose set large is a pull quote, an epigraph, or a page
    /// of large print, and `#` in front of five wrapped lines is a heading
    /// whose text is an essay — visible in every table of contents built from
    /// the result.
    private static let headingLines = 2

    /// How many levels Markdown is given. Past three the distinctions are being
    /// drawn by half a point.
    private static let headingLevels = 3

    private static func classify(
        _ block: PDFTextBlock, body: CGFloat?, ranked: [CGFloat], page: Int
    ) -> [Block] {
        let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        // Size first. A numbered heading — "1. Introduction", set at eighteen
        // point over ten-point body — is a heading that happens to be numbered,
        // and reading it as a list item loses the section it opens.
        if let body, isHeading(block, over: body) {
            let rank = ranked.firstIndex(of: rounded(block.renderedSize)) ?? ranked.count
            return [Block(
                kind: .heading(level: min(rank + 1, headingLevels)),
                text: folded(text),
                page: page
            )]
        }
        if let items = items(of: block, page: page) { return items }
        if let item = item(of: text, in: block) {
            return [Block(kind: item.kind, text: folded(item.text), page: page)]
        }
        return [Block(kind: .body, text: text, page: page)]
    }

    private static func isHeading(_ block: PDFTextBlock, over body: CGFloat) -> Bool {
        block.lines.count <= headingLines
            && block.renderedSize >= body * headingRatio
            && block.text.contains { !$0.isWhitespace }
    }

    /// The size most of a page's text is set at, which is what a heading has to
    /// stand above.
    ///
    /// The commonest size across the lines rather than the average — the same
    /// answer the editor gives when it has to match new text to a page. A page
    /// of ten-point body under one twenty-four-point title is a ten-point page,
    /// and an average would put the bar somewhere between the two, where the
    /// title clears it and so does nothing else.
    ///
    /// Nil for a page with nothing to measure, and a page with no body size has
    /// no headings: there is nothing for a size to be above.
    static func bodySize(of blocks: [PDFTextBlock]) -> CGFloat? {
        var counts: [CGFloat: Int] = [:]
        for block in blocks {
            let size = rounded(block.renderedSize)
            guard size >= 4, size <= 48 else { continue }
            counts[size, default: 0] += block.lines.count
        }
        // Ties go to the smaller size, so the answer is the same twice running
        // over a dictionary that comes back in no order at all.
        return counts.max { left, right in
            left.value != right.value ? left.value < right.value : left.key > right.key
        }?.key
    }

    /// Half a point is as fine a distinction as anyone sets text by, and
    /// rounding is what stops one paragraph at 9.97 counting against another at
    /// 10.
    private static func rounded(_ size: CGFloat) -> CGFloat { (size * 2).rounded() / 2 }

    // MARK: - Lists

    /// The characters a page might set a list with.
    ///
    /// Deliberately short. An asterisk is a footnote as often as a bullet and a
    /// middle dot is a separator, and a paragraph wrongly made into a list item
    /// loses its first character to a marker nobody typed.
    private static let bullets: Set<Character> = ["\u{2022}", "\u{2023}", "\u{25AA}", "\u{25AB}", "\u{25E6}", "-", "\u{2013}", "\u{2014}"]

    /// The most digits a list number may have.
    ///
    /// Three, which reaches a list of 999 items and stops at the shape that
    /// actually goes wrong: a paragraph opening "1968. The year the works
    /// closed" is a sentence about a year, and every four-digit one of them is.
    private static let numberDigits = 3

    /// How far the first line has to hang left of the body, in ems, for a
    /// wrapped paragraph to be a list item.
    private static let hang: CGFloat = 0.25

    /// A paragraph the page set as several items rather than as one.
    ///
    /// A list of one-line items states no hanging indent to hang from: lines at
    /// one leading agreeing on their left edge are exactly what a paragraph
    /// looks like, so the grouper — rightly, on the evidence it has — stacks
    /// them into one. What tells them apart is the markers, one to a line, all
    /// the way down; prose opens with a marker once at most.
    ///
    /// Every line, rather than most of them. A line without one is a wrap, and
    /// a paragraph cut at a wrap loses a sentence across the break — which is
    /// worse than the list this declines to see.
    private static func items(of block: PDFTextBlock, page: Int) -> [Block]? {
        guard block.lines.count > 1 else { return nil }

        var out: [Block] = []
        for line in block.lines {
            guard let found = marker(of: line.text.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }
            out.append(Block(kind: found.kind, text: found.text, page: page))
        }
        return out
    }

    private static func item(of text: String, in block: PDFTextBlock) -> (kind: Kind, text: String)? {
        guard let found = marker(of: text) else { return nil }

        // A marker is enough on a paragraph of one line, because a paragraph of
        // one line states no indent to hang: its own left edge is the body's.
        // A wrapped one states both, and has to hang — a marker whose
        // continuation lines come back flush underneath it is not laid out as a
        // list, and prose that opens with a dash or a number is exactly what
        // that looks like.
        if block.lines.count > 1, block.frame.firstLineIndent > -block.renderedSize * hang {
            return nil
        }
        return found
    }

    /// The marker a paragraph opens with, and what is left after it.
    ///
    /// The space after the marker is required. "•" and "-" both occur inside
    /// words and at the head of them, and a marker with the text jammed against
    /// it is a hyphen.
    static func marker(of text: String) -> (kind: Kind, text: String)? {
        var rest = Substring(text)
        guard let first = rest.first else { return nil }

        if bullets.contains(first) {
            guard let text = body(after: rest.dropFirst()) else { return nil }
            return (.bullet, text)
        }

        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= numberDigits, let number = Int(digits) else { return nil }
        rest = rest.dropFirst(digits.count)
        guard let punctuation = rest.first, punctuation == "." || punctuation == ")" else { return nil }
        guard let text = body(after: rest.dropFirst()) else { return nil }
        return (.numbered(number), text)
    }

    /// What follows a marker, once the space between them is gone. Nil where
    /// there was no space, or nothing after it.
    private static func body(after rest: Substring) -> String? {
        guard let next = rest.first, next == " " || next == "\t" else { return nil }
        let out = rest.drop { $0 == " " || $0 == "\t" }
        return out.isEmpty ? nil : String(out)
    }

    /// A paragraph's own line breaks, folded away.
    ///
    /// Heading and list markup is line-oriented in all three of these formats:
    /// a break inside one ends it, and what stood after the break becomes a
    /// paragraph of its own outside the list. Body text keeps its breaks, which
    /// is where a writer's meant break — an address, a signature block — lives.
    private static func folded(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func isItem(_ kind: Kind) -> Bool {
        switch kind {
        case .bullet, .numbered: true
        default: false
        }
    }

    // MARK: - Markdown

    /// The document as Markdown.
    ///
    /// Blocks are separated by a blank line and a run of list items is not:
    /// consecutive items on consecutive lines are a tight list, and one item
    /// per paragraph is the loose kind, which renders every bullet with the
    /// spacing of a chapter.
    static func markdown(_ blocks: [Block]) -> String {
        joined(blocks) { block in
            let line: String = switch block.kind {
            case let .heading(level): String(repeating: "#", count: level) + " " + block.text
            case .bullet: "- " + block.text
            case let .numbered(number): "\(number). " + block.text
            case .body: escaped(block.text)
            // A blank line stands on either side of it, so it is a rule rather
            // than the underline that would make a heading of the paragraph
            // above.
            case .pageBreak: "---"
            }
            return line
        }
    }

    /// A body paragraph whose first character Markdown would otherwise read as
    /// markup.
    ///
    /// The paragraphs this matters for are precisely the ones the classifier
    /// turned down: a paragraph opening with a dash whose continuation did not
    /// hang is prose, and emitting it as it stands would put it straight back
    /// into the list this refused to make of it.
    private static func escaped(_ text: String) -> String {
        guard let first = text.first else { return text }
        if starters.contains(first) { return "\\" + text }

        let digits = text.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return text }
        let after = text.dropFirst(digits.count)
        guard after.first == "." || after.first == ")" else { return text }
        return String(digits) + "\\" + after
    }

    private static let starters: Set<Character> = ["#", "-", "+", ">", "|", "*", "=", "_", "`", "~"]

    // MARK: - Plain text

    /// The document as characters, with the markers put back.
    ///
    /// A list with no markers at all is not the list that was on the page, so
    /// they are set again — normalised, because what survived classification is
    /// that these were items rather than which character the page drew them
    /// with. The tab after each one is the shape macOS's own writers bake into
    /// a list, which is what `RichTextMarkdown` reads back out of one.
    static func plain(_ blocks: [Block]) -> String {
        joined(blocks) { block in
            let line: String = switch block.kind {
            case .heading: block.text
            case .bullet: "\u{2022}\t" + block.text
            case let .numbered(number): "\(number).\t" + block.text
            case .body: block.text
            // The form feed: the one character a plain-text reader is entitled
            // to take as the end of a page.
            case .pageBreak: "\u{0C}"
            }
            return line
        }
    }

    private static func joined(_ blocks: [Block], line: (Block) -> String) -> String {
        var pieces: [String] = []
        for (index, block) in blocks.enumerated() {
            let text = line(block)
            if index > 0, isItem(blocks[index - 1].kind), isItem(block.kind), !pieces.isEmpty {
                pieces[pieces.count - 1] += "\n" + text
            } else {
                pieces.append(text)
            }
        }
        return pieces.isEmpty ? "" : pieces.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Rich text

    /// The document as styled text, which is what goes to Rich Text and to the
    /// editor's own formatted view.
    ///
    /// Set in the system's proportional face at sizes of this document's own
    /// choosing rather than at the sizes the PDF used. A PDF's points are the
    /// paper's, and a heading set at 24 on a page that is 612 wide is not a
    /// 24-point heading in a window the reader has made half that. What is
    /// carried across is the outline — which paragraph is a heading, at which
    /// level, and which paragraphs are items of a list — because that is what
    /// survives being re-laid at any measure.
    static func attributed(_ blocks: [Block]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for block in blocks {
            // One newline between paragraphs rather than two: the spacing is a
            // paragraph attribute, and a blank paragraph between every pair
            // would be an empty line to delete on every one of them.
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }

            switch block.kind {
            case let .heading(level):
                out.append(NSAttributedString(string: block.text, attributes: [
                    .font: NSFont.boldSystemFont(ofSize: headingPoints[min(max(level, 1), headingLevels) - 1]),
                    .paragraphStyle: headingStyle,
                ]))
            case .bullet:
                out.append(NSAttributedString(string: "\u{2022}\t" + block.text, attributes: [
                    .font: NSFont.systemFont(ofSize: bodyPoints),
                    .paragraphStyle: listStyle(ordered: false),
                ]))
            case let .numbered(number):
                out.append(NSAttributedString(string: "\(number).\t" + block.text, attributes: [
                    .font: NSFont.systemFont(ofSize: bodyPoints),
                    .paragraphStyle: listStyle(ordered: true),
                ]))
            case .body:
                out.append(NSAttributedString(string: block.text, attributes: [
                    .font: NSFont.systemFont(ofSize: bodyPoints),
                    .paragraphStyle: bodyStyle,
                ]))
            case .pageBreak:
                // Nothing in what AppKit's Rich Text writer states is a page
                // break, so the break is carried by the character that carries
                // it in plain text. A reader that means something by a form
                // feed gets a new page; one that does not gets a mark where the
                // pages met, rather than two pages silently run together.
                out.append(NSAttributedString(string: "\u{0C}", attributes: [
                    .font: NSFont.systemFont(ofSize: bodyPoints),
                    .paragraphStyle: bodyStyle,
                ]))
            }
        }
        return out
    }

    private static let bodyPoints: CGFloat = 12

    /// A size per heading level, largest first.
    private static let headingPoints: [CGFloat] = [24, 18, 14]

    private static let bodyStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 8
        return style
    }()

    private static let headingStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = 12
        style.paragraphSpacing = 6
        return style
    }()

    /// The style one list item is set in.
    ///
    /// Built per item rather than shared, because `textLists` is the part of a
    /// paragraph style that a Rich Text writer turns into a real list, and a
    /// bulleted list and a numbered one are not the same list. The marker is in
    /// the text as well as in the style: AppKit's own documents carry it both
    /// ways, and a reader that honours neither still shows the bullet.
    private static func listStyle(ordered: Bool) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 4
        style.firstLineHeadIndent = 12
        style.headIndent = 30
        style.tabStops = [NSTextTab(textAlignment: .left, location: 30, options: [:])]
        style.textLists = [NSTextList(markerFormat: ordered ? .decimal : .disc, options: 0)]
        return style
    }
}
