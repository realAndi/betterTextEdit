import AppKit

/// Markdown as formatted text, ready for Word, PDF, Rich Text or the printer.
///
/// Built out of the same things those writers already understand — real lists,
/// real tables, heading levels, links — so a heading arrives in Word as a
/// heading and a list can be carried on with there, rather than both being text
/// that happens to look the part.
@MainActor
enum MarkdownRichText {
    /// `directory` is where the document's relative picture paths start from,
    /// and `width` the measure a wide picture is brought down to. Pictures on
    /// the web aren't fetched; their descriptions stand in, linked to them.
    ///
    /// Lay the result out with `PageLayout.usesWordMetrics` on, which is also
    /// what draws its boxes: then a PDF and a Word document made from the same
    /// Markdown look the same.
    static func attributed(_ document: MarkdownDocument, directory: URL?, width: CGFloat) -> NSAttributedString {
        let writer = Writer(directory: directory, width: width)
        writer.write(document.blocks, in: Writer.Place())
        return writer.finished()
    }
}

@MainActor
private final class Writer {
    /// Where on the page a block sits: how far in, and inside which boxes.
    struct Place {
        var indent: CGFloat = 0
        var lists: [NSTextList] = []
        var boxes: [NSTextBlock] = []
        /// Set for the first paragraph of a list item, which carries the marker.
        var marker: String?
        var quoted = false
    }

    private let output = NSMutableAttributedString()
    private let directory: URL?
    private let width: CGFloat

    // Named faces, not the system font: that one has no name another Mac, or
    // Word on Windows, could look up.
    private let body = NSFont(name: "Helvetica Neue", size: 12) ?? .systemFont(ofSize: 12)
    private let mono = NSFont(name: "Menlo", size: 10.5) ?? .monospacedSystemFont(ofSize: 10.5, weight: .regular)
    private static let headingSizes: [CGFloat] = [24, 19, 16, 14, 12.5, 12]
    private static let line = NSColor(white: 0.72, alpha: 1)
    private static let fill = NSColor(white: 0.955, alpha: 1)
    private static let listStep: CGFloat = 22

    init(directory: URL?, width: CGFloat) {
        self.directory = directory
        self.width = width
    }

    func finished() -> NSAttributedString {
        // Every paragraph ended with a line break; the last one doesn't need it.
        if output.string.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        return output
    }

    func write(_ blocks: [MarkdownDocument.Block], in place: Place) {
        var place = place
        for block in blocks {
            write(block, in: place)
            // Only the first thing in a list item sits beside its marker.
            place.marker = nil
        }
    }

    private func write(_ block: MarkdownDocument.Block, in place: Place) {
        switch block.kind {
        case let .heading(level, text):
            let size = Self.headingSizes[min(max(level, 1), 6) - 1]
            let font = NSFontManager.shared.convert(
                NSFont(name: "Helvetica Neue", size: size) ?? .systemFont(ofSize: size), toHaveTrait: .boldFontMask
            )
            paragraph(text, font: font, in: place) { style in
                style.headerLevel = level
                style.paragraphSpacingBefore = output.length == 0 ? 0 : size * 0.7
                style.paragraphSpacing = size * 0.35
            }
            // Never left at the foot of a page on its own.
            let last = (output.string as NSString).paragraphRange(for: NSRange(location: output.length - 1, length: 0))
            output.addAttribute(.wordPagination, value: "keepNext", range: last)

        case let .paragraph(text):
            paragraph(text, font: body, in: place)

        case let .footnote(label, text):
            paragraph(AttributedString("\(label). ") + text, font: body.withSize(10), in: place)

        case let .quote(children):
            let bar = WordParagraphBlock()
            bar.borders["left"] = .init(style: "single", width: 3, space: 9, color: Self.line)
            var inner = place
            inner.boxes.append(bar)
            // The bar is drawn outside the text, so make room for it.
            inner.indent += 14
            inner.quoted = true
            write(children, in: inner)

        case let .code(_, text):
            code(text, in: place)

        case let .list(ordered, items):
            list(items, ordered: ordered, in: place)

        case let .table(columns, header, rows):
            table(columns: columns, header: header, rows: rows, in: place)

        case .rule:
            // An empty paragraph with a line under it, which is what Word makes
            // of `---` too.
            let box = WordParagraphBlock()
            box.borders["bottom"] = .init(style: "single", width: 0.75, space: 1, color: Self.line)
            var inner = place
            inner.boxes.append(box)
            paragraph(AttributedString("\u{A0}"), font: body.withSize(4), in: inner) { $0.paragraphSpacing = 12 }

        case let .html(source):
            for case let .image(url, alt) in MarkdownHTMLTag.images(in: source) {
                paragraph(pieces: [.image(url, alt: alt)], font: body, in: place)
            }
            let words = MarkdownHTMLTag.text(in: source)
            if !words.isEmpty { paragraph(AttributedString(words), font: body, in: place) }

        case .frontMatter:
            break
        }
    }

    // MARK: Paragraphs

    private func style(in place: Place) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 8
        style.lineHeightMultiple = 1.1
        style.headIndent = place.indent
        style.firstLineHeadIndent = place.indent
        style.textBlocks = place.boxes
        return style
    }

    private func paragraph(
        _ text: AttributedString, font: NSFont, in place: Place, adjust: (NSMutableParagraphStyle) -> Void = { _ in }
    ) {
        paragraph(pieces: text.markdownPieces, font: font, in: place, adjust: adjust)
    }

    private func paragraph(
        pieces: [AttributedString.MarkdownPiece],
        font: NSFont,
        in place: Place,
        adjust: (NSMutableParagraphStyle) -> Void = { _ in }
    ) {
        let style = style(in: place)
        let start = output.length
        let color: NSColor = place.quoted ? .darkGray : .black

        if let marker = place.marker {
            // AppKit's own shape for a list item: a tab, the marker, a tab.
            style.textLists = place.lists
            style.firstLineHeadIndent = 0
            style.tabStops = [
                NSTextTab(textAlignment: .left, location: place.indent - Self.listStep + 6),
                NSTextTab(textAlignment: .left, location: place.indent),
            ]
            style.paragraphSpacing = 3
            append("\t\(marker)\t", [.font: font, .foregroundColor: color])
        }
        adjust(style)

        for piece in pieces {
            switch piece {
            case let .text(text): append(text, font: font, color: color)
            case let .image(url, alt): append(image: url, alt: alt, font: font)
            }
        }
        append("\n", [.font: font, .foregroundColor: color])
        output.addAttribute(.paragraphStyle, value: style, range: NSRange(location: start, length: output.length - start))
    }

    private func append(_ string: String, _ attributes: [NSAttributedString.Key: Any]) {
        output.append(NSAttributedString(string: string, attributes: attributes))
    }

    private func append(_ text: AttributedString, font: NSFont, color: NSColor) {
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var face = font
            if intent.contains(.code) {
                face = mono.withSize(font.pointSize * mono.pointSize / body.pointSize)
            }
            var traits: NSFontTraitMask = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
            if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
            if !traits.isEmpty { face = NSFontManager.shared.convert(face, toHaveTrait: traits) }

            var attributes: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: color]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor(srgbRed: 0.02, green: 0.39, blue: 0.76, alpha: 1)
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            // A break within a paragraph, not the end of it.
            let string = String(text[run.range].characters).replacingOccurrences(of: "\n", with: "\u{2028}")
            append(string, attributes)
        }
    }

    private func append(image url: URL, alt: String, font: NSFont) {
        guard let file = MarkdownDocument.localFile(for: url, in: directory),
              let data = try? Data(contentsOf: file), let image = NSImage(data: data),
              image.size.width > 0, image.size.height > 0
        else {
            let label = alt.isEmpty ? url.lastPathComponent : alt
            var text = AttributedString(label)
            if url.scheme != nil { text.link = url }
            append(text, font: font, color: .darkGray)
            return
        }

        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = file.lastPathComponent
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        let scale = min(width / image.size.width, 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        attachment.bounds = NSRect(origin: .zero, size: size)
        if let cell = attachment.attachmentCell as? NSTextAttachmentCell, cell.image != nil {
            cell.image?.size = size
        } else {
            attachment.image = image
        }
        output.append(NSAttributedString(attachment: attachment))
    }

    // MARK: Lists

    private func list(_ items: [MarkdownDocument.Item], ordered: Bool, in place: Place) {
        let bullets: [NSTextList.MarkerFormat] = [.disc, .circle, .square]
        let list = ordered
            ? NSTextList(markerFormat: NSTextList.MarkerFormat("{decimal}."), options: 0)
            : NSTextList(markerFormat: bullets[place.lists.count % bullets.count], options: 0)
        list.startingItemNumber = items.first?.number ?? 1

        for (offset, item) in items.enumerated() {
            var inner = place
            inner.indent += Self.listStep
            if let isDone = item.isDone {
                // Its box is its marker. Word has no list that mixes ticked and
                // unticked ones, so it's a hanging paragraph instead.
                inner.marker = isDone ? "☑" : "☐"
            } else {
                inner.lists.append(list)
                inner.marker = list.marker(forItemNumber: list.startingItemNumber + offset)
            }
            if item.blocks.isEmpty {
                paragraph(pieces: [], font: body, in: inner)
            } else {
                write(item.blocks, in: inner)
            }
        }
        // The items sit close together; what follows the list doesn't.
        if place.lists.isEmpty, output.length > 0 {
            let last = (output.string as NSString).paragraphRange(for: NSRange(location: output.length - 1, length: 0))
            if let style = output.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle,
               let spaced = style.mutableCopy() as? NSMutableParagraphStyle {
                spaced.paragraphSpacing = 8
                output.addAttribute(.paragraphStyle, value: spaced, range: last)
            }
        }
    }

    // MARK: Code

    private func code(_ text: String, in place: Place) {
        let box = WordParagraphBlock()
        box.shading = Self.fill
        for side in ["top", "left", "bottom", "right"] {
            box.borders[side] = .init(style: "single", width: 0.5, space: 6, color: Self.fill)
        }

        // A paragraph for each line, all sharing the one box.
        var inner = place
        inner.indent += 8
        let style = style(in: inner)
        style.textBlocks = place.boxes + [box]
        style.tailIndent = -8
        style.paragraphSpacing = 0
        style.lineHeightMultiple = 1.05
        let start = output.length
        append(text + "\n", [.font: mono, .foregroundColor: NSColor.black, .paragraphStyle: style])
        // The gaps around it belong to its first and last lines.
        for (location, isFirst) in [(start, true), (output.length - 1, false)] {
            let line = (output.string as NSString).paragraphRange(for: NSRange(location: location, length: 0))
            guard let current = output.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle,
                  let spaced = current.mutableCopy() as? NSMutableParagraphStyle else { continue }
            if isFirst { spaced.paragraphSpacingBefore = 10 } else { spaced.paragraphSpacing = 12 }
            output.addAttribute(.paragraphStyle, value: spaced, range: line)
        }
    }

    // MARK: Tables

    private func table(
        columns: [MarkdownDocument.Alignment], header: [AttributedString], rows: [[AttributedString]], in place: Place
    ) {
        let table = NSTextTable()
        table.numberOfColumns = columns.count
        table.collapsesBorders = true
        // A hair short of the full measure, so the last border isn't half off it.
        table.setContentWidth(99.7, type: .percentageValueType)

        for (row, cells) in ([header] + rows).enumerated() {
            for (column, text) in cells.enumerated() {
                let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
                cell.setBorderColor(Self.line)
                cell.setWidth(0.75, type: .absoluteValueType, for: .border)
                cell.setWidth(5, type: .absoluteValueType, for: .padding)
                if row == 0 { cell.backgroundColor = Self.fill }

                var inner = place
                inner.indent = 0
                inner.lists = []
                inner.marker = nil
                inner.boxes.append(cell)
                let font = row == 0 ? NSFontManager.shared.convert(body, toHaveTrait: .boldFontMask) : body
                paragraph(text, font: font, in: inner) { style in
                    style.paragraphSpacing = 0
                    style.alignment = switch columns[column] {
                    case .left: .left
                    case .center: .center
                    case .right: .right
                    }
                }
            }
        }
        // A line of nothing, or a second table would join onto this one.
        paragraph(pieces: [], font: body.withSize(6), in: place) { $0.paragraphSpacing = 2 }
    }
}
