import Foundation

/// Markdown as a web page: plain semantic HTML, with one small stylesheet that
/// follows light and dark. No scripts, and nothing fetched from anywhere.
enum MarkdownHTML {
    static func page(_ document: MarkdownDocument, title: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(document.headings.first?.title ?? title))</title>
        <style>
        \(style)
        </style>
        </head>
        <body>
        \(body(document))
        </body>
        </html>

        """
    }

    static func body(_ document: MarkdownDocument) -> String {
        let slugs = Dictionary(uniqueKeysWithValues: document.headings.map { ($0.id, $0.slug) })
        return blocks(document.blocks, slugs: slugs)
    }

    private static let style = """
    :root { color-scheme: light dark; }
    body { max-width: 44rem; margin: 3rem auto; padding: 0 1.25rem; font: 1rem/1.6 -apple-system, system-ui, sans-serif; }
    h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.6em 0 .6em; }
    img { max-width: 100%; }
    code, pre { font: .9em/1.5 ui-monospace, Menlo, monospace; }
    pre { padding: .9rem 1rem; overflow-x: auto; border-radius: 8px; background: rgb(127 127 127 / .12); }
    blockquote { margin: 1em 0; padding-left: 1em; border-left: 3px solid rgb(127 127 127 / .4); }
    table { border-collapse: collapse; }
    th, td { padding: .4em .8em; border: 1px solid rgb(127 127 127 / .35); }
    hr { border: 0; border-top: 1px solid rgb(127 127 127 / .4); }
    li.task { list-style: none; margin-left: -1.4em; }
    .footnote { font-size: .85em; }
    """

    private static func blocks(_ blocks: [MarkdownDocument.Block], slugs: [Int: String], tight: Bool = false) -> String {
        blocks.map { block in
            switch block.kind {
            case let .heading(level, text):
                let id = slugs[block.id].map { " id=\"\(escape($0))\"" } ?? ""
                return "<h\(level)\(id)>\(inline(text))</h\(level)>"
            case let .paragraph(text):
                return tight ? inline(text) : "<p>\(inline(text))</p>"
            case let .quote(children):
                return "<blockquote>\n\(self.blocks(children, slugs: slugs))\n</blockquote>"
            case let .code(language, text):
                let name = language.split(separator: " ").first.map { " class=\"language-\(escape(String($0)))\"" } ?? ""
                return "<pre><code\(name)>\(escape(text))</code></pre>"
            case let .list(ordered, items):
                return list(items, ordered: ordered, slugs: slugs)
            case let .table(columns, header, rows):
                return table(columns: columns, header: header, rows: rows)
            case .rule:
                return "<hr>"
            case let .html(source):
                return source
            case .frontMatter:
                return ""
            case let .footnote(label, text):
                return "<p class=\"footnote\"><sup>\(escape(label))</sup> \(inline(text))</p>"
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    private static func list(_ items: [MarkdownDocument.Item], ordered: Bool, slugs: [Int: String]) -> String {
        let tag = ordered ? "ol" : "ul"
        let start = ordered && (items.first?.number ?? 1) != 1 ? " start=\"\(items[0].number)\"" : ""
        let rows = items.map { item in
            // An item that's just a line, with or without a list under it,
            // needs no paragraph around that line.
            let paragraphs = item.blocks.filter { if case .paragraph = $0.kind { true } else { false } }
            let content = blocks(item.blocks, slugs: slugs, tight: paragraphs.count < 2)
            guard let done = item.isDone else { return "<li>\(content)</li>" }
            return "<li class=\"task\"><input type=\"checkbox\" disabled\(done ? " checked" : "")> \(content)</li>"
        }
        return "<\(tag)\(start)>\n\(rows.joined(separator: "\n"))\n</\(tag)>"
    }

    private static func table(
        columns: [MarkdownDocument.Alignment], header: [AttributedString], rows: [[AttributedString]]
    ) -> String {
        func row(_ cells: [AttributedString], _ tag: String) -> String {
            let content = zip(cells, columns).map { cell, alignment in
                let style = switch alignment {
                case .left: ""
                case .center: " style=\"text-align: center\""
                case .right: " style=\"text-align: right\""
                }
                return "<\(tag)\(style)>\(inline(cell))</\(tag)>"
            }
            return "<tr>\(content.joined())</tr>"
        }
        let body = rows.isEmpty ? "" : "\n<tbody>\n\(rows.map { row($0, "td") }.joined(separator: "\n"))\n</tbody>"
        return "<table>\n<thead>\n\(row(header, "th"))\n</thead>\(body)\n</table>"
    }

    private static func inline(_ text: AttributedString) -> String {
        text.runs.map { run in
            let characters = String(text[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.inlineHTML) { return characters }
            if let image = run.imageURL {
                let alt = characters == "\u{FFFC}" ? "" : characters
                return "<img src=\"\(escape(image.relativeString))\" alt=\"\(escape(alt))\">"
            }
            var html = escape(characters).replacingOccurrences(of: "\n", with: "<br>\n")
            if intent.contains(.code) { html = "<code>\(html)</code>" }
            if intent.contains(.strikethrough) { html = "<del>\(html)</del>" }
            if intent.contains(.emphasized) { html = "<em>\(html)</em>" }
            if intent.contains(.stronglyEmphasized) { html = "<strong>\(html)</strong>" }
            if let link = run.link { html = "<a href=\"\(escape(link.relativeString))\">\(html)</a>" }
            return html
        }
        .joined()
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
