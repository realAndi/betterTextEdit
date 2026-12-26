import Foundation

/// Markdown, read into a tree.
///
/// The one reading of a Markdown file that everything else works from: the
/// preview draws it, the outline lists its headings, and exporting to Word,
/// PDF, Rich Text or HTML walks it. They can't disagree about what a document
/// says, because none of them parses anything for itself.
///
/// The parsing is Foundation's, which is GitHub's own parser underneath. What
/// it hands back is one long string with the structure noted on each run; this
/// turns that back into blocks, and adds the few things it leaves out — cells
/// and rows with nothing in them, front matter, task lists, and footnotes.
struct MarkdownDocument: Equatable, Sendable {
    struct Block: Equatable, Sendable, Identifiable {
        /// Its place among every block in the document, counted in order. Kept
        /// positional so that editing one paragraph leaves the identity of the
        /// ones above it alone, and the preview redraws only what moved.
        var id: Int
        /// The one-based line of the source it starts on.
        var line: Int
        var kind: Kind
    }

    indirect enum Kind: Equatable, Sendable {
        case heading(level: Int, text: AttributedString)
        case paragraph(AttributedString)
        case quote([Block])
        case code(language: String, text: String)
        case list(ordered: Bool, items: [Item])
        case table(columns: [Alignment], header: [AttributedString], rows: [[AttributedString]])
        case rule
        case html(String)
        case frontMatter(String)
        case footnote(label: String, text: AttributedString)
    }

    struct Item: Equatable, Sendable, Identifiable {
        var id: Int
        var line: Int
        var number: Int
        /// Whether the box is ticked, for an item that has one.
        var isDone: Bool?
        var blocks: [Block]
    }

    enum Alignment: Equatable, Sendable {
        case left, center, right
    }

    struct Heading: Equatable, Sendable, Identifiable {
        var id: Int
        var level: Int
        var title: String
        var line: Int
        /// What a `#link` to this heading says, spelled the way GitHub does.
        var slug: String
    }

    private(set) var blocks: [Block] = []
    private(set) var headings: [Heading] = []
    /// Words of prose — not code, and not front matter.
    private(set) var wordCount = 0

    init() {}

    init(parsing source: String) {
        let (frontMatter, body, skipped) = Self.splittingFrontMatter(from: source)

        var options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        options.appliesSourcePositionAttributes = true
        let parsed = (try? AttributedString(markdown: Self.preparingFootnotes(in: body), options: options))
            ?? AttributedString(body)

        var builder = Builder(lineOffset: skipped)
        if let frontMatter {
            builder.blocks.append(Block(id: builder.nextID(), line: 1, kind: .frontMatter(frontMatter)))
        }
        builder.build(Node.tree(from: parsed))

        blocks = builder.blocks
        headings = builder.headings
        wordCount = builder.wordCount
    }

    // MARK: - What Foundation leaves out

    /// Takes a YAML header off the top. Left in, its closing `---` reads as an
    /// underline and turns the last line of metadata into a heading.
    ///
    /// Only when it looks like metadata: a document can also just open with a
    /// horizontal rule.
    static func splittingFrontMatter(from source: String) -> (yaml: String?, body: String, lines: Int) {
        guard source.hasPrefix("---\n") else { return (nil, source, 0) }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        guard let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }), end > 1,
              lines[1].range(of: #"^[A-Za-z_][\w .-]*:"#, options: .regularExpression) != nil
        else { return (nil, source, 0) }
        return (
            lines[1 ..< end].joined(separator: "\n"),
            lines[(end + 1)...].joined(separator: "\n"),
            end + 1
        )
    }

    /// Keeps `[^1]: …` a paragraph of its own.
    ///
    /// Footnotes aren't part of what Foundation parses. A one-word note is
    /// taken for the address of a link called `^1`, and notes on consecutive
    /// lines run together, so the colon is escaped and the line above is given
    /// a hard break. Neither changes how many lines there are.
    private static func preparingFootnotes(in source: String) -> String {
        guard source.contains("[^") else { return source }
        var lines = source.components(separatedBy: "\n")
        var fence = MarkdownFence()
        for index in lines.indices {
            guard !fence.consume(lines[index]),
                  let marker = lines[index].range(of: #"^\[\^[^\]\s]+\]:"#, options: .regularExpression)
            else { continue }
            lines[index].replaceSubrange(marker, with: lines[index][marker].dropLast() + "\\:")
            if index > 0, !lines[index - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                lines[index - 1] += "  "
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Task lists

    /// `source` with the box on `line` ticked, or unticked. `nil` when there's
    /// no box there — the text moved on since the preview was drawn.
    static func togglingTask(onLine line: Int, in source: String) -> String? {
        var lines = source.components(separatedBy: "\n")
        guard lines.indices.contains(line - 1),
              let match = lines[line - 1].range(
                  of: #"^[ \t>]*(?:(?:[-*+]|\d{1,9}[.)])[ \t]+)+\[[ xX]\](?=\s|$)"#, options: .regularExpression
              )
        else { return nil }
        let box = lines[line - 1].index(match.upperBound, offsetBy: -2)
        let mark = lines[line - 1][box] == " " ? "x" : " "
        lines[line - 1].replaceSubrange(box ... box, with: mark)
        return lines.joined(separator: "\n")
    }

    // MARK: - Links

    /// The file a link or picture names, when it's one on this Mac.
    static func localFile(for url: URL, in directory: URL?) -> URL? {
        if url.isFileURL { return url.standardizedFileURL }
        guard url.scheme == nil, url.host == nil else { return nil }
        let path = url.path(percentEncoded: false)
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        guard let directory else { return nil }
        return directory.appendingPathComponent(path).standardizedFileURL
    }
}

// MARK: - Fences

/// Keeps track of whether a line is inside a fenced code block, where nothing
/// that looks like Markdown is.
struct MarkdownFence {
    private var open: (character: Character, count: Int)?

    /// Whether the next line starts inside a code block.
    var isOpen: Bool { open != nil }

    /// Takes the next line, and says whether it belongs to a code block — the
    /// fences themselves included.
    mutating func consume(_ line: some StringProtocol) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" || $0 == ">" }
        guard let character = trimmed.first, character == "`" || character == "~" else { return open != nil }
        let count = trimmed.prefix { $0 == character }.count
        guard count >= 3 else { return open != nil }
        let rest = trimmed.dropFirst(count)

        if let current = open {
            if character == current.character, count >= current.count, rest.allSatisfy(\.isWhitespace) { open = nil }
            return true
        }
        // A backtick after the opening run makes it inline code instead.
        guard character == "~" || !rest.contains("`") else { return false }
        open = (character, count)
        return true
    }
}

// MARK: - From runs to a tree

/// One block as Foundation describes it, before it's turned into ours.
private final class Node {
    /// `nil` for a block of raw HTML, which Foundation gives no intent at all.
    let kind: PresentationIntent.Kind?
    let identity: Int
    var line: Int?
    var text = AttributedString()
    var children: [Node] = []

    init(kind: PresentationIntent.Kind?, identity: Int) {
        self.kind = kind
        self.identity = identity
    }

    /// Every run carries the whole chain of blocks it sits in, innermost first.
    /// Runs come in document order, so a block still being added to is always
    /// the last one at its level.
    static func tree(from parsed: AttributedString) -> [Node] {
        let root = Node(kind: nil, identity: 0)
        for run in parsed.runs {
            let line = run.markdownSourcePosition?.startLine
            var node = root
            for component in run.presentationIntent?.components.reversed() ?? [] {
                if let last = node.children.last, last.kind != nil, last.identity == component.identity {
                    node = last
                } else {
                    let child = Node(kind: component.kind, identity: component.identity)
                    node.children.append(child)
                    node = child
                }
                if node.line == nil { node.line = line }
            }
            if node === root {
                node = Node(kind: nil, identity: 0)
                node.line = line
                root.children.append(node)
            }

            var piece = AttributedString(parsed[run.range])
            piece.presentationIntent = nil
            piece.markdownSourcePosition = nil
            node.text += piece
        }
        return root.children
    }
}

private struct Builder {
    let lineOffset: Int
    var blocks: [MarkdownDocument.Block] = []
    var headings: [MarkdownDocument.Heading] = []
    var wordCount = 0

    private var identifier = 0
    private var lastLine = 0
    private var slugs: [String: Int] = [:]

    init(lineOffset: Int) {
        self.lineOffset = lineOffset
    }

    mutating func nextID() -> Int {
        defer { identifier += 1 }
        return identifier
    }

    mutating func build(_ nodes: [Node]) {
        for node in nodes { blocks += convert(node) }
    }

    /// Where a block starts. A rule has no text and so no position of its own;
    /// it's somewhere after whatever came before it.
    private mutating func line(of node: Node) -> Int {
        let line = node.line.map { $0 + lineOffset } ?? lastLine + 1
        lastLine = max(lastLine, line)
        return line
    }

    private mutating func convert(_ node: Node) -> [MarkdownDocument.Block] {
        let id = nextID()
        let line = line(of: node)
        func block(_ kind: MarkdownDocument.Kind) -> [MarkdownDocument.Block] {
            [MarkdownDocument.Block(id: id, line: line, kind: kind)]
        }

        switch node.kind {
        case nil:
            return block(.html(String(node.text.characters)))

        case let .header(level):
            let text = inline(node.text)
            let title = String(text.characters)
            headings.append(MarkdownDocument.Heading(
                id: id, level: level, title: title, line: line, slug: slug(for: title)
            ))
            return block(.heading(level: level, text: text))

        case let .codeBlock(language):
            var text = String(node.text.characters)
            if text.hasSuffix("\n") { text.removeLast() }
            return block(.code(language: language ?? "", text: text))

        case .thematicBreak:
            return block(.rule)

        case .blockQuote:
            return block(.quote(node.children.flatMap { convert($0) }))

        case .orderedList, .unorderedList:
            let items = node.children.enumerated().map { offset, child in
                item(child, fallbackNumber: offset + 1)
            }
            return block(.list(ordered: node.kind == .orderedList, items: items))

        case let .table(columns):
            return block(table(node, columns: columns))

        case .paragraph, .listItem, .tableHeaderRow, .tableRow, .tableCell:
            if let notes = footnotes(in: node.text, line: line, firstID: id) { return notes }
            return block(.paragraph(inline(node.text)))

        @unknown default:
            return block(.paragraph(inline(node.text)))
        }
    }

    private mutating func item(_ node: Node, fallbackNumber: Int) -> MarkdownDocument.Item {
        var number = fallbackNumber
        if case let .listItem(ordinal) = node.kind { number = ordinal }
        let id = nextID()
        let line = line(of: node)

        // The box is still sitting in the text as `[ ]`.
        var isDone: Bool?
        if let first = node.children.first, first.kind == .paragraph {
            let start = String(first.text.characters.prefix(4))
            if start.range(of: #"^\[[ xX]\](\s|$)"#, options: .regularExpression) != nil {
                isDone = !start.hasPrefix("[ ")
                let end = first.text.characters.index(first.text.startIndex, offsetBy: start.count)
                first.text.removeSubrange(first.text.startIndex ..< end)
            }
        }
        return MarkdownDocument.Item(
            id: id, line: line, number: number, isDone: isDone, blocks: node.children.flatMap { convert($0) }
        )
    }

    /// Cells with nothing in them leave no run behind, and neither do rows made
    /// of them, so both are placed by the numbers on the ones that did.
    private mutating func table(_ node: Node, columns: [PresentationIntent.TableColumn]) -> MarkdownDocument.Kind {
        let blank = [AttributedString](repeating: AttributedString(), count: columns.count)
        var header = blank
        var rows: [[AttributedString]] = []

        for row in node.children {
            var cells = blank
            for cell in row.children {
                guard case let .tableCell(column) = cell.kind, cells.indices.contains(column) else { continue }
                cells[column] = inline(cell.text)
            }
            if case let .tableRow(index) = row.kind {
                while rows.count < index { rows.append(blank) }
                rows[index - 1] = cells
            } else {
                header = cells
            }
        }
        let alignments = columns.map { column -> MarkdownDocument.Alignment in
            switch column.alignment {
            case .center: .center
            case .right: .right
            default: .left
            }
        }
        return .table(columns: alignments, header: header, rows: rows)
    }

    // MARK: Text

    private mutating func inline(_ text: AttributedString) -> AttributedString {
        let result = superscriptingNotes(in: text)
        count(result)
        return result
    }

    private mutating func count(_ text: AttributedString) {
        let string = String(text.characters)
        var words = 0
        string.enumerateSubstrings(in: string.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            words += 1
        }
        wordCount += words
    }

    private mutating func slug(for title: String) -> String {
        let base = String(title.lowercased().compactMap { character -> Character? in
            if character == " " { return "-" }
            return character.isLetter || character.isNumber || character == "-" || character == "_" ? character : nil
        })
        let seen = slugs[base, default: 0]
        slugs[base] = seen + 1
        return seen == 0 ? base : "\(base)-\(seen)"
    }

    // MARK: Footnotes

    /// Splits a paragraph of `[^1]: …` notes into one block for each, or `nil`
    /// when that isn't what it is.
    private mutating func footnotes(
        in text: AttributedString, line: Int, firstID: Int
    ) -> [MarkdownDocument.Block]? {
        let string = String(text.characters)
        guard string.hasPrefix("[^") else { return nil }
        let pattern = #/(?:^|\n)\[\^([^\]\s]+)\]:[ \t]*/#
        let markers = string.matches(of: pattern)
        guard let first = markers.first, first.range.lowerBound == string.startIndex else { return nil }

        var result: [MarkdownDocument.Block] = []
        for (index, marker) in markers.enumerated() {
            let end = index + 1 < markers.count ? markers[index + 1].range.lowerBound : string.endIndex
            let from = text.characters.index(
                text.startIndex, offsetBy: string.distance(from: string.startIndex, to: marker.range.upperBound)
            )
            let to = text.characters.index(
                text.startIndex, offsetBy: string.distance(from: string.startIndex, to: end)
            )
            result.append(MarkdownDocument.Block(
                id: index == 0 ? firstID : nextID(),
                line: line + index,
                kind: .footnote(label: String(marker.1), text: inline(AttributedString(text[from ..< to])))
            ))
        }
        return result
    }

    /// `[^1]` in running text, as the raised number it stands for.
    private func superscriptingNotes(in text: AttributedString) -> AttributedString {
        var result = text
        while let range = result.range(of: #"\[\^[^\]\s]+\]"#, options: .regularExpression) {
            // Inside code it's just characters.
            if result[range].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) { break }
            let label = String(result[range].characters.dropFirst(2).dropLast())
            result.characters.replaceSubrange(range, with: Self.superscript(label))
        }
        return result
    }

    private static func superscript(_ label: String) -> String {
        let digits = Array("⁰¹²³⁴⁵⁶⁷⁸⁹")
        let raised = label.compactMap { $0.wholeNumberValue }.filter { (0 ... 9).contains($0) }.map { digits[$0] }
        return raised.count == label.count ? String(raised) : "⁽\(label)⁾"
    }
}

// MARK: - Inline text

extension AttributedString {
    /// A stretch of text, or a picture sitting between two of them.
    enum MarkdownPiece: Equatable {
        case text(AttributedString)
        case image(URL, alt: String)
    }

    /// What a reader sees: `<br>` as a line break, `<img>` as its picture, and
    /// other tags gone — with the pictures split out from the words, since
    /// they're drawn by something else.
    var markdownPieces: [MarkdownPiece] {
        var pieces: [MarkdownPiece] = []
        var text = AttributedString()
        func flush() {
            if text.characters.contains(where: { !$0.isWhitespace }) { pieces.append(.text(text)) }
            text = AttributedString()
        }

        for run in runs {
            let characters = String(self[run.range].characters)
            if let url = run.imageURL {
                flush()
                pieces.append(.image(url, alt: characters == "\u{FFFC}" ? "" : characters))
            } else if run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                // Tags with nothing between them arrive as one run.
                for tag in characters.matches(of: #/<[^>]*>/#).map({ String($0.output) }) {
                    if let image = MarkdownHTMLTag.images(in: tag).first {
                        flush()
                        pieces.append(image)
                    } else if tag.range(of: #"^<br\s*/?>$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                        text += AttributedString("\n")
                    }
                }
            } else {
                var words = AttributedString(self[run.range])
                // The space after a `<br>` would only set the next line in.
                if text.characters.last == "\n", let start = words.characters.firstIndex(where: { $0 != " " }) {
                    words.removeSubrange(words.startIndex ..< start)
                }
                text += words
            }
        }
        flush()
        return pieces
    }
}

/// Just enough HTML to show a README: the pictures in it, and its words.
enum MarkdownHTMLTag {
    static func images(in html: String) -> [AttributedString.MarkdownPiece] {
        html.matches(of: #/(?i)<img\b[^>]*>/#).compactMap { match in
            let tag = String(match.output)
            guard let source = attribute("src", in: tag), let url = URL(string: source) else { return nil }
            return .image(url, alt: attribute("alt", in: tag) ?? "")
        }
    }

    /// The words in a block of HTML, with its tags and comments taken out.
    static func text(in html: String) -> String {
        html.replacing(#/(?s)<!--.*?-->/#, with: "")
            .replacing(#/(?is)<(script|style)\b.*?</\1>/#, with: "")
            .replacing(#/(?s)<[^>]*>/#, with: "")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let range = tag.range(
            of: "\\b\(name)\\s*=\\s*(\"[^\"]*\"|'[^']*')", options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        return tag[range].split(separator: "=", maxSplits: 1).last
            .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"'"))) }
    }
}
