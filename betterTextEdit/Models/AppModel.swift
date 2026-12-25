import AppKit
import Combine
import Foundation
import PDFKit
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var documents: [EditorDocument] = [] {
        didSet { watchSelection() }
    }

    @Published var selectedID: UUID? {
        didSet { watchSelection() }
    }

    /// True from launch until the app has settled its opening documents — either
    /// a file handed over by Finder has started loading, or the blank starter
    /// document has been created. While it's true the window shows an empty
    /// canvas rather than the "Open a file" welcome screen, so that welcome
    /// screen doesn't flash on screen for the split second before the starter
    /// document appears.
    @Published private(set) var isLaunching = true

    /// The folder the sidebar browses. Follows the first file opened, until the
    /// user picks something else.
    @Published var sidebarRoot: URL? {
        didSet { UserDefaults.standard.set(sidebarRoot?.path, forKey: Self.sidebarRootKey) }
    }

    /// Settings rides in the tab strip alongside the documents rather than
    /// opening a window of its own, the way VS Code does it — so it gets an id
    /// of the same shape as a document's.
    ///
    /// A fixed `UUID` rather than a second notion of what's selected: tab
    /// selection, closing, ⌃Tab, and the glass that slides between tabs all
    /// keep working with one `selectedID` and no special cases threaded
    /// through them.
    static let settingsTabID = UUID(uuidString: "5E771465-0000-4000-8000-5E7715650000")!

    /// Whether the Settings tab is open. It's at most one, and it's never a
    /// document, so a flag says it better than a placeholder in `documents`
    /// that every save, close, and language check would have to step around.
    @Published private(set) var isShowingSettings = false

    private static let sidebarRootKey = "sidebar.root"
    private var untitledCounter = 1
    private var scanCounter = 1

    private init() {
        if let path = UserDefaults.standard.string(forKey: Self.sidebarRootKey) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                sidebarRoot = URL(fileURLWithPath: path, isDirectory: true)
            }
        }
    }

    var selectedDocument: EditorDocument? {
        documents.first { $0.id == selectedID }
    }

    /// True when Settings is the tab on screen. `selectedDocument` is `nil`
    /// then, since the Settings id matches no document — which is what keeps
    /// the toolbar, the Save commands, and the status bar quiet without any of
    /// them having to know Settings exists.
    var isSettingsSelected: Bool {
        isShowingSettings && selectedID == Self.settingsTabID
    }

    /// Everything the tab strip shows, in the order it shows it.
    var tabIDs: [UUID] {
        documents.map(\.id) + (isShowingSettings ? [Self.settingsTabID] : [])
    }

    /// True when the window has anything to show at all — used to decide
    /// between the workspace and the welcome screen.
    var hasWorkspace: Bool {
        !documents.isEmpty || isShowingSettings
    }

    // MARK: - Settings

    func showSettings() {
        isLaunching = false
        isShowingSettings = true
        selectedID = Self.settingsTabID
    }

    func closeSettings() {
        isShowingSettings = false
        if selectedID == Self.settingsTabID {
            selectedID = documents.last?.id
        }
    }

    var hasUnsavedDocuments: Bool {
        documents.contains(where: \.isModified)
    }

    // MARK: - What the selection is

    /// Everything the menu bar and the window frame need to know about the tab
    /// on screen, gathered into one value.
    ///
    /// The menus can't read it off `selectedDocument` and be right: `kind`,
    /// `language` and the rest are published by `EditorDocument`, and a
    /// `Commands` struct that observes only the model never hears them — which
    /// is why picking Markdown by hand used to leave View ▸ Preview greyed out
    /// until something unrelated republished the model. Forwarding the
    /// document's every change into the model would fix that and re-render the
    /// whole window on every keystroke; forwarding this instead re-renders only
    /// when one of the answers actually changes.
    struct SelectionState: Equatable {
        var kind: EditorDocument.Kind?
        var language: FileLanguage?
        var supportsPreview = false
        var canBeSaved = false
        var isModified = false
        var isSVG = false
    }

    @Published private(set) var selection = SelectionState()

    /// Watches whichever document is selected, so the menus and the window's
    /// edited dot follow it. Re-subscribed whenever the selection — or the list
    /// it points into — changes, because a subscription to the document that
    /// *was* selected says nothing about the one that is.
    private var selectionObserver: AnyCancellable?
    /// Set while a refresh is already on its way, so a burst of changes to one
    /// document costs one recalculation rather than one each.
    private var isSelectionRefreshScheduled = false

    private func watchSelection() {
        selectionObserver = selectedDocument?.objectWillChange.sink { [weak self] in
            // `objectWillChange` fires before the new value lands, so reading
            // the document here would answer with the state being replaced.
            self?.scheduleSelectionRefresh()
        }
        refreshSelectionState()
    }

    private func scheduleSelectionRefresh() {
        guard !isSelectionRefreshScheduled else { return }
        isSelectionRefreshScheduled = true
        Task { @MainActor [weak self] in
            self?.isSelectionRefreshScheduled = false
            self?.refreshSelectionState()
        }
    }

    private func refreshSelectionState() {
        let document = selectedDocument
        let state = SelectionState(
            kind: document?.kind,
            language: document?.language,
            supportsPreview: document?.supportsPreview == true,
            canBeSaved: document?.canBeSaved == true,
            isModified: document?.isModified == true,
            isSVG: document?.isSVG == true
        )
        // Only when something moved: this runs on every keystroke, and
        // republishing an unchanged answer would rebuild the menu bar and the
        // window chrome for each one.
        guard state != selection else { return }
        selection = state
    }

    // MARK: - Opening

    func newDocument() {
        let suffix = untitledCounter == 1 ? "" : " \(untitledCounter)"
        untitledCounter += 1
        let document = EditorDocument(untitledName: "Untitled\(suffix)")
        add(document)
    }

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open"
        panel.message = "Choose a text, Markdown, source code, Word, Rich Text, or PDF file."
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = DocumentImporter.openableContentTypes

        if panel.runModal() == .OK {
            panel.urls.forEach(open)
        }
    }

    /// Opens a file picked from the recents, which is the one place a file can
    /// be chosen without having just been seen in a panel — so it is also the
    /// one place it may have gone since. Saying so beats opening a tab that
    /// only reports the failure once it's there.
    func openRecent(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            RecentDocuments.shared.forget(url)
            showError(
                title: "“\(url.lastPathComponent)” couldn’t be opened.",
                message: "It has been moved, renamed, or deleted since it was last opened."
            )
            return
        }
        open(url)
    }

    func open(_ url: URL) {
        // Opening anything settles the launch: a document is on its way in.
        isLaunching = false
        let target = url.standardizedFileURL
        if let existing = documents.first(where: { ($0.url ?? $0.sourceURL)?.standardizedFileURL == target }) {
            RecentDocuments.shared.note(url)
            selectedID = existing.id
            return
        }

        guard url.isFileURL else { return }
        // The first file opened decides what the sidebar browses.
        if sidebarRoot == nil {
            sidebarRoot = url.deletingLastPathComponent()
        }

        let placeholder = EditorDocument(text: "", url: url)
        placeholder.isLoading = true
        documents.append(placeholder)
        selectedID = placeholder.id

        Task {
            do {
                let payload = try await DocumentImporter.load(url)
                guard documents.contains(where: { $0.id == placeholder.id }) else { return }
                placeholder.apply(payload, from: url)
                placeholder.isLoading = false
                // Only now, once it has actually opened. A file that couldn't
                // be read is not somewhere worth offering to go back to.
                RecentDocuments.shared.note(url)
                // Loading is what settles a document's kind and language, and
                // the menu bar and toolbar key off both — so republish.
                objectWillChange.send()
            } catch {
                placeholder.isLoading = false
                placeholder.errorMessage = message(for: error)
            }
        }
    }

    private func add(_ document: EditorDocument) {
        isLaunching = false
        documents.append(document)
        selectedID = document.id
        objectWillChange.send()
    }

    /// Called once the launch has run its course, so the welcome screen is free
    /// to appear from then on — including the moment the last tab is closed.
    func markLaunchSettled() {
        isLaunching = false
    }

    // MARK: - Scanning

    /// The captured pages waiting to be looked over, while the review sheet is
    /// open.
    ///
    /// Held by the window rather than by a document, because what the sheet
    /// produces *is* a document and there is none to hang it off until the
    /// pages have been made into one.
    @Published var scan: ScanImportModel?

    /// Pictures already on disk, straight into the review sheet.
    func newPDFFromImages() {
        let panel = NSOpenPanel()
        panel.title = "New PDF from Images"
        panel.message = "Choose the pictures to make a PDF from. "
            + "They go in the order they’re listed here, one to a page."
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let model = ScanImportModel()
        scan = model
        model.add(panel.urls)
    }

    /// The review sheet with the scanner already up, which is what the menu
    /// item that names a scanner has to mean.
    func newPDFFromScanner() {
        scan = ScanImportModel(scanning: true)
    }

    /// The review sheet with nothing in it — the way in for a phone, a drag or
    /// a paste.
    func newPDFFromCapture() {
        scan = ScanImportModel()
    }

    // MARK: - Working a folder

    /// The folder job being set up, run, or read, while its sheet is open.
    ///
    /// Held by the window rather than by a document, for the same reason the
    /// scan review is: a batch works on files nobody has open, and there is no
    /// document for it to belong to.
    @Published var batch: PDFBatchModel?

    func batchProcessFolder() {
        let panel = NSOpenPanel()
        panel.title = "Batch Process Folder"
        panel.message = "Choose a folder of PDFs to work through. "
            + "What comes out is written beside each original, and nothing is replaced."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        if let directory = (selectedDocument?.url ?? selectedDocument?.sourceURL)?
            .deletingLastPathComponent() {
            panel.directoryURL = directory
        }

        guard panel.runModal() == .OK, let folder = panel.url else { return }
        batch = PDFBatchModel(folder: folder)
    }

    /// Opens the assembled document, and offers to read it.
    ///
    /// Offered rather than done. Recognition takes about a second a page and
    /// writes a layer into the file, and a document that quietly did that to
    /// forty scans while the user was looking at the first one is a document
    /// that decided something on their behalf.
    func finishScan(_ data: Data) {
        let suffix = scanCounter == 1 ? "" : " \(scanCounter)"
        scanCounter += 1
        guard let document = EditorDocument.pdf(data, name: "Scan\(suffix)") else {
            showError(
                title: "Those pages couldn’t be made into a PDF.",
                message: "The document that came out of them wouldn’t open again."
            )
            return
        }
        add(document)
        offerRecognition(for: document)
    }

    private func offerRecognition(for document: EditorDocument) {
        guard let session = document.pdfSession, session.canMakeSearchable else { return }
        let alert = NSAlert()
        alert.messageText = "Make this PDF searchable?"
        alert.informativeText = "The words on each page are read and written into the file as "
            + "text nobody can see, so ⌘F finds them and they can be copied. "
            + "It takes about a second a page, and it can be undone."
        alert.addButton(withTitle: "Make Searchable")
        alert.addButton(withTitle: "Not Now")

        // A beat behind the review sheet closing: a second sheet asked for
        // while the first is still on its way out doesn't appear at all.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard let window = NSApp.keyWindow else {
                if alert.runModal() == .alertFirstButtonReturn { session.makeSearchable() }
                return
            }
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                Task { @MainActor in session.makeSearchable() }
            }
        }
    }

    // MARK: - Tabs

    func selectNextDocument() {
        moveSelection(by: 1)
    }

    func selectPreviousDocument() {
        moveSelection(by: -1)
    }

    /// Wraps around, the way tabs do everywhere else on the system. Settings is
    /// in the cycle because it's in the strip.
    private func moveSelection(by offset: Int) {
        let tabs = tabIDs
        guard tabs.count > 1,
              let selected = selectedID,
              let current = tabs.firstIndex(of: selected)
        else { return }
        selectedID = tabs[(current + offset + tabs.count) % tabs.count]
    }

    /// Moves one tab to where another currently sits.
    ///
    /// Phrased as "take this one's place" rather than "insert at index N"
    /// because that's what a drag actually reports: the pointer is over a tab,
    /// not between two of them. Removing before inserting means the target's
    /// index is read *after* the gap closes, which is what makes dragging left
    /// and dragging right both land where the pointer is.
    func moveDocument(_ id: UUID, toPositionOf target: UUID) {
        guard id != target,
              let from = documents.firstIndex(where: { $0.id == id }),
              let to = documents.firstIndex(where: { $0.id == target })
        else { return }

        // Both indices are read before anything moves, and then the target's
        // own index is the insertion point either way. Dragging rightwards, the
        // removal shifts `to` down by one and the tab wants to land *after* the
        // target, so the two cancel; dragging leftwards, `to` is unaffected and
        // the tab wants to land *before* it. Same number, both directions.
        let document = documents.remove(at: from)
        documents.insert(document, at: to)
    }

    func selectDocument(at index: Int) {
        guard documents.indices.contains(index) else { return }
        selectedID = documents[index].id
    }

    /// ⌘W closes the tab, and only closes the window once the last one is gone.
    func closeSelectedOrWindow() {
        if isSettingsSelected {
            closeSettings()
        } else if let document = selectedDocument {
            close(document)
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    // MARK: - Sidebar

    func chooseSidebarFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = sidebarRoot
        if panel.runModal() == .OK, let url = panel.url {
            sidebarRoot = url
        }
    }

    private func message(for error: Error) -> String {
        guard let recovery = (error as? LocalizedError)?.recoverySuggestion else {
            return error.localizedDescription
        }
        return error.localizedDescription + "\n\n" + recovery
    }

    // MARK: - Converting

    /// Lifts a PDF's text into an editable formatted document, with the outline
    /// the page's own geometry states — headings, lists and paragraphs rather
    /// than a run of lines.
    func extractTextFromPDF() {
        guard let source = selectedDocument, let pdf = source.pdf else { return }

        let attributed = extractedText(of: source, from: pdf)
        guard attributed.length > 0 else {
            showError(
                title: "There’s no text to extract.",
                message: "This PDF has no selectable text — its pages may be scanned images."
            )
            return
        }

        add(EditorDocument.formatted(attributed, name: "\(source.baseName) Text"))
    }

    /// The selected PDF read as a document rather than as a run of words.
    ///
    /// Nil where the engine cannot read the file at all — an encrypted one, or
    /// one whose structure it declined — and nil for a file it read and found
    /// nothing in, which are the same answer to the caller: there is no outline
    /// to be had here.
    private func structuredText(of document: EditorDocument) -> [PDFStructuredText.Block]? {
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
        of document: EditorDocument, from pdf: PDFDocument
    ) -> NSAttributedString {
        guard let blocks = structuredText(of: document) else {
            return DocumentImporter.extractText(from: pdf)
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

    /// Flattens a formatted document to Markdown in a new tab, leaving the
    /// original untouched.
    func convertToMarkdown() {
        guard let source = selectedDocument else { return }

        let markdown: String
        switch source.kind {
        case .rich:
            markdown = RichTextMarkdown.convert(source.attributedText)
        case .pdf:
            guard let pdf = source.pdf else { return }
            // The engine's own reading of the page wherever there is one. Going
            // through PDFKit's extraction and then AppKit's converter works the
            // outline out twice, from two different guesses at what a line is;
            // reading the geometry states it once.
            if let blocks = structuredText(of: source) {
                markdown = PDFStructuredText.markdown(blocks)
            } else {
                markdown = RichTextMarkdown.convert(DocumentImporter.extractText(from: pdf))
            }
        case .plain, .image:
            return
        }

        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showError(
                title: "There’s nothing to convert.",
                message: "betterTextEdit found no text in this document."
            )
            return
        }

        add(EditorDocument.markdown(markdown, name: "\(source.baseName).md"))
    }

    /// Rasterises the selected SVG to a PNG, at a scale the user picks in the
    /// export panel. The current text is used, so unsaved edits are included.
    func exportSVGAsPNG() {
        guard let document = selectedDocument, document.isSVG else { return }

        let data = Data(document.text.utf8)
        guard let natural = SVGRasterizer.naturalSize(of: data) else {
            showError(
                title: "This SVG couldn’t be rendered.",
                message: "betterTextEdit couldn’t read a picture out of this file. "
                    + "Check that it’s valid SVG — it should contain an <svg> element with a size or viewBox."
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export as PNG"
        panel.prompt = "Export"
        panel.nameFieldStringValue = document.baseName + ".png"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        if let directory = (document.url ?? document.sourceURL)?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }

        let accessory = PNGScaleAccessory(naturalSize: natural)
        panel.accessoryView = accessory.view

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let png = try SVGRasterizer.png(from: data, pixelSize: accessory.pixelSize)
            try png.write(to: url, options: .atomic)
        } catch {
            showError(title: "The PNG couldn’t be saved.", message: message(for: error))
        }
    }

    /// Renders one PDF page to PNG bytes at `scale` pixels per point.
    ///
    /// `draw(with:to:)`, unlike `thumbnail(of:for:)`, is documented to paint
    /// annotations along with the page content. The bitmap is sized in
    /// pixels up front so CoreGraphics does the enlarging, rather than
    /// scaling up a fixed-size image afterwards.
    ///
    /// The box is the one the viewer shows — `PDFView`'s default display box,
    /// which the app never changes — so the bleed and crop marks around a
    /// press-ready page stay out of the picture exactly as they do on screen.
    /// A file that declares no `/CropBox` is answered with its `/MediaBox`,
    /// which is the same page either way.
    private func pngImage(of page: PDFPage, scale: CGFloat) -> Data? {
        let bounds = page.bounds(for: .cropBox)
        // `draw(with:to:)` turns the page by its `/Rotate` and `bounds(for:)`
        // reports the box as the file states it, so a quarter-turned page —
        // the ordinary state of a landscape scan — is drawn across an extent
        // the box itself never mentions. Sized from the box alone, it loses
        // its right-hand half off the edge of the bitmap.
        let size = page.rotation % 180 == 0
            ? bounds.size
            : CGSize(width: bounds.height, height: bounds.width)
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        let cg = context.cgContext
        cg.setFillColor(NSColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // The scale is the whole of the transform: `draw(with:to:)` already
        // puts the box's origin at the context's own, so correcting for a
        // non-zero one here would shift the page off its own bitmap.
        cg.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: cg)
        context.flushGraphics()

        return rep.representation(using: .png, properties: [:])
    }

    /// Picks a filename that doesn't collide with anything already in
    /// `folder`, the way Finder resolves a duplicate — "name.png", then
    /// "name 2.png", "name 3.png", and on from there.
    private func uniqueURL(named name: String, in folder: URL) -> URL {
        var url = folder.appendingPathComponent(name).appendingPathExtension("png")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(suffix)").appendingPathExtension("png")
            suffix += 1
        }
        return url
    }

    // MARK: - Saving

    func saveSelected() {
        guard let document = selectedDocument else { return }
        guard let url = document.url else {
            saveAs(document)
            return
        }
        write(document, to: url)
    }

    func saveSelectedAs() {
        guard let document = selectedDocument else { return }
        saveAs(document)
    }

    private func saveAs(_ document: EditorDocument) {
        let panel = NSSavePanel()
        panel.title = "Save"
        panel.nameFieldStringValue = suggestedName(for: document)
        panel.canCreateDirectories = true

        if document.kind == .rich {
            if document.hasUnreadableImages {
                panel.message = "macOS couldn’t read the pictures in \(document.displayName), so they "
                    + "aren’t in this document and won’t be in the file you save. "
                    + "The original is left alone so it keeps them."
            } else if document.needsSaveAs, let format = document.importedFormat {
                panel.message = "macOS can read \(format.displayName)s but can’t write them. "
                    + "Saving creates a Word (.docx) copy — the original isn’t changed."
            }
        }

        if document.kind == .pdf {
            // `SaveFormat.items(for:)` offers a PDF no formats, so there's no
            // popup to keep the panel's type in step — it's set here instead.
            panel.allowedContentTypes = [.pdf]
            if document.pdfSession?.hasChanges == true {
                panel.message = "The saved PDF keeps everything the original held, with your "
                    + "changes added on the end — including the text you replaced."
            }
        }

        if let directory = document.sourceURL?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }

        // A format popup, so one document can go out as any of several things.
        let items = SaveFormat.items(for: document.kind)
        var accessory: SaveFormatAccessory?
        if !items.isEmpty {
            let controller = SaveFormatAccessory(
                items: items,
                initial: defaultFormat(for: document),
                panel: panel
            )
            panel.accessoryView = controller.view
            accessory = controller
        }

        if panel.runModal() == .OK, let url = panel.url {
            write(document, to: url, format: accessory?.selected ?? .automatic)
        }
    }

    private func defaultFormat(for document: EditorDocument) -> SaveFormat {
        // Plain text goes out under whatever name is typed — the suggested name
        // already carries the extension its language calls for.
        guard document.kind == .rich else { return .automatic }
        // Keep the format it arrived in when macOS can write that; otherwise
        // Word, which everything opens.
        return switch document.sourceURL?.pathExtension.lowercased() {
        case "rtf": .richText
        case "rtfd": .richTextBundle
        case "html", "htm": .webPage
        default: .word
        }
    }

    private func suggestedName(for document: EditorDocument) -> String {
        if let url = document.url {
            return url.lastPathComponent
        }
        if document.kind == .rich {
            // Keep the original extension when macOS can write it; otherwise
            // fall back to the format everything else opens.
            let original = document.sourceURL?.pathExtension.lowercased() ?? ""
            let ext = RichTextWriter.writableExtensions.contains(original) ? original : "docx"
            return document.baseName + "." + ext
        }
        return document.baseName + "." + document.language.fileExtension
    }

    private func write(_ document: EditorDocument, to url: URL, format: SaveFormat = .automatic) {
        // Save is already off for a document that is still opening or that
        // failed to — but it's the file on disk that pays for a slip, so the
        // write refuses one too rather than trusting its caller.
        guard document.canBeSaved else { return }

        // A PDF is already a finished file. Saving it writes the bytes the
        // edits produced — the original with the changes appended — rather
        // than laying anything out afresh.
        if document.kind == .pdf {
            guard let session = document.pdfSession else { return }
            do {
                try session.write(to: url)
                document.markSaved(at: url)
                RecentDocuments.shared.note(url)
                objectWillChange.send()
            } catch {
                showError(title: "The PDF couldn’t be saved.", message: message(for: error))
            }
            return
        }

        guard document.kind == .plain || document.kind == .rich else { return }

        // What actually goes on disk: the characters, or a laid-out document.
        let attributed: NSAttributedString? = if format.needsAttributedText {
            document.kind == .rich
                ? document.attributedText
                : PDFExporter.attributedText(from: document.text, monospaced: document.language != .markdown)
        } else {
            nil
        }

        if let attributed, format != .pdf {
            let losses = RichTextWriter.losses(writing: attributed, to: url)
            if !losses.isEmpty, !document.suppressesFormatWarning {
                guard confirmLossyWrite(document, to: url, losses: losses) else { return }
            }
        }

        do {
            switch (format, attributed) {
            case let (.pdf, .some(text)):
                try PDFExporter.write(text, to: url, layout: document.pageLayout)
            case let (_, .some(text)):
                try RichTextWriter.write(
                    text,
                    to: url,
                    layout: document.pageLayout,
                    documentAttributes: document.documentAttributes
                )
            case (_, .none):
                // Plain formats: write the characters, whatever the extension.
                try characters(of: document, as: format).write(to: url, atomically: true, encoding: .utf8)
            }

            // Saving a copy in another format leaves the document pointing at
            // its original; only a like-for-like save adopts the new file.
            if adoptsFile(document: document, format: format, url: url) {
                document.markSaved(at: url)
                RecentDocuments.shared.note(url)
            }
            objectWillChange.send()
        } catch {
            showError(title: "The file couldn’t be saved.", message: message(for: error))
        }
    }

    /// The characters to write for a format that carries no formatting.
    ///
    /// Flattening a formatted document to Markdown is worth doing properly —
    /// its headings, bold, lists, and links all have Markdown spellings, and
    /// `attributedText.string` would throw every one of them away.
    private func characters(of document: EditorDocument, as format: SaveFormat) -> String {
        guard document.kind == .rich else { return document.text }
        if case let .text(text) = format, text.language == .markdown {
            return RichTextMarkdown.convert(document.attributedText)
        }
        return document.attributedText.string
    }

    /// True when the file just written is the document itself rather than an
    /// export of it — a PDF or a flattened copy shouldn't steal the tab.
    private func adoptsFile(document: EditorDocument, format: SaveFormat, url: URL) -> Bool {
        switch document.kind {
        // Text stays text whatever extension it goes out under, so the tab
        // follows it — the file just written is the document.
        case .plain: format.isPlainCharacters
        // A formatted document only follows a format that kept its formatting.
        case .rich: !format.isPlainCharacters && format != .pdf
        default: false
        }
    }

    /// Asks before a save simplifies a document, and offers the format that
    /// wouldn't. Returns `true` when the caller should go ahead with the write.
    private func confirmLossyWrite(_ document: EditorDocument, to url: URL, losses: [String]) -> Bool {
        let format = url.pathExtension.uppercased()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Saving as \(format) will simplify “\(url.lastPathComponent)”."
        alert.informativeText = "macOS can’t write \(list(losses)) into a \(format) file. "
            + "Rich Text keeps everything, and Word, Pages, and Google Docs all open Rich Text files."
        alert.addButton(withTitle: "Save as Rich Text…")
        alert.addButton(withTitle: "Save as \(format) Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t ask again for this document"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            document.suppressesFormatWarning = true
        }

        switch response {
        case .alertFirstButtonReturn:
            saveAsRichText(document)
            return false
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    private func saveAsRichText(_ document: EditorDocument) {
        let panel = NSSavePanel()
        panel.title = "Save as Rich Text"
        panel.nameFieldStringValue = document.baseName + ".rtf"
        panel.allowedContentTypes = [.rtf]
        panel.canCreateDirectories = true
        if let directory = (document.url ?? document.sourceURL)?.deletingLastPathComponent() {
            panel.directoryURL = directory
        }
        if panel.runModal() == .OK, let url = panel.url {
            write(document, to: url)
        }
    }

    private func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) or \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", or " + (items.last ?? "")
        }
    }

    // MARK: - Closing

    /// What a review of unsaved work is standing in the way of. The only thing
    /// it changes is the sentence, but that sentence is the point: "before
    /// quitting" and "before closing the window" are different promises.
    enum ReviewReason {
        case quitting
        case closingTheWindow

        var phrase: String {
            switch self {
            case .quitting: "quitting"
            case .closingTheWindow: "closing the window"
            }
        }
    }

    /// The review macOS puts in front of anything that would take unsaved work
    /// with it: how many documents are unsaved, and then — if the answer is
    /// Review Changes — each of them brought to the front in turn with Save,
    /// Don’t Save, or Cancel.
    ///
    /// Returns true when whatever asked may go ahead. Cancel anywhere in the
    /// walk answers false, and nothing is closed or quit.
    ///
    /// TextEdit’s wording, deliberately: this is the one alert in the app
    /// standing between somebody and a lost morning’s work, and the words they
    /// already know are the ones least likely to be misread in a hurry.
    @discardableResult
    func reviewUnsavedChanges(before reason: ReviewReason) -> Bool {
        let unsaved = documents.filter(\.isModified)
        guard !unsaved.isEmpty else { return true }
        // One document needs no summary of itself — asking about it directly is
        // shorter, and it is the same alert closing its tab would put up.
        guard unsaved.count > 1 else { return reviewEach(of: unsaved) }

        let alert = NSAlert()
        alert.messageText = "You have \(unsaved.count) documents with unsaved changes. "
            + "Do you want to review these changes before \(reason.phrase)?"
        alert.informativeText = "If you don’t review your documents, all your changes will be lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Review Changes…")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return reviewEach(of: unsaved)
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    private func reviewEach(of unsaved: [EditorDocument]) -> Bool {
        for document in unsaved {
            // Whatever is being asked about is put on screen first. A file name
            // in an alert is not enough to remember what is in the file, and
            // Don’t Save is not a button to press from memory.
            selectedID = document.id
            guard askAboutChanges(to: document) else { return false }
        }
        return true
    }

    /// Asks about one document’s unsaved changes.
    ///
    /// True means the caller may carry on — the changes were saved, or
    /// deliberately given up. False means Cancel, and nothing should happen at
    /// all. Shared by closing a tab and by the quit and window-close reviews, so
    /// all three ask in exactly the same words.
    private func askAboutChanges(to document: EditorDocument) -> Bool {
        guard document.isModified else { return true }

        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes you made to “\(document.displayName)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // Save works on the selected document, so the one being asked about
            // is made the selected one for the length of the write — including
            // the Save As an untitled document needs.
            let previousSelection = selectedID
            selectedID = document.id
            saveSelected()
            selectedID = previousSelection
            // A Save As that was cancelled leaves the document exactly as it
            // was, and carrying on would throw away what it just asked to keep.
            return !document.isModified
        case .alertThirdButtonReturn:
            return true
        default:
            return false
        }
    }

    /// Drops every open document without asking again.
    ///
    /// What closing the window does once its review has been answered. Without
    /// it the documents live on in a singleton with no window to reach them
    /// through, and the next quit asks again about changes the user has already
    /// said Don’t Save to.
    func discardAllDocuments() {
        documents.removeAll()
        selectedID = isShowingSettings ? Self.settingsTabID : nil
    }

    func close(_ document: EditorDocument) {
        guard askAboutChanges(to: document) else { return }

        guard let index = documents.firstIndex(where: { $0.id == document.id }) else { return }
        documents.remove(at: index)
        if selectedID == document.id {
            selectedID = documents.indices.contains(index) ? documents[index].id : documents.last?.id
            // Closing the last document with Settings open lands there rather
            // than on nothing, since Settings is still a tab in the strip.
            if selectedID == nil, isShowingSettings {
                selectedID = Self.settingsTabID
            }
        }
    }

    // MARK: - Actions

    func formatSelectedJSON() {
        guard let document = selectedDocument else { return }
        do {
            let data = Data(document.text.utf8)
            let value = try JSONSerialization.jsonObject(with: data)
            let formatted = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            document.text = String(decoding: formatted, as: UTF8.self) + "\n"
        } catch {
            showError(title: "The JSON couldn’t be formatted.", message: error.localizedDescription)
        }
    }

    func revealInFinder(_ document: EditorDocument) {
        guard let url = document.url ?? document.sourceURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
