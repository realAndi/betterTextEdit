import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// What the menus do with a PDF or a picture beyond editing it: getting its
/// text, its pages and its images out.
extension AppModel {
    /// A finished combination, as a new document nobody has saved yet.
    func openCombined(_ data: Data) {
        guard let document = EditorDocument.pdf(data, name: "Combined") else {
            return showError(title: "Those files couldn’t be combined.", message: "What came of them wouldn’t open again.")
        }
        add(document)
    }

    func openExtracted(_ data: Data) {
        let name = selectedDocument?.baseName ?? "Document"
        guard let document = EditorDocument.pdf(data, name: "\(name) extract") else { return }
        add(document)
    }

    /// Writes every page, or every few, to a file of its own in a folder the
    /// user picks.
    func splitPDF(_ session: PDFEditSession) {
        guard let document = selectedDocument, session.document.pageCount > 1 else { return }
        let count = session.document.pageCount

        let panel = NSOpenPanel()
        panel.title = "Split into Files"
        panel.message = "Choose where to put the files. The original isn’t changed."
        panel.prompt = "Split"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = (document.url ?? document.sourceURL)?.deletingLastPathComponent()
        let field = NSTextField(string: "1")
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let row = NSStackView(views: [NSTextField(labelWithString: "Pages in each file:"), field])
        row.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        panel.accessoryView = row
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        let size = min(max(field.integerValue, 1), count)
        let digits = String(count).count
        var first: URL?
        for start in stride(from: 0, to: count, by: size) {
            let end = min(start + size, count)
            guard let data = session.extract(Array(start ..< end)) else { return }
            func number(_ page: Int) -> String { String(format: "%0\(digits)d", page) }
            let pages = end - start == 1 ? "page \(number(start + 1))" : "pages \(number(start + 1))-\(number(end))"
            let url = uniqueURL(named: "\(document.baseName) \(pages)", in: folder, extension: "pdf")
            do {
                try data.write(to: url, options: .atomic)
                first = first ?? url
            } catch {
                return showError(title: "The files couldn’t be written.", message: message(for: error))
            }
        }
        if let first { NSWorkspace.shared.activateFileViewerSelecting([first]) }
    }

    /// Lifts a PDF's text into an editable formatted document, with the outline
    /// the page's own geometry states — headings, lists and paragraphs rather
    /// than a run of lines.
    ///
    /// Pages that are only pictures of text are read with Vision, a page at a
    /// time, with progress and a way to stop shown over the page.
    func extractTextFromPDF() {
        guard let source = selectedDocument, let pdf = source.pdf, source.recognition.task == nil else { return }

        // Pages, not indexes: the user can keep editing while this runs, and
        // a deleted page shouldn't leave its text attached to its neighbour.
        let scans = (0 ..< pdf.pageCount).compactMap { pdf.page(at: $0) }.filter(TextRecognizer.needsRecognition)
        guard !scans.isEmpty else { return finishExtraction(from: source, pdf: pdf, recognized: [:]) }

        source.recognition.run(total: scans.count) { [weak self, weak source] progress in
            var recognized: [Int: NSAttributedString] = [:]
            for (done, page) in scans.enumerated() {
                guard !Task.isCancelled else { return }
                if let image = TextRecognizer.image(of: page),
                   let paragraphs = try? await TextRecognizer.paragraphs(in: image), !paragraphs.isEmpty {
                    let index = pdf.index(for: page)
                    if index != NSNotFound { recognized[index] = TextRecognizer.attributedText(from: paragraphs) }
                }
                progress(done + 1)
            }
            guard !Task.isCancelled, let self, let source else { return }
            finishExtraction(from: source, pdf: pdf, recognized: recognized)
        }
    }

    private func finishExtraction(from source: EditorDocument, pdf: PDFDocument, recognized: [Int: NSAttributedString]) {
        let attributed = extractedText(of: source, from: pdf, recognized: recognized)
        guard attributed.string.contains(where: { !$0.isWhitespace && $0 != "\u{FFFC}" }) else {
            showError(
                title: "There’s no text to extract.",
                message: "betterTextEdit couldn’t find any text in this PDF, even by reading its pages as pictures."
            )
            return
        }
        add(EditorDocument.formatted(attributed, name: "\(source.baseName) Text"))
    }

    /// Reads the text in a picture — a screenshot, a photographed page, a sign —
    /// into a new formatted document.
    func recognizeTextInImage() {
        guard let source = selectedDocument, source.kind == .image, source.recognition.task == nil,
              let picture = source.image?.frames.first?.image,
              let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }

        source.recognition.run(total: 0) { [weak self, weak source] _ in
            let paragraphs = (try? await TextRecognizer.paragraphs(in: image)) ?? []
            guard !Task.isCancelled, let self, let source else { return }
            guard !paragraphs.isEmpty else {
                showError(
                    title: "There’s no text in this picture.",
                    message: "betterTextEdit couldn’t find anything to read in “\(source.displayName)”."
                )
                return
            }
            add(EditorDocument.formatted(TextRecognizer.attributedText(from: paragraphs), name: "\(source.baseName) Text"))
        }
    }

    /// The selected PDF read as a document rather than as a run of words.
    ///
    /// Nil where the engine cannot read the file at all — an encrypted one, or
    /// one whose structure it declined — and nil for a file it read and found
    /// nothing in, which are the same answer to the caller: there is no outline
    /// to be had here.
    func structuredText(of document: EditorDocument) -> [PDFStructuredText.Block]? {
        guard let data = document.pdfSession?.data ?? document.pdf?.dataRepresentation(),
              let file = try? PDFFile(data: data), !file.isEncrypted
        else { return nil }
        let blocks = PDFStructuredText.read(file)
        return blocks.isEmpty ? nil : blocks
    }

    /// A PDF's text as a formatted document, with its pictures where they fell.
    ///
    /// The structure comes from the engine and the pictures from PDFKit, a page
    /// at a time, so a figure still arrives under the paragraph it illustrated.
    /// `DocumentImporter` answers for a file the engine could not read: its
    /// extraction has no outline in it, but the words are the words.
    private func extractedText(
        of document: EditorDocument, from pdf: PDFDocument, recognized: [Int: NSAttributedString]
    ) -> NSAttributedString {
        guard let blocks = structuredText(of: document) else {
            return DocumentImporter.extractText(from: pdf, recognized: recognized)
        }

        let out = NSMutableAttributedString()
        // One newline between paragraphs and pictures alike, never two: the
        // spacing is a paragraph attribute, and a blank paragraph between each
        // pair would be an empty line to delete on every one of them.
        var needsBreak = false
        func append(_ piece: NSAttributedString) {
            guard piece.length > 0 else { return }
            if needsBreak { out.append(NSAttributedString(string: "\n")) }
            out.append(piece)
            needsBreak = true
        }

        for index in 0 ..< pdf.pageCount {
            // A page read off a scan brings no picture along: its only picture
            // is the page, and that's the text now in the document.
            if let text = recognized[index] {
                append(text)
                continue
            }
            append(PDFStructuredText.attributed(blocks.filter { $0.page == index }))
            guard let page = pdf.page(at: index) else { continue }
            for image in PDFImageExtractor.images(on: page) {
                guard let attachment = PDFImageExtractor.attachment(for: image, maxWidth: 468)
                else { continue }
                append(NSAttributedString(attachment: attachment))
            }
        }
        return out
    }

    /// Writes the selected PDF's text out as Rich Text, outline and all.
    ///
    /// The format that carries a heading into Word, Pages and TextEdit alike
    /// without going through a Markdown a word processor would show as literal
    /// hashes. Pictures do not travel with it — AppKit's Rich Text writer
    /// cannot carry an attachment — so what is written is the words and their
    /// shape.
    func exportPDFAsRTF() {
        guard let document = selectedDocument, document.kind == .pdf else { return }
        guard let blocks = structuredText(of: document) else {
            showError(
                title: "There’s no text to export.",
                message: "This PDF has no selectable text — its pages may be scanned images."
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export as RTF"
        panel.prompt = "Export"
        panel.nameFieldStringValue = document.baseName + ".rtf"
        panel.allowedContentTypes = [.rtf]
        panel.canCreateDirectories = true
        if let directory = (document.url ?? document.sourceURL)?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try RichTextWriter.write(
                PDFStructuredText.attributed(blocks), to: url, layout: PageLayout()
            )
        } catch {
            showError(title: "The Rich Text file couldn’t be saved.", message: message(for: error))
        }
    }

    /// Rasterises each page of the selected PDF to its own PNG in a folder
    /// the user picks, at twice its point size so text and rules hold up on
    /// screen. Reads the live `PDFDocument`, so edits not yet saved to disk
    /// are included — the same rule `exportSVGAsPNG` follows for its text.
    func exportPDFPagesAsImages() {
        guard let document = selectedDocument, let pdf = document.pdf, pdf.pageCount > 0 else { return }

        let panel = NSOpenPanel()
        panel.title = "Export Pages as Images"
        panel.prompt = "Export"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let directory = (document.url ?? document.sourceURL)?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        let digits = String(pdf.pageCount).count
        var firstExported: URL?
        var skipped = 0
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index), let png = pngImage(of: page, scale: 2) else {
                skipped += 1
                continue
            }
            let number = String(format: "%0\(digits)d", index + 1)
            let url = uniqueURL(named: "\(document.baseName) page \(number)", in: folder)
            do {
                try png.write(to: url, options: .atomic)
                firstExported = firstExported ?? url
            } catch {
                showError(title: "The PNG couldn’t be saved.", message: message(for: error))
                return
            }
        }

        guard let firstExported else {
            showError(
                title: "These pages couldn’t be rendered.",
                message: "betterTextEdit couldn’t draw any of this PDF’s pages to an image."
            )
            return
        }
        // A page that wouldn’t draw is simply absent from the folder afterwards,
        // and nobody counts the files in a folder against the pages in a
        // document. So a partial export says so, and still shows what it wrote.
        if skipped > 0 {
            showError(
                title: skipped == 1
                    ? "One page couldn’t be drawn."
                    : "\(skipped) pages couldn’t be drawn.",
                message: "The other \(pdf.pageCount - skipped) were exported."
            )
        }
        NSWorkspace.shared.activateFileViewerSelecting([firstExported])
    }

    /// Pulls every embedded picture out of the selected PDF's pages and
    /// writes each to its own PNG in a folder the user picks. Numbering runs
    /// across the whole document rather than restarting per page, so two
    /// pictures off the same page don't collide.
    ///
    /// Read a page at a time, and each picture written before the next is
    /// decompressed. Every picture in a scanned document held at once is a
    /// full-page bitmap per page — gigabytes of samples for a long one, when
    /// only ever one of them is being written.
    func exportAllPDFImages() {
        guard let document = selectedDocument, let pdf = document.pdf else { return }

        // Whether there is anything to export at all, which has to be settled
        // before the user is asked where to put it. The first page carrying a
        // picture settles it, so a document with artwork near the front isn't
        // read end to end to find that out.
        guard let firstWithImages = (0..<pdf.pageCount).first(where: { index in
            guard let page = pdf.page(at: index) else { return false }
            return !PDFImageExtractor.images(on: page).isEmpty
        }) else {
            showError(
                title: "There are no pictures to export.",
                message: "This PDF has no embedded pictures — its artwork may be vector shapes rather than images."
            )
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Export All Images"
        panel.prompt = "Export"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let directory = (document.url ?? document.sourceURL)?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        var firstExported: URL?
        var written = 0
        // From the first page that has one: every page before it has none, so
        // the numbering is the one a pass over the whole document would give.
        for index in firstWithImages..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            for image in PDFImageExtractor.images(on: page) {
                guard let png = PDFImageExtractor.pngData(for: image) else { continue }
                written += 1
                let url = uniqueURL(named: "\(document.baseName) image \(written)", in: folder)
                do {
                    try png.write(to: url, options: .atomic)
                    firstExported = firstExported ?? url
                } catch {
                    showError(title: "The PNG couldn’t be saved.", message: message(for: error))
                    return
                }
            }
        }

        if let firstExported {
            NSWorkspace.shared.activateFileViewerSelecting([firstExported])
        }
    }
}
