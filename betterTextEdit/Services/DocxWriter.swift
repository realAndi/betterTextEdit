import AppKit
import Foundation

// MARK: - Page layout

/// The page geometry a word-processor document carries with it.
///
/// Word, Rich Text, and OpenDocument files all record a paper size and margins,
/// and AppKit hands them back in the document attributes. Laying the text out at
/// the document's real measure is what makes line breaks — and therefore the
/// whole look of a page — match what Word shows.
///
/// It lives in this file rather than with `RichTextWriter` because the Word
/// writer is compiled into the hostless test bundle on its own, and the section
/// it writes is this geometry in twentieths of a point.
struct PageLayout: Equatable {
    var paperWidth: CGFloat = 612 // US Letter at 72 dpi
    var paperHeight: CGFloat = 792
    var leftMargin: CGFloat = 72
    var rightMargin: CGFloat = 72
    var topMargin: CGFloat = 72
    var bottomMargin: CGFloat = 72

    /// The width text actually flows in.
    var textWidth: CGFloat {
        max(paperWidth - leftMargin - rightMargin, 200)
    }

    init() {}

    init(documentAttributes: [NSAttributedString.DocumentAttributeKey: Any]?) {
        guard let attributes = documentAttributes else { return }

        if let paper = attributes[.paperSize] as? NSValue {
            let size = paper.sizeValue
            if size.width > 100 { paperWidth = size.width }
            if size.height > 100 { paperHeight = size.height }
        }
        if let value = attributes[.leftMargin] as? NSNumber { leftMargin = CGFloat(value.doubleValue) }
        if let value = attributes[.rightMargin] as? NSNumber { rightMargin = CGFloat(value.doubleValue) }
        if let value = attributes[.topMargin] as? NSNumber { topMargin = CGFloat(value.doubleValue) }
        if let value = attributes[.bottomMargin] as? NSNumber { bottomMargin = CGFloat(value.doubleValue) }

        // Guard against files that claim margins wider than the page.
        if leftMargin + rightMargin > paperWidth - 100 {
            leftMargin = 72
            rightMargin = 72
        }
    }
}

// MARK: - Word writer

/// Writes formatted text as a WordprocessingML package — a `.docx` of our own.
///
/// AppKit can write Office Open XML, but what it writes is a shadow of the
/// document: one `<w:p>` per paragraph, tables and lists flattened to plain
/// text, links and pictures gone, and an element (`w:sz-cs`) Word has never
/// heard of. This writer spells the whole document the way Word itself does, so
/// that a file opened here, edited, and saved goes back to Word with its
/// tables, numbering, pictures, hyperlinks, borders and page geometry intact.
///
/// Everything is deterministic: parts are written in a fixed order, elements
/// in the order the schema lists them, relationship ids in the order their
/// targets are met, and the only timestamps are the one the caller passes. The
/// same document therefore produces the same bytes, which is what makes the
/// output testable and a re-save a no-op in version control.
enum DocxWriter {
    enum WriteError: LocalizedError {
        /// ZIP without ZIP64 stops at 4 GB and 65,535 parts; a document that
        /// needs more is refused rather than written truncated.
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .tooLarge:
                "This document is too large to save as a Word file."
            }
        }

        var recoverySuggestion: String? {
            "Remove some pictures, or save as Rich Text with Images (.rtfd) instead."
        }
    }

    /// The finished `.docx` for `attributed`, laid out on `layout`'s page.
    ///
    /// `documentAttributes` supplies the title and the other properties Word
    /// shows in File ▸ Properties; `date` stamps the ZIP entries and stands in
    /// for any creation or modification time the attributes lack.
    static func data(
        from attributed: NSAttributedString,
        layout: PageLayout,
        documentAttributes: [NSAttributedString.DocumentAttributeKey: Any] = [:],
        date: Date = Date()
    ) throws -> Data {
        let builder = PackageBuilder(
            attributed: attributed,
            layout: layout,
            documentAttributes: documentAttributes,
            date: date
        )
        return try builder.build()
    }
}

// MARK: - The package

/// Assembles the parts of one document. A class rather than a struct because
/// the body pass hands out relationship and drawing ids as it goes, and the
/// numbering pass before it fills a catalogue the body pass reads.
private final class PackageBuilder {
    private let attributed: NSAttributedString
    private let string: NSString
    private let layout: PageLayout
    private let documentAttributes: [NSAttributedString.DocumentAttributeKey: Any]
    private let date: Date

    /// The face and size most of the document is set in: the docDefaults.
    private let defaultFont: NSFont

    private var relationships: [Relationship] = []
    private var media: [(name: String, data: Data)] = []
    private var mediaByBytes: [Data: String] = [:]
    private var drawingCount = 0
    private var ruleCount = 0
    private let lists: ListCatalog

    private struct Relationship {
        let id: String
        let type: String
        let target: String
        let isExternal: Bool
    }

    init(
        attributed: NSAttributedString,
        layout: PageLayout,
        documentAttributes: [NSAttributedString.DocumentAttributeKey: Any],
        date: Date
    ) {
        self.attributed = attributed
        self.string = attributed.string as NSString
        self.layout = layout
        self.documentAttributes = documentAttributes
        self.date = date
        self.defaultFont = Self.dominantFont(in: attributed)
        self.lists = ListCatalog(paragraphs: Self.paragraphs(of: attributed))
    }

    func build() throws -> Data {
        // Fixed relationships first so their ids never move.
        addRelationship(type: Namespace.relStyles, target: "styles.xml")
        addRelationship(type: Namespace.relSettings, target: "settings.xml")
        if !lists.isEmpty {
            addRelationship(type: Namespace.relNumbering, target: "numbering.xml")
        }

        // The body pass adds hyperlinks and pictures, so it runs before the
        // relationships and content types are written out.
        let document = documentXML()

        var zip = ZipWriter(date: date)
        zip.add("[Content_Types].xml", Data(contentTypesXML().utf8))
        zip.add("_rels/.rels", Data(packageRelationshipsXML().utf8))
        zip.add("word/document.xml", Data(document.utf8))
        zip.add("word/_rels/document.xml.rels", Data(documentRelationshipsXML().utf8))
        zip.add("word/styles.xml", Data(stylesXML().utf8))
        zip.add("word/settings.xml", Data(settingsXML().utf8))
        if !lists.isEmpty {
            zip.add("word/numbering.xml", Data(lists.xml().utf8))
        }
        for item in media {
            zip.add("word/media/" + item.name, item.data, compress: false)
        }
        zip.add("docProps/core.xml", Data(corePropertiesXML().utf8))
        zip.add("docProps/app.xml", Data(appPropertiesXML().utf8))

        guard zip.entries.count < 65_535,
              zip.entries.allSatisfy({ $0.data.count < Int(UInt32.max) })
        else { throw DocxWriter.WriteError.tooLarge }
        return zip.finish()
    }

    // MARK: - Relationships

    @discardableResult
    private func addRelationship(type: String, target: String, external: Bool = false) -> String {
        let id = "rId\(relationships.count + 1)"
        relationships.append(Relationship(id: id, type: type, target: target, isExternal: external))
        return id
    }

    // MARK: - Paragraphs

    /// One paragraph of the source: its characters without the separator, and
    /// with it, for the attributes that live on the paragraph mark.
    struct Paragraph {
        let content: NSRange
        let full: NSRange
        let style: NSParagraphStyle?
        /// The outermost table cell the paragraph sits in, if any.
        let cell: NSTextTableBlock?
        /// True when the paragraph sits in a table inside a table; the inner
        /// one is flattened into the outer cell.
        let isNested: Bool

        var isListItem: Bool { !(style?.textLists.isEmpty ?? true) }
    }

    /// Splits the string the way Word counts paragraphs: at `\n`, `\r`,
    /// `\r\n` and U+2029. U+2028 is a line break inside a paragraph and stays.
    static func paragraphs(of attributed: NSAttributedString) -> [Paragraph] {
        let string = attributed.string as NSString
        var result: [Paragraph] = []
        var location = 0
        while location < string.length {
            var start = 0, end = 0, contentsEnd = 0
            string.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            guard end > location else { break }
            let full = NSRange(location: start, length: end - start)
            let content = NSRange(location: start, length: contentsEnd - start)
            let attributes = attributed.attributes(at: start, effectiveRange: nil)
            let style = attributes[.paragraphStyle] as? NSParagraphStyle
            let blocks = style?.textBlocks.compactMap { $0 as? NSTextTableBlock } ?? []
            result.append(Paragraph(
                content: content, full: full, style: style,
                cell: blocks.first, isNested: blocks.count > 1
            ))
            location = end
        }
        return result
    }

    // MARK: - document.xml

    private func documentXML() -> String {
        var xml = XML.header
        xml += "<w:document"
        xml += " xmlns:w=\"\(Namespace.w)\""
        xml += " xmlns:r=\"\(Namespace.r)\""
        xml += " xmlns:wp=\"\(Namespace.wp)\""
        xml += " xmlns:a=\"\(Namespace.a)\""
        xml += " xmlns:pic=\"\(Namespace.pic)\""
        xml += " xmlns:v=\"\(Namespace.v)\""
        xml += " xmlns:o=\"\(Namespace.o)\""
        xml += "><w:body>"

        let paragraphs = Self.paragraphs(of: attributed)
        var counters = ListCounters()
        var index = 0
        var endedWithTable = false
        while index < paragraphs.count {
            let paragraph = paragraphs[index]
            if let cell = paragraph.cell {
                let table = cell.table
                var end = index
                while end < paragraphs.count, let other = paragraphs[end].cell, other.table === table {
                    end += 1
                }
                xml += tableXML(paragraphs[index ..< end], table: table, counters: &counters)
                index = end
                endedWithTable = true
            } else {
                xml += paragraphXML(paragraph, counters: &counters)
                index += 1
                endedWithTable = false
            }
        }
        // Word wants a paragraph after the last table and at least one in the
        // body; an empty one costs nothing and keeps the file opening cleanly.
        if paragraphs.isEmpty || endedWithTable {
            xml += "<w:p/>"
        }

        xml += sectionXML()
        xml += "</w:body></w:document>"
        return xml
    }

    private func sectionXML() -> String {
        let width = twips(layout.paperWidth)
        let height = twips(layout.paperHeight)
        var xml = "<w:sectPr>"
        xml += "<w:pgSz w:w=\"\(width)\" w:h=\"\(height)\""
        if layout.paperWidth > layout.paperHeight { xml += " w:orient=\"landscape\"" }
        xml += "/>"
        xml += "<w:pgMar w:top=\"\(twips(layout.topMargin))\" w:right=\"\(twips(layout.rightMargin))\""
        xml += " w:bottom=\"\(twips(layout.bottomMargin))\" w:left=\"\(twips(layout.leftMargin))\""
        xml += " w:header=\"708\" w:footer=\"708\" w:gutter=\"0\"/>"
        xml += "<w:cols w:space=\"708\"/>"
        xml += "<w:docGrid w:linePitch=\"360\"/>"
        xml += "</w:sectPr>"
        return xml
    }

    // MARK: - One paragraph

    /// `<w:p>` for one paragraph: its properties, then its runs, with the
    /// list marker taken off the front when the numbering carries it instead.
    private func paragraphXML(_ paragraph: Paragraph, counters: inout ListCounters) -> String {
        let markAttributes = paragraphMarkAttributes(paragraph)
        let list = lists.placement(for: paragraph, counters: &counters)
        var content = paragraph.content
        if let list {
            content = strippingListMarker(from: content, list: list)
        }

        var xml = "<w:p>"
        xml += paragraphPropertiesXML(paragraph, list: list, markAttributes: markAttributes)

        if let rule = markAttributes[.horizontalRule] as? HorizontalRule
            ?? (content.length > 0 ? attributed.attribute(.horizontalRule, at: content.location, effectiveRange: nil) as? HorizontalRule : nil) {
            xml += horizontalRuleXML(rule)
        }

        xml += runsXML(in: content)
        xml += "</w:p>"
        return xml
    }

    /// The attributes on the paragraph mark — the separator when there is one,
    /// otherwise the last character. Word sizes an empty paragraph by them.
    private func paragraphMarkAttributes(_ paragraph: Paragraph) -> [NSAttributedString.Key: Any] {
        guard paragraph.full.length > 0 else { return [:] }
        return attributed.attributes(at: NSMaxRange(paragraph.full) - 1, effectiveRange: nil)
    }

    private func paragraphPropertiesXML(
        _ paragraph: Paragraph,
        list: ListCatalog.Placement?,
        markAttributes: [NSAttributedString.Key: Any]
    ) -> String {
        let style = paragraph.style
        var xml = "<w:pPr>"
        if list != nil {
            xml += "<w:pStyle w:val=\"ListParagraph\"/>"
        }
        if let list {
            xml += "<w:numPr><w:ilvl w:val=\"\(list.depth)\"/><w:numId w:val=\"\(list.numId)\"/></w:numPr>"
        }
        if let borders = markAttributes[.paragraphBorders] as? ParagraphBorders
            ?? (paragraph.content.length > 0
                ? attributed.attribute(.paragraphBorders, at: paragraph.content.location, effectiveRange: nil) as? ParagraphBorders
                : nil),
            !borders.isEmpty {
            xml += paragraphBordersXML(borders)
        }
        if let style {
            xml += tabsXML(style)
            if style.baseWritingDirection == .rightToLeft {
                xml += "<w:bidi/>"
            }
            xml += spacingXML(style, font: markAttributes[.font] as? NSFont ?? defaultFont)
            xml += indentXML(style, isListItem: list != nil)
            if let alignment = Self.justification(style.alignment) {
                xml += "<w:jc w:val=\"\(alignment)\"/>"
            }
        }
        // The paragraph mark's own run properties, so an empty paragraph keeps
        // the height of the font it was typed in.
        let mark = RunProperties(attributes: markAttributes, defaultFont: defaultFont, rightToLeft: style?.baseWritingDirection == .rightToLeft)
        xml += mark.xml(inHyperlink: false)
        xml += "</w:pPr>"
        return xml
    }

    private static func justification(_ alignment: NSTextAlignment) -> String? {
        switch alignment {
        case .left: "left"
        case .center: "center"
        case .right: "right"
        case .justified: "both"
        default: nil
        }
    }

    /// Word's indents in twentieths: `left` is where every line but the first
    /// starts (`headIndent`); the first line is `firstLine` further in or
    /// `hanging` further out. A `tailIndent` of zero or less is measured from
    /// the right edge, a positive one from the left — which is AppKit's rule.
    private func indentXML(_ style: NSParagraphStyle, isListItem: Bool) -> String {
        let head = style.headIndent
        let first = style.firstLineHeadIndent
        let tail = style.tailIndent
        var right: CGFloat = 0
        if tail < 0 {
            right = -tail
        } else if tail > 0 {
            right = max(layout.textWidth - tail, 0)
        }
        // A list paragraph with no indents of its own takes the level's.
        if isListItem, head == 0, first == 0, right == 0 { return "" }
        guard head != 0 || first != 0 || right != 0 else { return "" }

        var xml = "<w:ind"
        xml += " w:left=\"\(twips(head))\""
        if right != 0 { xml += " w:right=\"\(twips(right))\"" }
        if first > head {
            xml += " w:firstLine=\"\(twips(first - head))\""
        } else if first < head {
            xml += " w:hanging=\"\(twips(head - first))\""
        }
        xml += "/>"
        return xml
    }

    /// Paragraph spacing, and the line rule. Word has one knob with three
    /// meanings, AppKit has four properties, and they line up like this:
    ///
    /// - `lineHeightMultiple` is Word's *multiple*: `w:line` in 240ths, `auto`.
    /// - `minimumLineHeight == maximumLineHeight` (both set) is *exactly*,
    ///   and a maximum alone is treated the same, since Word has no ceiling
    ///   without a floor.
    /// - a `minimumLineHeight` alone is *at least*.
    /// - `lineSpacing` — extra points between lines — has no Word equivalent,
    ///   so it becomes *at least* the font's own line height plus the extra,
    ///   which is what the paragraph measures on screen.
    private func spacingXML(_ style: NSParagraphStyle, font: NSFont) -> String {
        let before = twips(style.paragraphSpacingBefore)
        let after = twips(style.paragraphSpacing)
        var line: Int?
        var rule: String?

        if style.lineHeightMultiple > 0 {
            line = Int((240 * style.lineHeightMultiple).rounded())
            rule = "auto"
        } else if style.maximumLineHeight > 0, style.minimumLineHeight == style.maximumLineHeight || style.minimumLineHeight == 0 {
            line = twips(style.maximumLineHeight)
            rule = "exact"
        } else if style.minimumLineHeight > 0 {
            line = twips(style.minimumLineHeight)
            rule = "atLeast"
        } else if style.lineSpacing > 0 {
            let fontHeight = ceil(font.ascender) - floor(font.descender) + ceil(font.leading)
            line = twips(fontHeight + style.lineSpacing)
            rule = "atLeast"
        }

        guard before != 0 || after != 0 || line != nil else { return "" }
        var xml = "<w:spacing"
        if before != 0 { xml += " w:before=\"\(before)\"" }
        if after != 0 { xml += " w:after=\"\(after)\"" }
        if let line, let rule {
            xml += " w:line=\"\(line)\" w:lineRule=\"\(rule)\""
        }
        xml += "/>"
        return xml
    }

    /// Explicit tab stops — but not AppKit's twelve default ones, which every
    /// paragraph style carries and which would otherwise mask Word's own
    /// default interval.
    private func tabsXML(_ style: NSParagraphStyle) -> String {
        let stops = style.tabStops
        guard !stops.isEmpty, stops != NSParagraphStyle.default.tabStops else { return "" }
        var xml = "<w:tabs>"
        for stop in stops.sorted(by: { $0.location < $1.location }) {
            let kind: String
            if stop.options[.columnTerminators] != nil {
                kind = "decimal"
            } else {
                switch stop.alignment {
                case .center: kind = "center"
                case .right: kind = "right"
                default: kind = "left"
                }
            }
            xml += "<w:tab w:val=\"\(kind)\" w:pos=\"\(twips(stop.location))\"/>"
        }
        xml += "</w:tabs>"
        return xml
    }

    /// `<w:pBdr>`: the edges in the order the schema lists them, sizes in
    /// eighths of a point, the gap in whole points, and `auto` for a colour
    /// that follows the text.
    private func paragraphBordersXML(_ borders: ParagraphBorders) -> String {
        var xml = "<w:pBdr>"
        let edges: [(String, ParagraphBorder?)] = [
            ("top", borders.top), ("left", borders.left), ("bottom", borders.bottom),
            ("right", borders.right), ("between", borders.between),
        ]
        for (name, border) in edges {
            guard let border else { continue }
            let size = max(Int((border.width * 8).rounded()), 2)
            let space = max(Int(border.space.rounded()), 0)
            let color = border.color.flatMap(Self.hex) ?? "auto"
            xml += "<w:\(name) w:val=\"\(XML.escape(border.style.rawValue))\" w:sz=\"\(size)\" w:space=\"\(space)\" w:color=\"\(color)\"/>"
        }
        xml += "</w:pBdr>"
        return xml
    }

    /// Word's legacy horizontal line: a VML rectangle flagged `o:hr`. A
    /// fractional width is `o:hrpct`; a width in points goes in the style; the
    /// full-width default is what Word calls a standard rule.
    private func horizontalRuleXML(_ rule: HorizontalRule) -> String {
        ruleCount += 1
        var attributes: [(String, String)] = [("id", "_x0000_i\(1024 + ruleCount)")]
        let height = String(format: "%gpt", Double(rule.height))
        var percent: Int?
        switch rule.width {
        case let .fraction(fraction):
            let clamped = max(min(fraction, 1), 0)
            attributes.append(("style", "width:0;height:\(height)"))
            if clamped < 1 { percent = Int((clamped * 100).rounded()) }
        case let .points(points):
            attributes.append(("style", String(format: "width:%gpt;height:%@", Double(max(points, 0)), height)))
        }
        let align: String = switch rule.alignment {
        case .left: "left"
        case .right: "right"
        default: "center"
        }
        attributes.append(("o:hralign", align))
        if let percent { attributes.append(("o:hrpct", String(percent))) }
        if case let .fraction(fraction) = rule.width, fraction >= 1 { attributes.append(("o:hrstd", "t")) }
        if rule.isFlat { attributes.append(("o:hrnoshade", "t")) }
        attributes.append(("o:hr", "t"))
        attributes.append(("fillcolor", "#" + (Self.hex(rule.resolvedColor) ?? "a0a0a0").lowercased()))
        attributes.append(("stroked", "f"))

        var xml = "<w:r><w:pict><v:rect"
        for (name, value) in attributes {
            xml += " \(name)=\"\(XML.escape(value))\""
        }
        xml += "/></w:pict></w:r>"
        return xml
    }

    // MARK: - List markers in the text

    /// Drops a literal marker from the head of a list paragraph. Two shapes
    /// count: characters a reader flagged with `.listMarker`, and the exact
    /// marker Word would draw for this item — with or without a trailing full
    /// stop or bracket, optionally led by a tab — followed by a tab, which is
    /// how AppKit's own readers bake a marker into the string.
    private func strippingListMarker(from content: NSRange, list: ListCatalog.Placement) -> NSRange {
        guard content.length > 0 else { return content }

        var flagged = NSRange(location: NSNotFound, length: 0)
        if let value = attributed.attribute(.listMarker, at: content.location, longestEffectiveRange: &flagged, in: content),
           Self.isTruthy(value), flagged.location == content.location, flagged.length > 0 {
            let cut = min(flagged.length, content.length)
            return NSRange(location: content.location + cut, length: content.length - cut)
        }

        let text = string.substring(with: content)
        var scanner = Substring(text)
        if scanner.first == "\t" { scanner = scanner.dropFirst() }
        let marker = list.list.marker(forItemNumber: list.itemNumber)
        guard !marker.isEmpty, scanner.hasPrefix(marker) else { return content }
        scanner = scanner.dropFirst(marker.count)
        if let last = marker.last, !".)".contains(last), let next = scanner.first, ".)".contains(next) {
            scanner = scanner.dropFirst()
        }
        guard scanner.first == "\t" else { return content }
        scanner = scanner.dropFirst()
        let consumed = (text as NSString).length - (String(scanner) as NSString).length
        return NSRange(location: content.location + consumed, length: content.length - consumed)
    }

    private static func isTruthy(_ value: Any) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        return true
    }

    // MARK: - Runs

    /// The runs of one paragraph, with hyperlinks wrapping the runs that
    /// share a destination.
    private func runsXML(in content: NSRange) -> String {
        guard content.length > 0 else { return "" }
        var pieces: [(NSRange, [NSAttributedString.Key: Any])] = []
        attributed.enumerateAttributes(in: content, options: []) { attributes, range, _ in
            pieces.append((range, attributes))
        }

        var xml = ""
        var openLink: String?
        for (range, attributes) in pieces {
            let link = Self.hyperlinkTarget(attributes[.link])
            let key = link.map { "\($0)" }
            if key != openLink {
                if openLink != nil { xml += "</w:hyperlink>" }
                openLink = nil
                if let link {
                    xml += hyperlinkOpenXML(link)
                    openLink = key
                }
            }
            xml += runXML(range: range, attributes: attributes, inHyperlink: openLink != nil)
        }
        if openLink != nil { xml += "</w:hyperlink>" }
        return xml
    }

    private enum HyperlinkTarget: CustomStringConvertible {
        case external(String)
        case anchor(String)

        var description: String {
            switch self {
            case let .external(url): "e:" + url
            case let .anchor(name): "a:" + name
            }
        }
    }

    /// Where a `.link` points, as Word needs it spelled: a bookmark for a
    /// fragment-only link, otherwise an absolute URI. Links that can't be made
    /// into either are written as plain text rather than as a relationship
    /// Word would refuse.
    private static func hyperlinkTarget(_ value: Any?) -> HyperlinkTarget? {
        guard let value else { return nil }
        let raw: String
        if let url = value as? URL {
            raw = url.absoluteString
        } else if let text = value as? String {
            raw = text
        } else if let text = value as? NSString {
            raw = text as String
        } else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") {
            let name = String(trimmed.dropFirst())
            return name.isEmpty ? nil : .anchor(name)
        }
        if let url = URL(string: trimmed), url.scheme != nil {
            return .external(url.absoluteString)
        }
        if trimmed.contains("@"), !trimmed.contains("/"), let url = URL(string: "mailto:" + trimmed) {
            return .external(url.absoluteString)
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        if let url = URL(string: encoded), url.scheme != nil {
            return .external(url.absoluteString)
        }
        // A bare host or path: Word treats it as a web address.
        if let url = URL(string: "http://" + encoded), url.host != nil {
            return .external(url.absoluteString)
        }
        return nil
    }

    private func hyperlinkOpenXML(_ target: HyperlinkTarget) -> String {
        switch target {
        case let .external(url):
            let id = addRelationship(type: Namespace.relHyperlink, target: url, external: true)
            return "<w:hyperlink r:id=\"\(id)\" w:history=\"1\">"
        case let .anchor(name):
            return "<w:hyperlink w:anchor=\"\(XML.escape(name))\" w:history=\"1\">"
        }
    }

    /// One attribute run: a picture, or text split at the characters Word
    /// spells as elements — tabs, line breaks, page breaks — with the rest
    /// escaped into `<w:t>`. Control characters other than tab are dropped;
    /// XML can't carry them and Word would refuse the file.
    private func runXML(range: NSRange, attributes: [NSAttributedString.Key: Any], inHyperlink: Bool) -> String {
        let properties = RunProperties(attributes: attributes, defaultFont: defaultFont, rightToLeft: (attributes[.paragraphStyle] as? NSParagraphStyle)?.baseWritingDirection == .rightToLeft)
        let propertiesXML = properties.xml(inHyperlink: inHyperlink)

        if let attachment = attributes[.attachment] as? NSTextAttachment {
            return drawingRunXML(attachment, properties: propertiesXML)
        }

        let text = string.substring(with: range)
        var xml = ""
        var body = ""
        var pending = ""

        func flushText() {
            guard !pending.isEmpty else { return }
            body += "<w:t xml:space=\"preserve\">" + XML.escape(pending) + "</w:t>"
            pending = ""
        }
        func flushRun() {
            flushText()
            guard !body.isEmpty else { return }
            xml += "<w:r>" + propertiesXML + body + "</w:r>"
            body = ""
        }

        for scalar in text.unicodeScalars {
            switch scalar {
            case "\t":
                flushText()
                body += "<w:tab/>"
            case "\u{2028}", "\u{000B}", "\u{0085}":
                flushText()
                body += "<w:br/>"
            case "\u{000C}":
                flushRun()
                xml += "<w:r>" + propertiesXML + "<w:br w:type=\"page\"/></w:r>"
            case "\u{FFFC}":
                // An attachment character with no attachment: nothing to draw.
                continue
            default:
                if XML.isAllowed(scalar) {
                    pending.unicodeScalars.append(scalar)
                }
            }
        }
        flushRun()
        return xml
    }

    // MARK: - Pictures

    /// An inline picture: the bytes go to `word/media`, the run gets a
    /// DrawingML frame sized from the attachment's bounds in EMU.
    private func drawingRunXML(_ attachment: NSTextAttachment, properties: String) -> String {
        guard let picture = Picture(attachment) else { return "" }
        let name = mediaName(for: picture)
        let id = addRelationship(type: Namespace.relImage, target: "media/" + name)
        drawingCount += 1

        let cx = Int((picture.size.width * 12_700).rounded())
        let cy = Int((picture.size.height * 12_700).rounded())
        var xml = "<w:r>" + properties + "<w:drawing>"
        xml += "<wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\">"
        xml += "<wp:extent cx=\"\(cx)\" cy=\"\(cy)\"/>"
        xml += "<wp:effectExtent l=\"0\" t=\"0\" r=\"0\" b=\"0\"/>"
        xml += "<wp:docPr id=\"\(drawingCount)\" name=\"Picture \(drawingCount)\"/>"
        xml += "<wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect=\"1\"/></wp:cNvGraphicFramePr>"
        xml += "<a:graphic><a:graphicData uri=\"\(Namespace.pic)\">"
        xml += "<pic:pic>"
        xml += "<pic:nvPicPr><pic:cNvPr id=\"0\" name=\"\(XML.escape(name))\"/><pic:cNvPicPr/></pic:nvPicPr>"
        xml += "<pic:blipFill><a:blip r:embed=\"\(id)\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>"
        xml += "<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"\(cx)\" cy=\"\(cy)\"/></a:xfrm>"
        xml += "<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr>"
        xml += "</pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>"
        return xml
    }

    /// The media part for a picture — one per distinct set of bytes, so a
    /// logo pasted ten times is stored once.
    private func mediaName(for picture: Picture) -> String {
        if let existing = mediaByBytes[picture.data] { return existing }
        let name = "image\(media.count + 1).\(picture.fileExtension)"
        media.append((name, picture.data))
        mediaByBytes[picture.data] = name
        return name
    }

    /// The bytes and size of a picture attachment.
    ///
    /// The file's own bytes are kept whenever the wrapper has them — a JPEG
    /// stays a JPEG — and only a picture that exists solely as an `NSImage` is
    /// re-encoded, as PNG. An attachment with neither is not a picture.
    private struct Picture {
        let data: Data
        let fileExtension: String
        let size: NSSize

        init?(_ attachment: NSTextAttachment) {
            var bytes: Data?
            var ext: String?
            if let wrapper = attachment.fileWrapper, wrapper.isRegularFile, let contents = wrapper.regularFileContents, !contents.isEmpty {
                bytes = contents
                ext = Self.knownExtension(of: (wrapper.preferredFilename ?? wrapper.filename ?? "").lowercased())
                    ?? Self.sniffedExtension(of: contents)
                if ext == nil {
                    // Bytes in a format Word doesn't take (PDF, HEIC…): re-encode.
                    if let image = NSImage(data: contents), let png = Self.png(image) {
                        bytes = png
                        ext = "png"
                    } else {
                        bytes = nil
                    }
                }
            }
            // The cell's image is not consulted: `NSCell` is main-actor-bound,
            // and every reader in the app puts the bytes in the wrapper anyway.
            if bytes == nil, let image = attachment.image, let png = Self.png(image) {
                bytes = png
                ext = "png"
            }
            guard let data = bytes, let fileExtension = ext else { return nil }
            self.data = data
            self.fileExtension = fileExtension

            var size = attachment.bounds.size
            if size.width <= 0 || size.height <= 0 {
                size = Self.naturalSize(of: data)
            }
            if size.width <= 0 || size.height <= 0 {
                size = NSSize(width: 100, height: 100)
            }
            self.size = size
        }

        private static let extensions: Set<String> = ["png", "jpeg", "jpg", "gif", "tiff", "tif", "bmp", "emf"]

        private static func knownExtension(of filename: String) -> String? {
            let ext = (filename as NSString).pathExtension
            return extensions.contains(ext) ? ext : nil
        }

        private static func sniffedExtension(of data: Data) -> String? {
            guard data.count >= 8 else { return nil }
            let head = [UInt8](data.prefix(8))
            if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
            if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpeg" }
            if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
            if head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return "tiff" }
            if head.starts(with: [0x42, 0x4D]) { return "bmp" }
            if head.starts(with: [0x01, 0x00, 0x00, 0x00]), data.count > 44,
               [UInt8](data[40 ..< 44]) == [0x20, 0x45, 0x4D, 0x46] { return "emf" }
            return nil
        }

        private static func png(_ image: NSImage) -> Data? {
            guard let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff)
            else { return nil }
            return bitmap.representation(using: .png, properties: [:])
        }

        /// The picture's own size at 72 dpi — its pixel grid, in points.
        private static func naturalSize(of data: Data) -> NSSize {
            guard let bitmap = NSBitmapImageRep(data: data) else {
                return NSImage(data: data)?.size ?? .zero
            }
            return NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        }
    }

    // MARK: - Tables

    /// `<w:tbl>` for the paragraphs of one `NSTextTable`: rows in order, cells
    /// in column order, spans as `w:gridSpan` and `w:vMerge`, and empty cells
    /// where the source left holes so the grid is always complete.
    private func tableXML(_ paragraphs: ArraySlice<Paragraph>, table: NSTextTable, counters: inout ListCounters) -> String {
        // Group consecutive paragraphs by the cell they sit in.
        var cells: [TableCell] = []
        for paragraph in paragraphs {
            guard let block = paragraph.cell else { continue }
            if let last = cells.last, last.row == block.startingRow, last.column == block.startingColumn {
                cells[cells.count - 1].paragraphs.append(paragraph)
            } else {
                cells.append(TableCell(block: block, paragraphs: [paragraph]))
            }
        }
        guard !cells.isEmpty else { return "" }

        let columnCount = max(table.numberOfColumns, cells.map { $0.column + $0.columnSpan }.max() ?? 1, 1)
        let widths = columnWidths(cells: cells, columnCount: columnCount)

        // Where every cell and every continuation of a row span lands.
        enum Occupant { case cell(Int), continuation(Int) }
        var grid: [Int: [Int: Occupant]] = [:]
        for (index, cell) in cells.enumerated() {
            for row in cell.row ..< cell.row + cell.rowSpan {
                for column in cell.column ..< min(cell.column + cell.columnSpan, columnCount) {
                    if grid[row]?[column] == nil {
                        grid[row, default: [:]][column] = row == cell.row ? .cell(index) : .continuation(index)
                    }
                }
            }
        }

        var xml = "<w:tbl>"
        xml += tablePropertiesXML(table: table, cells: cells, widths: widths)
        xml += "<w:tblGrid>"
        for width in widths { xml += "<w:gridCol w:w=\"\(width)\"/>" }
        xml += "</w:tblGrid>"

        for row in grid.keys.sorted() {
            xml += "<w:tr>"
            let occupants = grid[row] ?? [:]
            var column = 0
            while column < columnCount {
                switch occupants[column] {
                case let .cell(index):
                    let cell = cells[index]
                    let span = max(min(cell.columnSpan, columnCount - column), 1)
                    xml += cellXML(cell, span: span, widths: widths[column ..< column + span], merge: cell.rowSpan > 1 ? "restart" : nil, counters: &counters)
                    column += span
                case let .continuation(index):
                    let cell = cells[index]
                    let span = max(min(cell.columnSpan, columnCount - column), 1)
                    xml += cellXML(cell, span: span, widths: widths[column ..< column + span], merge: "continue", counters: &counters, empty: true)
                    column += span
                case nil:
                    xml += emptyCellXML(width: widths[column])
                    column += 1
                }
            }
            xml += "</w:tr>"
        }
        xml += "</w:tbl>"
        return xml
    }

    private struct TableCell {
        let block: NSTextTableBlock
        var paragraphs: [Paragraph]

        var row: Int { block.startingRow }
        var column: Int { block.startingColumn }
        var rowSpan: Int { max(block.rowSpan, 1) }
        var columnSpan: Int { max(block.columnSpan, 1) }
    }

    /// Column widths in twentieths: the blocks' own where they are absolute,
    /// the rest of the text width shared equally otherwise.
    private func columnWidths(cells: [TableCell], columnCount: Int) -> [Int] {
        var known: [Int: CGFloat] = [:]
        for cell in cells where cell.columnSpan == 1 && cell.column < columnCount {
            if known[cell.column] == nil, cell.block.valueType(for: .width) == .absoluteValueType {
                let width = cell.block.value(for: .width)
                if width > 0 { known[cell.column] = width }
            }
        }
        let remaining = max(layout.textWidth - known.values.reduce(0, +), 0)
        let unknownCount = columnCount - known.count
        let share = unknownCount > 0 ? remaining / CGFloat(unknownCount) : 0
        return (0 ..< columnCount).map { column in
            max(twips(known[column] ?? share), 1)
        }
    }

    private func tablePropertiesXML(table: NSTextTable, cells: [TableCell], widths: [Int]) -> String {
        var xml = "<w:tblPr><w:tblStyle w:val=\"TableGrid\"/>"
        switch table.valueType(for: .width) {
        case .absoluteValueType where table.value(for: .width) > 0:
            xml += "<w:tblW w:w=\"\(twips(table.value(for: .width)))\" w:type=\"dxa\"/>"
        case .percentageValueType where table.value(for: .width) > 0:
            xml += "<w:tblW w:w=\"\(Int((table.value(for: .width) * 50).rounded()))\" w:type=\"pct\"/>"
        default:
            xml += "<w:tblW w:w=\"0\" w:type=\"auto\"/>"
        }

        // The table's borders follow its first cell; each cell then states its
        // own, which Word draws in preference.
        if let first = cells.first {
            let width = first.block.width(for: .border, edge: .minY)
            xml += "<w:tblBorders>"
            for edge in ["top", "left", "bottom", "right", "insideH", "insideV"] {
                if width > 0 {
                    let color = first.block.borderColor(for: .minY).flatMap(Self.hex) ?? "auto"
                    xml += "<w:\(edge) w:val=\"single\" w:sz=\"\(Self.borderSize(width))\" w:space=\"0\" w:color=\"\(color)\"/>"
                } else {
                    xml += "<w:\(edge) w:val=\"none\" w:sz=\"0\" w:space=\"0\" w:color=\"auto\"/>"
                }
            }
            xml += "</w:tblBorders>"
        }

        let fixed = cells.contains { $0.block.valueType(for: .width) == .absoluteValueType && $0.block.value(for: .width) > 0 }
        if fixed { xml += "<w:tblLayout w:type=\"fixed\"/>" }
        xml += "<w:tblLook w:val=\"04A0\" w:firstRow=\"1\" w:lastRow=\"0\" w:firstColumn=\"1\" w:lastColumn=\"0\" w:noHBand=\"0\" w:noVBand=\"1\"/>"
        xml += "</w:tblPr>"
        return xml
    }

    private static func borderSize(_ width: CGFloat) -> Int {
        max(Int((width * 8).rounded()), 2)
    }

    private func cellXML(_ cell: TableCell, span: Int, widths: ArraySlice<Int>, merge: String?, counters: inout ListCounters, empty: Bool = false) -> String {
        let block = cell.block
        var xml = "<w:tc><w:tcPr>"
        switch block.valueType(for: .width) {
        case .absoluteValueType where block.value(for: .width) > 0:
            xml += "<w:tcW w:w=\"\(twips(block.value(for: .width)))\" w:type=\"dxa\"/>"
        case .percentageValueType where block.value(for: .width) > 0:
            xml += "<w:tcW w:w=\"\(Int((block.value(for: .width) * 50).rounded()))\" w:type=\"pct\"/>"
        default:
            xml += "<w:tcW w:w=\"\(widths.reduce(0, +))\" w:type=\"dxa\"/>"
        }
        if span > 1 { xml += "<w:gridSpan w:val=\"\(span)\"/>" }
        if let merge { xml += "<w:vMerge w:val=\"\(merge)\"/>" }

        xml += "<w:tcBorders>"
        let edges: [(String, NSRectEdge)] = [("top", .minY), ("left", .minX), ("bottom", .maxY), ("right", .maxX)]
        for (name, edge) in edges {
            let width = block.width(for: .border, edge: edge)
            if width > 0 {
                let color = block.borderColor(for: edge).flatMap(Self.hex) ?? "auto"
                xml += "<w:\(name) w:val=\"single\" w:sz=\"\(Self.borderSize(width))\" w:space=\"0\" w:color=\"\(color)\"/>"
            } else {
                xml += "<w:\(name) w:val=\"nil\"/>"
            }
        }
        xml += "</w:tcBorders>"

        if let fill = block.backgroundColor.flatMap(Self.hex) {
            xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(fill)\"/>"
        }

        let padding = edges.map { ($0.0, block.width(for: .padding, edge: $0.1)) }
        if padding.contains(where: { $0.1 > 0 }) {
            xml += "<w:tcMar>"
            for (name, value) in padding where value > 0 {
                xml += "<w:\(name) w:w=\"\(twips(value))\" w:type=\"dxa\"/>"
            }
            xml += "</w:tcMar>"
        }
        xml += "</w:tcPr>"

        if empty {
            xml += "<w:p/>"
        } else {
            for paragraph in cell.paragraphs {
                xml += paragraphXML(paragraph, counters: &counters)
            }
        }
        xml += "</w:tc>"
        return xml
    }

    private func emptyCellXML(width: Int) -> String {
        "<w:tc><w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/></w:tcPr><w:p/></w:tc>"
    }

    // MARK: - Other parts

    private func contentTypesXML() -> String {
        var xml = XML.header
        xml += "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
        let defaults: [(String, String)] = [
            ("rels", "application/vnd.openxmlformats-package.relationships+xml"),
            ("xml", "application/xml"),
            ("png", "image/png"),
            ("jpeg", "image/jpeg"),
            ("jpg", "image/jpeg"),
            ("gif", "image/gif"),
            ("tiff", "image/tiff"),
            ("tif", "image/tiff"),
            ("bmp", "image/bmp"),
            ("emf", "image/x-emf"),
        ]
        for (ext, type) in defaults {
            xml += "<Default Extension=\"\(ext)\" ContentType=\"\(type)\"/>"
        }
        var overrides: [(String, String)] = [
            ("/word/document.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"),
            ("/word/styles.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"),
            ("/word/settings.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.settings+xml"),
        ]
        if !lists.isEmpty {
            overrides.append(("/word/numbering.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"))
        }
        overrides.append(("/docProps/core.xml", "application/vnd.openxmlformats-package.core-properties+xml"))
        overrides.append(("/docProps/app.xml", "application/vnd.openxmlformats-officedocument.extended-properties+xml"))
        for (part, type) in overrides {
            xml += "<Override PartName=\"\(part)\" ContentType=\"\(type)\"/>"
        }
        xml += "</Types>"
        return xml
    }

    private func packageRelationshipsXML() -> String {
        var xml = XML.header
        xml += "<Relationships xmlns=\"\(Namespace.packageRelationships)\">"
        xml += "<Relationship Id=\"rId1\" Type=\"\(Namespace.relOfficeDocument)\" Target=\"word/document.xml\"/>"
        xml += "<Relationship Id=\"rId2\" Type=\"\(Namespace.relCoreProperties)\" Target=\"docProps/core.xml\"/>"
        xml += "<Relationship Id=\"rId3\" Type=\"\(Namespace.relExtendedProperties)\" Target=\"docProps/app.xml\"/>"
        xml += "</Relationships>"
        return xml
    }

    private func documentRelationshipsXML() -> String {
        var xml = XML.header
        xml += "<Relationships xmlns=\"\(Namespace.packageRelationships)\">"
        for relationship in relationships {
            xml += "<Relationship Id=\"\(relationship.id)\" Type=\"\(relationship.type)\" Target=\"\(XML.escape(relationship.target))\""
            if relationship.isExternal { xml += " TargetMode=\"External\"" }
            xml += "/>"
        }
        xml += "</Relationships>"
        return xml
    }

    /// The style sheet: document defaults from the dominant font, and the few
    /// named styles the body refers to. `Normal` carries no spacing of its
    /// own, because AppKit's paragraphs state theirs explicitly.
    private func stylesXML() -> String {
        let family = XML.escape(RunProperties.wordFamilyName(of: defaultFont))
        let halfPoints = max(Int((defaultFont.pointSize * 2).rounded()), 2)
        var xml = XML.header
        xml += "<w:styles xmlns:w=\"\(Namespace.w)\">"
        xml += "<w:docDefaults><w:rPrDefault><w:rPr>"
        xml += "<w:rFonts w:ascii=\"\(family)\" w:hAnsi=\"\(family)\" w:cs=\"\(family)\" w:eastAsia=\"\(family)\"/>"
        xml += "<w:sz w:val=\"\(halfPoints)\"/><w:szCs w:val=\"\(halfPoints)\"/>"
        xml += "</w:rPr></w:rPrDefault>"
        xml += "<w:pPrDefault><w:pPr><w:spacing w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/></w:pPr></w:pPrDefault>"
        xml += "</w:docDefaults>"

        xml += "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/><w:qFormat/></w:style>"
        xml += "<w:style w:type=\"character\" w:default=\"1\" w:styleId=\"DefaultParagraphFont\"><w:name w:val=\"Default Paragraph Font\"/><w:uiPriority w:val=\"1\"/><w:semiHidden/><w:unhideWhenUsed/></w:style>"
        xml += "<w:style w:type=\"table\" w:default=\"1\" w:styleId=\"TableNormal\"><w:name w:val=\"Normal Table\"/><w:uiPriority w:val=\"99\"/><w:semiHidden/><w:unhideWhenUsed/>"
        xml += "<w:tblPr><w:tblInd w:w=\"0\" w:type=\"dxa\"/><w:tblCellMar><w:top w:w=\"0\" w:type=\"dxa\"/><w:left w:w=\"108\" w:type=\"dxa\"/><w:bottom w:w=\"0\" w:type=\"dxa\"/><w:right w:w=\"108\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr></w:style>"
        xml += "<w:style w:type=\"paragraph\" w:styleId=\"ListParagraph\"><w:name w:val=\"List Paragraph\"/><w:basedOn w:val=\"Normal\"/><w:uiPriority w:val=\"34\"/><w:qFormat/>"
        xml += "<w:pPr><w:ind w:left=\"720\"/><w:contextualSpacing/></w:pPr></w:style>"
        xml += "<w:style w:type=\"character\" w:styleId=\"Hyperlink\"><w:name w:val=\"Hyperlink\"/><w:basedOn w:val=\"DefaultParagraphFont\"/><w:uiPriority w:val=\"99\"/><w:unhideWhenUsed/>"
        xml += "<w:rPr><w:color w:val=\"0563C1\" w:themeColor=\"hyperlink\"/><w:u w:val=\"single\"/></w:rPr></w:style>"
        xml += "<w:style w:type=\"table\" w:styleId=\"TableGrid\"><w:name w:val=\"Table Grid\"/><w:basedOn w:val=\"TableNormal\"/><w:uiPriority w:val=\"39\"/>"
        xml += "<w:tblPr><w:tblBorders>"
        for edge in ["top", "left", "bottom", "right", "insideH", "insideV"] {
            xml += "<w:\(edge) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>"
        }
        xml += "</w:tblBorders></w:tblPr></w:style>"
        xml += "</w:styles>"
        return xml
    }

    private func settingsXML() -> String {
        var xml = XML.header
        xml += "<w:settings xmlns:w=\"\(Namespace.w)\">"
        xml += "<w:defaultTabStop w:val=\"720\"/>"
        xml += "<w:characterSpacingControl w:val=\"doNotCompress\"/>"
        xml += "<w:compat><w:compatSetting w:name=\"compatibilityMode\" w:uri=\"http://schemas.microsoft.com/office/word\" w:val=\"15\"/></w:compat>"
        xml += "</w:settings>"
        return xml
    }

    private func corePropertiesXML() -> String {
        var xml = XML.header
        xml += "<cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\""
        xml += " xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:dcterms=\"http://purl.org/dc/terms/\""
        xml += " xmlns:dcmitype=\"http://purl.org/dc/dcmitype/\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\">"
        func text(_ key: NSAttributedString.DocumentAttributeKey) -> String? {
            if let value = documentAttributes[key] as? String, !value.isEmpty { return value }
            if let values = documentAttributes[key] as? [String] {
                let joined = values.joined(separator: ", ")
                return joined.isEmpty ? nil : joined
            }
            return nil
        }
        if let title = text(.title) { xml += "<dc:title>\(XML.escape(title))</dc:title>" }
        if let subject = text(.subject) { xml += "<dc:subject>\(XML.escape(subject))</dc:subject>" }
        if let author = text(.author) { xml += "<dc:creator>\(XML.escape(author))</dc:creator>" }
        if let keywords = text(.keywords) { xml += "<cp:keywords>\(XML.escape(keywords))</cp:keywords>" }
        if let comment = text(.comment) { xml += "<dc:description>\(XML.escape(comment))</dc:description>" }
        if let editor = text(.editor) { xml += "<cp:lastModifiedBy>\(XML.escape(editor))</cp:lastModifiedBy>" }
        let created = documentAttributes[.creationTime] as? Date ?? date
        let modified = documentAttributes[.modificationTime] as? Date ?? date
        xml += "<dcterms:created xsi:type=\"dcterms:W3CDTF\">\(Self.w3cDate(created))</dcterms:created>"
        xml += "<dcterms:modified xsi:type=\"dcterms:W3CDTF\">\(Self.w3cDate(modified))</dcterms:modified>"
        if let category = text(.category) { xml += "<cp:category>\(XML.escape(category))</cp:category>" }
        xml += "</cp:coreProperties>"
        return xml
    }

    private func appPropertiesXML() -> String {
        var xml = XML.header
        xml += "<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\""
        xml += " xmlns:vt=\"http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes\">"
        xml += "<Application>betterTextEdit</Application>"
        if let company = documentAttributes[.company] as? String, !company.isEmpty {
            xml += "<Company>\(XML.escape(company))</Company>"
        }
        if let manager = documentAttributes[.manager] as? String, !manager.isEmpty {
            xml += "<Manager>\(XML.escape(manager))</Manager>"
        }
        xml += "</Properties>"
        return xml
    }

    /// `2026-09-06T12:00:00Z`, the W3CDTF form Word writes. A formatter per
    /// call: there are two dates in a document, and a shared one isn't Sendable.
    private static func w3cDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    // MARK: - Helpers

    /// The face most of the document's characters are set in.
    private static func dominantFont(in attributed: NSAttributedString) -> NSFont {
        var counts: [String: (font: NSFont, count: Int)] = [:]
        attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length), options: []) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let key = "\(RunProperties.wordFamilyName(of: font))/\(font.pointSize)"
            counts[key, default: (font, 0)].count += range.length
        }
        let best = counts.max { lhs, rhs in
            (lhs.value.count, rhs.key) < (rhs.value.count, lhs.key)
        }
        return best?.value.font ?? NSFont.userFont(ofSize: 12) ?? NSFont.systemFont(ofSize: 12)
    }

    /// `RRGGBB` in sRGB, or nil for a colour that has no such thing (a
    /// pattern). Dynamic system colours are resolved in the light appearance,
    /// so text that is "label colour" comes out black, not white.
    static func hex(_ color: NSColor) -> String? {
        var resolved: NSColor?
        if color.type == .catalog, let aqua = NSAppearance(named: .aqua) {
            aqua.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB)
            }
        } else {
            resolved = color.usingColorSpace(.sRGB)
        }
        guard let rgb = resolved else { return nil }
        let clamp = { (component: CGFloat) -> Int in Int((max(min(component, 1), 0) * 255).rounded()) }
        return String(format: "%02X%02X%02X", clamp(rgb.redComponent), clamp(rgb.greenComponent), clamp(rgb.blueComponent))
    }

    private func twips(_ points: CGFloat) -> Int {
        Int((points * 20).rounded())
    }
}

// MARK: - Run properties

/// The character formatting of one run, spelled as `<w:rPr>` with its children
/// in schema order.
private struct RunProperties {
    let family: String
    let bold: Bool
    let italic: Bool
    let halfPoints: Int
    let color: String?
    let underline: String?
    let underlineColor: String?
    let strike: Bool
    let doubleStrike: Bool
    let outline: Bool
    let shadow: Bool
    let spacingTwips: Int?
    let shading: String?
    let vertAlign: String?
    let rightToLeft: Bool
    /// True when the run states a colour of its own, which a hyperlink keeps
    /// instead of taking the Hyperlink style's blue.
    var hasOwnColor: Bool { color != nil }

    init(attributes: [NSAttributedString.Key: Any], defaultFont: NSFont, rightToLeft: Bool) {
        let font = attributes[.font] as? NSFont ?? defaultFont
        family = Self.wordFamilyName(of: font)
        let traits = font.fontDescriptor.symbolicTraits
        let weight = (font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
        bold = traits.contains(.bold) || weight >= NSFont.Weight.semibold.rawValue
        italic = traits.contains(.italic)
        halfPoints = max(Int((font.pointSize * 2).rounded()), 1)

        if let value = attributes[.foregroundColor] as? NSColor, !Self.isAutomaticTextColor(value) {
            color = PackageBuilder.hex(value)
        } else {
            color = nil
        }

        let underlineStyle = (attributes[.underlineStyle] as? NSNumber)?.intValue ?? 0
        underline = Self.underlineValue(underlineStyle)
        underlineColor = underline != nil ? (attributes[.underlineColor] as? NSColor).flatMap(PackageBuilder.hex) : nil

        let strikeStyle = (attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0
        doubleStrike = strikeStyle & 0x0F == NSUnderlineStyle.double.rawValue
        strike = strikeStyle & 0x0F != 0 && !doubleStrike

        let strokeWidth = (attributes[.strokeWidth] as? NSNumber)?.doubleValue ?? 0
        outline = strokeWidth > 0
        shadow = attributes[.shadow] is NSShadow

        if let kern = (attributes[.kern] as? NSNumber)?.doubleValue, kern != 0 {
            spacingTwips = Int((kern * 20).rounded())
        } else {
            spacingTwips = nil
        }

        shading = (attributes[.backgroundColor] as? NSColor).flatMap(PackageBuilder.hex)

        let baseline = (attributes[.baselineOffset] as? NSNumber)?.doubleValue ?? 0
        let superscript = (attributes[.superscript] as? NSNumber)?.intValue ?? 0
        if superscript > 0 || (superscript == 0 && baseline > 0) {
            vertAlign = "superscript"
        } else if superscript < 0 || (superscript == 0 && baseline < 0) {
            vertAlign = "subscript"
        } else {
            vertAlign = nil
        }

        self.rightToLeft = rightToLeft
    }

    /// The family name Word will look up. Apple's system faces have private
    /// names (`.AppleSystemUIFont`) nothing else can resolve, so they go out
    /// as the nearest face every Mac has.
    static func wordFamilyName(of font: NSFont) -> String {
        let name = font.familyName ?? font.fontName
        if name.hasPrefix(".") {
            return font.fontDescriptor.symbolicTraits.contains(.monoSpace) ? "Menlo" : "Helvetica Neue"
        }
        return name
    }

    /// The system's text colours mean "whatever the theme says", which in Word
    /// is `auto` — no colour element at all.
    private static func isAutomaticTextColor(_ color: NSColor) -> Bool {
        guard color.type == .catalog else { return false }
        let name = color.colorNameComponent
        return name == "textColor" || name == "labelColor" || name == "controlTextColor"
    }

    /// `w:u` for an `NSUnderlineStyle` raw value: the pattern bits pick the
    /// dotted, dashed and dot-dash families; the style bits pick single,
    /// double, thick, or the heavy form of a pattern.
    private static func underlineValue(_ raw: Int) -> String? {
        let style = raw & 0x0F
        guard style != 0 else { return nil }
        let pattern = raw & 0x0700
        let thick = style == NSUnderlineStyle.thick.rawValue
        let byWord = raw & NSUnderlineStyle.byWord.rawValue != 0
        switch pattern {
        case NSUnderlineStyle.patternDot.rawValue: return thick ? "dottedHeavy" : "dotted"
        case NSUnderlineStyle.patternDash.rawValue: return thick ? "dashedHeavy" : "dash"
        case NSUnderlineStyle.patternDashDot.rawValue: return thick ? "dashDotHeavy" : "dotDash"
        case NSUnderlineStyle.patternDashDotDot.rawValue: return thick ? "dashDotDotHeavy" : "dotDotDash"
        default: break
        }
        if style == NSUnderlineStyle.double.rawValue { return "double" }
        if thick { return "thick" }
        return byWord ? "words" : "single"
    }

    func xml(inHyperlink: Bool) -> String {
        let escapedFamily = XML.escape(family)
        var xml = "<w:rPr>"
        if inHyperlink, !hasOwnColor {
            xml += "<w:rStyle w:val=\"Hyperlink\"/>"
        }
        xml += "<w:rFonts w:ascii=\"\(escapedFamily)\" w:hAnsi=\"\(escapedFamily)\" w:cs=\"\(escapedFamily)\" w:eastAsia=\"\(escapedFamily)\"/>"
        if bold { xml += "<w:b/><w:bCs/>" }
        if italic { xml += "<w:i/><w:iCs/>" }
        if strike { xml += "<w:strike/>" }
        if doubleStrike { xml += "<w:dstrike/>" }
        if outline { xml += "<w:outline/>" }
        if shadow { xml += "<w:shadow/>" }
        if let color { xml += "<w:color w:val=\"\(color)\"/>" }
        if let spacingTwips { xml += "<w:spacing w:val=\"\(spacingTwips)\"/>" }
        xml += "<w:sz w:val=\"\(halfPoints)\"/><w:szCs w:val=\"\(halfPoints)\"/>"
        if let underline {
            xml += "<w:u w:val=\"\(underline)\""
            if let underlineColor { xml += " w:color=\"\(underlineColor)\"" }
            xml += "/>"
        }
        if let shading { xml += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(shading)\"/>" }
        if let vertAlign { xml += "<w:vertAlign w:val=\"\(vertAlign)\"/>" }
        if rightToLeft { xml += "<w:rtl/>" }
        xml += "</w:rPr>"
        return xml
    }
}

// MARK: - Lists

/// Every list in the document and the numbering definition it becomes.
///
/// One `w:abstractNum` per distinct top-level `NSTextList`, with a level for
/// each depth the document actually nests to and Word's own defaults for the
/// rest. Identity is the rule — two paragraphs are in the same list when they
/// share the same top-level list object — softened in one case: consecutive
/// list paragraphs whose top-level lists are different objects with identical
/// settings are one list, because that is what a reader that builds a list per
/// item (as the PDF outline does) means, and the alternative is every item
/// numbered 1.
private final class ListCatalog {
    struct Placement {
        let numId: Int
        let depth: Int
        let list: NSTextList
        let itemNumber: Int
    }

    private struct Entry {
        let top: NSTextList
        var levels: [Int: NSTextList]
    }

    private var entries: [Entry] = []
    private var entryByList: [ObjectIdentifier: Int] = [:]

    var isEmpty: Bool { entries.isEmpty }

    init(paragraphs: [PackageBuilder.Paragraph]) {
        var previousTop: (list: NSTextList, entry: Int)?
        for paragraph in paragraphs {
            guard let lists = paragraph.style?.textLists, let top = lists.first else {
                previousTop = nil
                continue
            }
            let index: Int
            if let known = entryByList[ObjectIdentifier(top)] {
                index = known
            } else if let previous = previousTop, Self.equivalent(previous.list, top) {
                index = previous.entry
                entryByList[ObjectIdentifier(top)] = index
            } else {
                index = entries.count
                entries.append(Entry(top: top, levels: [:]))
                entryByList[ObjectIdentifier(top)] = index
            }
            for (depth, list) in lists.enumerated() where entries[index].levels[depth] == nil {
                entries[index].levels[depth] = list
            }
            previousTop = (top, index)
        }
    }

    private static func equivalent(_ lhs: NSTextList, _ rhs: NSTextList) -> Bool {
        lhs.markerFormat == rhs.markerFormat
            && lhs.listOptions == rhs.listOptions
            && lhs.startingItemNumber == rhs.startingItemNumber
    }

    /// Which list and level a paragraph belongs to, and which item it is —
    /// counting from the list's start and resetting whenever a shallower item
    /// appears, the way Word numbers.
    func placement(for paragraph: PackageBuilder.Paragraph, counters: inout ListCounters) -> Placement? {
        guard let lists = paragraph.style?.textLists, let top = lists.first,
              let index = entryByList[ObjectIdentifier(top)]
        else { return nil }
        let depth = min(lists.count - 1, 8)
        let list = lists[depth]
        let item = counters.next(list: index, depth: depth, start: list.startingItemNumber)
        return Placement(numId: index + 1, depth: depth, list: list, itemNumber: item)
    }

    func xml() -> String {
        var xml = XML.header
        xml += "<w:numbering xmlns:w=\"\(Namespace.w)\">"
        for (index, entry) in entries.enumerated() {
            xml += "<w:abstractNum w:abstractNumId=\"\(index)\"><w:multiLevelType w:val=\"hybridMultilevel\"/>"
            for depth in 0 ..< 9 {
                xml += levelXML(depth: depth, list: entry.levels[depth], top: entry.top)
            }
            xml += "</w:abstractNum>"
        }
        for index in entries.indices {
            xml += "<w:num w:numId=\"\(index + 1)\"><w:abstractNumId w:val=\"\(index)\"/></w:num>"
        }
        xml += "</w:numbering>"
        return xml
    }

    /// One `w:lvl`. A depth the document reaches takes its own list's format;
    /// deeper levels follow Word's defaults for the kind of list the top is —
    /// so that promoting an item in Word later lands on something sensible.
    private func levelXML(depth: Int, list: NSTextList?, top: NSTextList) -> String {
        let marker: Marker
        let start: Int
        if let list {
            marker = Marker(format: list.markerFormat, depth: depth)
            start = max(list.startingItemNumber, 0)
        } else {
            marker = Marker.wordDefault(depth: depth, ordered: top.isOrdered)
            start = 1
        }
        var xml = "<w:lvl w:ilvl=\"\(depth)\">"
        xml += "<w:start w:val=\"\(start)\"/>"
        xml += "<w:numFmt w:val=\"\(marker.numFmt)\"/>"
        xml += "<w:lvlText w:val=\"\(XML.escape(marker.text))\"/>"
        xml += "<w:lvlJc w:val=\"left\"/>"
        xml += "<w:pPr><w:ind w:left=\"\(720 * (depth + 1))\" w:hanging=\"360\"/></w:pPr>"
        if let font = marker.font {
            xml += "<w:rPr><w:rFonts w:ascii=\"\(font)\" w:hAnsi=\"\(font)\" w:hint=\"default\"/></w:rPr>"
        }
        xml += "</w:lvl>"
        return xml
    }

    /// What one level draws: Word's number format, the level text with its
    /// `%n` placeholder, and the symbol font a bullet needs.
    private struct Marker {
        let numFmt: String
        let text: String
        let font: String?

        /// Word's bullets are private-use characters in symbol fonts —
        /// U+F0B7 in Symbol is the disc, U+F0A7 in Wingdings the square —
        /// which is what Word itself writes and what every reader of Word
        /// files, including ours, already knows to draw.
        static let disc = Marker(numFmt: "bullet", text: "\u{F0B7}", font: "Symbol")
        static let circle = Marker(numFmt: "bullet", text: "o", font: "Courier New")
        static let square = Marker(numFmt: "bullet", text: "\u{F0A7}", font: "Wingdings")

        init(numFmt: String, text: String, font: String?) {
            self.numFmt = numFmt
            self.text = text
            self.font = font
        }

        init(format: NSTextList.MarkerFormat, depth: Int) {
            let raw = format.rawValue
            guard let open = raw.firstIndex(of: "{"), let close = raw.firstIndex(of: "}"), open < close else {
                // A literal glyph — "-", "→", anything the author typed.
                self = Marker(numFmt: "bullet", text: raw.isEmpty ? "\u{2022}" : raw, font: nil)
                return
            }
            let name = String(raw[raw.index(after: open) ..< close])
            let prefix = String(raw[..<open])
            let suffix = String(raw[raw.index(after: close)...])
            let placeholder = "%\(depth + 1)"
            switch name {
            case "decimal": self = Marker(numFmt: "decimal", text: prefix + placeholder + suffix, font: nil)
            case "lower-alpha", "lower-latin": self = Marker(numFmt: "lowerLetter", text: prefix + placeholder + suffix, font: nil)
            case "upper-alpha", "upper-latin": self = Marker(numFmt: "upperLetter", text: prefix + placeholder + suffix, font: nil)
            case "lower-roman": self = Marker(numFmt: "lowerRoman", text: prefix + placeholder + suffix, font: nil)
            case "upper-roman": self = Marker(numFmt: "upperRoman", text: prefix + placeholder + suffix, font: nil)
            case "lower-hexadecimal", "upper-hexadecimal", "octal", "decimal-leading-zero":
                self = Marker(numFmt: "decimal", text: prefix + placeholder + suffix, font: nil)
            case "disc": self = .disc
            case "circle": self = .circle
            case "square": self = .square
            case "hyphen": self = Marker(numFmt: "bullet", text: "-", font: nil)
            case "box": self = Marker(numFmt: "bullet", text: "\u{25A1}", font: nil)
            case "check": self = Marker(numFmt: "bullet", text: "\u{2713}", font: nil)
            case "diamond": self = Marker(numFmt: "bullet", text: "\u{25C6}", font: nil)
            default: self = Marker(numFmt: "bullet", text: "\u{2022}", font: nil)
            }
        }

        /// Word's own progression: bullets cycle disc, circle, square; numbers
        /// cycle decimal, lower letter, lower roman.
        static func wordDefault(depth: Int, ordered: Bool) -> Marker {
            if ordered {
                switch depth % 3 {
                case 0: return Marker(numFmt: "decimal", text: "%\(depth + 1).", font: nil)
                case 1: return Marker(numFmt: "lowerLetter", text: "%\(depth + 1).", font: nil)
                default: return Marker(numFmt: "lowerRoman", text: "%\(depth + 1).", font: nil)
                }
            }
            switch depth % 3 {
            case 0: return .disc
            case 1: return .circle
            default: return .square
            }
        }
    }
}

/// Item counters for the body pass: one per list and depth, reset below a
/// shallower item, so the number stripped from a paragraph's text is the one
/// Word will draw there.
private struct ListCounters {
    private var counts: [Int: [Int: Int]] = [:]

    mutating func next(list: Int, depth: Int, start: Int) -> Int {
        var levels = counts[list] ?? [:]
        for deeper in levels.keys where deeper > depth {
            levels[deeper] = nil
        }
        let value = (levels[depth] ?? (start - 1)) + 1
        levels[depth] = value
        counts[list] = levels
        return value
    }
}

// MARK: - XML and namespaces

private enum XML {
    static let header = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    /// Escapes text for an element or an attribute value; the same five
    /// entities serve both, and control characters XML forbids are dropped.
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                if isAllowed(scalar) { out.unicodeScalars.append(scalar) }
            }
        }
        return out
    }

    /// The characters XML 1.0 admits, less the C1 controls Word rejects.
    static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: true
        case 0x20 ... 0x7E: true
        case 0x7F ... 0x9F: false
        case 0xA0 ... 0xD7FF: true
        case 0xE000 ... 0xFFFD: scalar.value != 0xFFFC
        case 0x10000 ... 0x10FFFF: true
        default: false
        }
    }
}

private enum Namespace {
    static let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    static let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
    static let a = "http://schemas.openxmlformats.org/drawingml/2006/main"
    static let pic = "http://schemas.openxmlformats.org/drawingml/2006/picture"
    static let v = "urn:schemas-microsoft-com:vml"
    static let o = "urn:schemas-microsoft-com:office:office"
    static let packageRelationships = "http://schemas.openxmlformats.org/package/2006/relationships"

    static let relOfficeDocument = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument"
    static let relCoreProperties = "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties"
    static let relExtendedProperties = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties"
    static let relStyles = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles"
    static let relSettings = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/settings"
    static let relNumbering = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering"
    static let relHyperlink = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink"
    static let relImage = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/image"
}
