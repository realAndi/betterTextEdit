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

    /// Brings back text the last session never got to save. Called once, as the
    /// app comes up.
    func restoreDrafts() {
        for draft in DraftStore.standard.all() {
            guard let document = EditorDocument.restored(from: draft) else {
                DraftStore.standard.enqueue(.remove(draft.id))
                continue
            }
            add(document)
        }
    }

    /// Reads a formatted document or a PDF again, in a tab that takes the old
    /// one's place. Text catches up where it stands instead — see
    /// `EditorDocument.revertToDisk()`.
    func reloadFromDisk(_ document: EditorDocument) {
        guard document.kind != .plain else { return document.revertToDisk() }
        guard let url = document.url, let index = documents.firstIndex(where: { $0.id == document.id }) else { return }
        documents.remove(at: index)
        open(url)
        if let opened = documents.popLast() { documents.insert(opened, at: index) }
    }

    /// Asks before a save goes over changes made by something else.
    func confirmOverwriting(_ document: EditorDocument, at url: URL) -> Bool {
        guard url.standardizedFileURL == document.url?.standardizedFileURL, document.wouldOverwriteChanges() else {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(document.displayName)” has been changed by another app."
        alert.informativeText = "Saving will replace those changes with yours. To keep both, cancel and use Save As."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func add(_ document: EditorDocument) {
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

    // MARK: - Combining files

    /// The files being put together, while their sheet is open.
    @Published var combining: PDFCombineModel?

    func combineFiles() {
        let model = PDFCombineModel()
        model.choose()
        if !model.items.isEmpty || model.problem != nil { combining = model }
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

    func message(for error: Error) -> String {
        guard let recovery = (error as? LocalizedError)?.recoverySuggestion else {
            return error.localizedDescription
        }
        return error.localizedDescription + "\n\n" + recovery
    }

    // MARK: - Converting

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
    func pngImage(of page: PDFPage, scale: CGFloat) -> Data? {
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
    func uniqueURL(named name: String, in folder: URL, extension type: String = "png") -> URL {
        var url = folder.appendingPathComponent(name).appendingPathExtension(type)
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(suffix)").appendingPathExtension(type)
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
            } else if document.needsSaveAs, let source = document.sourceURL {
                switch source.pathExtension.lowercased() {
                case "dotx", "dotm":
                    panel.message = "This is a Word template. Saving creates a new Word document from it — "
                        + "the template isn’t changed."
                case "docm":
                    panel.message = "Macros can’t be saved, so this creates a Word (.docx) copy without them. "
                        + "The original keeps its macros."
                case "doc":
                    panel.message = "Saving creates a Word (.docx) copy, which keeps more of the formatting than "
                        + "the older format can. The original isn’t changed."
                default:
                    if let format = document.importedFormat {
                        panel.message = "macOS can read \(format.displayName)s but can’t write them. "
                            + "Saving creates a Word (.docx) copy — the original isn’t changed."
                    }
                }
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
        let items = SaveFormat.items(for: document.kind, isMarkdown: document.language == .markdown)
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
        case "odt", "fodt": .openDocument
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

    private func write(_ document: EditorDocument, to url: URL, format requested: SaveFormat = .automatic) {
        // Save is already off for a document that is still opening or that
        // failed to — but it's the file on disk that pays for a slip, so the
        // write refuses one too rather than trusting its caller.
        guard document.canBeSaved else { return }

        // A PDF is already a finished file. Saving it writes the bytes the
        // edits produced — the original with the changes appended — rather
        // than laying anything out afresh.
        if document.kind == .pdf {
            guard let session = document.pdfSession, confirmOverwriting(document, at: url) else { return }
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
        let format = resolvedFormat(requested, for: document, url: url)
        guard confirmOverwriting(document, at: url) else { return }

        // Markdown already says what a web page needs to, so it goes out as one
        // written by hand would be rather than as styled text.
        if format == .webPage, document.kind == .plain, document.language == .markdown {
            do {
                let page = MarkdownHTML.page(MarkdownDocument(parsing: document.text), title: document.baseName)
                try SafeFileWriter.write(Data(page.utf8), to: url)
            } catch {
                showError(title: "The file couldn’t be saved.", message: message(for: error))
            }
            return
        }

        // What actually goes on disk: the characters, or a laid-out document.
        let attributed: NSAttributedString? = if format.needsAttributedText {
            formattedText(of: document)
        } else {
            nil
        }

        if let attributed, format != .pdf {
            let losses = RichTextWriter.losses(writing: attributed, to: url)
            if !losses.isEmpty, !document.suppressesFormatWarning {
                guard confirmLossyWrite(document, to: url, losses: losses) else { return }
            }
        }

        // Writing over the Word file this came from is the one save that can
        // destroy something the user never saw go missing: comments, tracked
        // changes, and the like were never read in, so they can't be written
        // back. A copy elsewhere leaves the original holding them.
        if document.kind == .rich, !document.unsupportedFeatures.isEmpty, !document.acceptsFeatureLoss,
           url.standardizedFileURL == document.sourceURL?.standardizedFileURL {
            guard confirmFeatureLoss(document) else { return }
        }

        do {
            switch (format, attributed) {
            case let (.pdf, .some(text)):
                try PDFExporter.write(text, to: url, layout: printLayout(of: document))
            case let (_, .some(text)):
                try RichTextWriter.write(
                    text,
                    to: url,
                    layout: document.pageLayout,
                    documentAttributes: document.documentAttributes,
                    source: document.sourceURL
                )
            case (_, .none):
                // Plain formats: write the characters, whatever the extension,
                // in the encoding and line endings the file came with.
                let text = characters(of: document, as: format)
                guard let fileFormat = textFormat(for: document, writing: text) else { return }
                try SafeFileWriter.write(try fileFormat.encode(text), to: url)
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

    /// A document laid out for a page: as it is when it has formatting, as what
    /// it means when it's Markdown, and as code otherwise.
    private func formattedText(of document: EditorDocument) -> NSAttributedString {
        if document.kind == .rich { return document.attributedText }
        guard document.language == .markdown else {
            return PDFExporter.attributedText(from: document.text, monospaced: true)
        }
        return MarkdownRichText.attributed(
            MarkdownDocument(parsing: document.text),
            directory: document.resourceDirectory,
            width: document.pageLayout.textWidth
        )
    }

    /// The page a document goes onto. Markdown is laid out by Word's measure,
    /// so that its PDF matches the Word document made from the same text.
    private func printLayout(of document: EditorDocument) -> PageLayout {
        var layout = document.pageLayout
        if document.kind == .plain, document.language == .markdown { layout.usesWordMetrics = true }
        return layout
    }

    /// Puts the whole Markdown document on the clipboard as formatted text, for
    /// pasting into an email or a word processor.
    func copyMarkdownAsRichText() {
        guard let document = selectedDocument, document.kind == .plain, document.language == .markdown else { return }
        let text = formattedText(of: document)
        let html = MarkdownHTML.body(MarkdownDocument(parsing: document.text))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(html, forType: .html)
        if let rtf = text.rtf(from: NSRange(location: 0, length: text.length)) { pasteboard.setData(rtf, forType: .rtf) }
        pasteboard.setString(document.text, forType: .string)
    }

    /// What "automatic" means for this document and this file.
    ///
    /// For text it means the characters, whatever the extension. For a
    /// formatted document it has to mean the format the file's name says —
    /// ⌘S has no popup to consult, and treating it as "just the characters"
    /// would write a Word document's bare text over the Word document.
    private func resolvedFormat(_ format: SaveFormat, for document: EditorDocument, url: URL) -> SaveFormat {
        guard format == .automatic, document.kind == .rich else { return format }
        switch url.pathExtension.lowercased() {
        case "docx": return .word
        case "doc": return .word97
        case "odt": return .openDocument
        case "rtf": return .richText
        case "rtfd": return .richTextBundle
        case "html", "htm": return .webPage
        case "pdf": return .pdf
        default:
            if let text = TextFormatCatalog.format(forExtension: url.pathExtension) { return .text(text) }
            return .word
        }
    }

    /// The encoding and line endings to write `text` with: the document's own
    /// for text, plain UTF-8 for a formatted document flattened to text.
    ///
    /// A file read as Windows 1252 can't hold an emoji typed into it. Rather
    /// than fail the save or quietly write question marks, offer UTF-8, which
    /// holds everything. `nil` means the user cancelled.
    private func textFormat(for document: EditorDocument, writing text: String) -> TextFileFormat? {
        guard document.kind == .plain else { return .standard }
        let format = document.textFormat
        guard !format.canEncode(text) else { return format }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(document.displayName)” has characters that can’t be saved as \(format.encoding.name)."
        alert.informativeText = "UTF-8 can hold every character, and almost every app reads it. "
            + "Saving in \(format.encoding.name) isn’t possible without losing some of the text."
        alert.addButton(withTitle: "Save as UTF-8")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        document.textFormat.encoding = .utf8
        document.textFormat.byteOrderMark = false
        return document.textFormat
    }

    /// Reads a text file again in an encoding the user picked — for a file
    /// whose encoding was guessed wrong, which shows up as accented letters
    /// turned into pairs of odd symbols.
    func reopen(_ document: EditorDocument, encoding: TextFileFormat.Encoding) {
        guard document.kind == .plain, let url = document.sourceURL ?? document.url else { return }
        if document.isModified {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Reopening “\(document.displayName)” will discard your changes."
            alert.informativeText = "The file is read again from disk as \(encoding.name)."
            alert.addButton(withTitle: "Reopen")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        Task {
            do {
                let payload = try await DocumentImporter.loadPlainText(url, encoding: encoding)
                document.apply(payload, from: url)
                objectWillChange.send()
            } catch {
                showError(
                    title: "“\(document.displayName)” isn’t valid \(encoding.name).",
                    message: "Its bytes don’t make sense in that encoding. Try another one."
                )
            }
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

    /// Asks before a save over the original Word file drops what betterTextEdit
    /// couldn't read. Returns `true` when the caller should go ahead.
    private func confirmFeatureLoss(_ document: EditorDocument) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Saving over “\(document.displayName)” will remove its \(list(document.unsupportedFeatures))."
        alert.informativeText = "betterTextEdit shows everything else in this document, but it can’t keep "
            + "\(list(document.unsupportedFeatures)). Saving a copy leaves the original exactly as it was."
        alert.addButton(withTitle: "Save a Copy…")
        alert.addButton(withTitle: "Save Anyway")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            saveAs(document)
            return false
        case .alertSecondButtonReturn:
            document.acceptsFeatureLoss = true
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

    // MARK: - Printing

    /// Prints whatever's on screen, the way it would print from the app that
    /// made it: a formatted document at its own paper size and margins, a PDF
    /// as its pages, a picture scaled to the page, and text in the editor's
    /// typeface. The panel comes down as a sheet on the window.
    func printSelected() {
        guard let document = selectedDocument else { return }

        let operation: NSPrintOperation?
        switch document.kind {
        case .rich:
            let layout = document.pageLayout
            operation = PDFExporter.operation(
                for: document.attributedText,
                layout: layout,
                printInfo: PDFExporter.printInfo(for: layout)
            )
        case .plain:
            let text = document.language == .plainText
                ? PDFExporter.attributedText(from: document.text, monospaced: false)
                : formattedText(of: document)
            let layout = printLayout(of: document)
            operation = PDFExporter.operation(for: text, layout: layout, printInfo: PDFExporter.printInfo(for: layout))
        case .pdf:
            operation = document.pdf?.printOperation(for: NSPrintInfo.shared, scalingMode: .pageScaleToFit, autoRotate: true)
        case .image:
            guard let image = document.image?.frames.first?.image else { return }
            // A copy, so fitting this picture to the page doesn't become the
            // setting for everything printed afterwards.
            let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
            info.horizontalPagination = .fit
            info.verticalPagination = .fit
            info.isHorizontallyCentered = true
            info.isVerticallyCentered = true
            let view = NSImageView(frame: NSRect(origin: .zero, size: image.size))
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            operation = NSPrintOperation(view: view, printInfo: info)
        }

        guard let operation else { return }
        operation.jobTitle = document.displayName
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        if let window = NSApp.keyWindow {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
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
        document.discardDraft()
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

    func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
