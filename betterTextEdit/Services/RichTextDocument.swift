import AppKit
import Foundation
import UniformTypeIdentifiers

// `PageLayout` — the paper size and margins a document carries — lives in
// DocxWriter.swift, beside the section it is written as.

// MARK: - Writing

/// Writes formatted text back out in a format other apps can open.
///
/// `.docx` goes through `DocxWriter`, the app's own WordprocessingML writer,
/// so a document opened from Word, edited here, and saved goes back with its
/// tables, lists, pictures, links and page geometry intact. AppKit's writers
/// still handle `.rtf`, `.rtfd`, and `.html`. Formats macOS can only read
/// (`.doc`, `.odt`, `.webarchive`) are saved as `.docx` instead, which is why
/// they open unsaved.
enum RichTextWriter {
    enum WriteError: LocalizedError {
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case let .unsupported(ext):
                ".\(ext) files can’t be written by macOS."
            }
        }

        var recoverySuggestion: String? {
            "Save as .docx, .rtf, .html, or .txt instead."
        }
    }

    /// Extensions we can write formatting into, best first.
    static let writableExtensions = ["docx", "rtf", "rtfd", "html", "txt"]

    static var savePanelContentTypes: [UTType] {
        let docx = UTType("org.openxmlformats.wordprocessingml.document")
        return [docx, .rtf, .rtfd, .html, .plainText].compactMap { $0 }
    }

    static func canWrite(_ url: URL) -> Bool {
        writableExtensions.contains(url.pathExtension.lowercased())
    }

    // MARK: - What a format can't carry

    /// Names the things that won't survive writing `attributed` to `url`.
    ///
    /// Word files now carry tables, links, pictures, lists and borders, so the
    /// one thing `DocxWriter` still simplifies is a table inside a table cell,
    /// which it flattens into the cell's paragraphs. Rich Text keeps all of it
    /// but AppKit's RTF *writer* can't carry images — RTFD, the bundle form,
    /// can — so it's worth telling the user before a save quietly simplifies
    /// their document.
    static func losses(writing attributed: NSAttributedString, to url: URL) -> [String] {
        switch documentType(for: url) {
        case .plain:
            return ["all formatting"]
        case .officeOpenXML:
            if contains(attributed, where: { style in
                style.textBlocks.filter { $0 is NSTextTableBlock }.count > 1
            }) {
                return ["nested tables"]
            }
            return []
        case .rtf:
            // RTF the format can carry images; AppKit's RTF *writer* can't.
            // RTFD — the bundle form — can, which is what to steer towards.
            return hasAttachment(attributed) ? ["images"] : []
        default:
            return []
        }
    }

    private static func contains(
        _ attributed: NSAttributedString,
        where predicate: (NSParagraphStyle) -> Bool
    ) -> Bool {
        var found = false
        attributed.enumerateAttribute(
            .paragraphStyle,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, stop in
            if let style = value as? NSParagraphStyle, predicate(style) {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static func hasAttachment(_ attributed: NSAttributedString) -> Bool {
        has(.attachment, in: attributed)
    }

    private static func has(_ key: NSAttributedString.Key, in attributed: NSAttributedString) -> Bool {
        var found = false
        attributed.enumerateAttribute(
            key,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static func documentType(for url: URL) -> NSAttributedString.DocumentType? {
        switch url.pathExtension.lowercased() {
        case "docx": .officeOpenXML
        case "rtf": .rtf
        case "rtfd": .rtfd
        case "html", "htm": .html
        case "txt", "text", "md", "markdown": .plain
        default: nil
        }
    }

    /// Writes `attributed` to `url`, carrying the page geometry through so the
    /// saved file keeps the paper size and margins it was opened with.
    static func write(
        _ attributed: NSAttributedString,
        to url: URL,
        layout: PageLayout,
        documentAttributes: [NSAttributedString.DocumentAttributeKey: Any] = [:]
    ) throws {
        guard let type = documentType(for: url) else {
            throw WriteError.unsupported(url.pathExtension.lowercased())
        }

        // Word files are written by hand. If the writer refuses, the error is
        // the user's to see — falling back to AppKit's writer would silently
        // hand them a file with the tables and pictures gone.
        if type == .officeOpenXML {
            let data = try DocxWriter.data(from: attributed, layout: layout, documentAttributes: documentAttributes)
            try data.write(to: url, options: .atomic)
            return
        }

        let range = NSRange(location: 0, length: attributed.length)
        var attributes = documentAttributes
        attributes[.documentType] = type
        attributes[.paperSize] = NSValue(size: NSSize(width: layout.paperWidth, height: layout.paperHeight))
        attributes[.leftMargin] = NSNumber(value: Double(layout.leftMargin))
        attributes[.rightMargin] = NSNumber(value: Double(layout.rightMargin))
        attributes[.topMargin] = NSNumber(value: Double(layout.topMargin))
        attributes[.bottomMargin] = NSNumber(value: Double(layout.bottomMargin))

        if type == .rtfd {
            let wrapper = try attributed.fileWrapper(from: range, documentAttributes: attributes)
            try wrapper.write(to: url, options: .atomic, originalContentsURL: nil)
            return
        }

        let data = try attributed.data(from: range, documentAttributes: attributes)
        try data.write(to: url, options: .atomic)
    }
}
