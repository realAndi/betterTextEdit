import AppKit
import Combine
import Foundation
import PDFKit

/// A caret and a scroll position. Not published: nothing is drawn from it.
final class EditorPlace {
    var selection = NSRange(location: 0, length: 0)
    var origin = NSPoint.zero
}

@MainActor
final class EditorDocument: ObservableObject, Identifiable {
    /// What kind of thing this document holds, which decides which editor it
    /// gets and how it is saved.
    enum Kind {
        /// Text or source code, edited as characters.
        case plain
        /// A word-processor document, edited with its formatting intact.
        case rich
        /// A PDF, shown as a PDF.
        case pdf
        /// A picture, shown as a picture.
        case image
    }

    enum PreviewMode: String, CaseIterable, Identifiable {
        case source
        case split
        case preview

        var id: String { rawValue }

        var label: String {
            switch self {
            case .source: "Source"
            case .split: "Split"
            case .preview: "Preview"
            }
        }

        var symbol: String {
            switch self {
            case .source: "chevron.left.forwardslash.chevron.right"
            case .split: "rectangle.split.2x1"
            case .preview: "doc.richtext"
            }
        }
    }

    let id = UUID()
    @Published private(set) var kind: Kind = .plain
    @Published var text: String {
        didSet {
            scheduleDetection()
            scheduleDraft()
        }
    }
    @Published var previewMode: PreviewMode = .split
    @Published var cursorLine = 1
    @Published var cursorColumn = 1
    @Published var isLoading = false
    @Published var errorMessage: String?

    /// The live storage behind a formatted document. The text view edits this
    /// object directly, which is what keeps fonts, colours, spacing, lists, and
    /// tables intact through an edit-and-save round trip.
    let storage = NSTextStorage()

    /// Tracks edits to `storage`, which — unlike a `String` — can't be compared
    /// against a saved copy cheaply.
    @Published private(set) var richIsEdited = false

    /// Formatting state for the toolbar and the Format menu.
    let formatting = RichTextController()

    /// Reading the text off a scan or a picture, while that's under way.
    let recognition = TextRecognition()

    /// Set once the user has been told what a lossy save format will drop and
    /// has chosen to keep going.
    var suppressesFormatWarning = false

    /// The file this came from has embedded images macOS can't write back out.
    private(set) var hasUnreadableImages = false

    /// How many of those images betterTextEdit recovered from the package to show.
    private(set) var displayedImageCount = 0

    /// What to tell the user about this document's pictures, if anything.
    var imageNote: String? {
        guard hasUnreadableImages else { return nil }
        return displayedImageCount > 0 ? "Images won’t be saved" : "Images not shown"
    }

    /// Things in the Word file this came from that never reached the editor —
    /// comments, tracked changes, text boxes — and so can't be saved back.
    private(set) var unsupportedFeatures: [String] = []

    /// Set once the user has agreed that saving over the original may drop
    /// `unsupportedFeatures`, so they're asked once rather than on every ⌘S.
    var acceptsFeatureLoss = false

    /// Where the caret and the scroll were, so that coming back to this tab is
    /// coming back to the same place. The editor view is built afresh each time
    /// a tab is shown, and would otherwise start over.
    let place = EditorPlace()

    /// The Markdown in this document, parsed for the preview and the outline.
    let markdown = MarkdownSession()

    /// How the file on disk stands against what was last read or written here.
    enum DiskState {
        case current
        /// Something else has written it, and there are changes here too.
        case changed
        case missing
    }

    @Published private(set) var diskState = DiskState.current
    private var stamp: FileStamp?
    private var watcher: FileWatcher?

    private var draftID = UUID()
    private var draftTask: Task<Void, Never>?
    private var hasDraft = false

    private(set) var pdf: PDFDocument?

    /// Editing state for a PDF: the file's bytes, the runs on the page, and
    /// the undo stack. Nil for everything that isn't a PDF.
    private(set) var pdfSession: PDFEditSession?
    private var pdfObserver: AnyCancellable?
    private(set) var image: ImageDocument?
    private(set) var pageLayout = PageLayout()
    private(set) var documentAttributes: [NSAttributedString.DocumentAttributeKey: Any] = [:]

    /// Where Save writes. `nil` until the document has a home on disk it can
    /// actually be written to.
    var url: URL?

    /// The file this document was read from, whatever its format.
    private(set) var sourceURL: URL?

    private(set) var importedFormat: DocumentImporter.Format?
    private var languageOverride: FileLanguage?
    private(set) var persistedText: String

    /// How the text is laid out on disk — encoding, byte-order mark, line
    /// endings. Changing it is an edit: the characters are the same, but the
    /// next save writes different bytes.
    @Published var textFormat = TextFileFormat.standard {
        didSet { if textFormat != oldValue { textFormatIsEdited = true } }
    }

    @Published private(set) var textFormatIsEdited = false
    private(set) var untitledName: String

    /// A language the user picked by hand, which beats both the file name and
    /// anything detection makes of the contents.
    @Published private(set) var chosenLanguage: FileLanguage?

    /// What the contents look like, for text with no filename to go on. Kept
    /// up to date a beat behind the typing rather than on the keystroke, so
    /// reading a document costs nothing while it's being written.
    @Published private(set) var detectedLanguage: FileLanguage = .plainText
    private var detectionTask: Task<Void, Never>?

    init(text: String = "", url: URL? = nil, untitledName: String = "Untitled") {
        self.text = text
        persistedText = text
        self.url = url
        sourceURL = url
        self.untitledName = untitledName
        // A document nobody has opened yet starts as source. Detection can turn
        // an untitled buffer into Markdown mid-sentence, and splitting the
        // window out from under the cursor would be rude — the preview is a
        // click away in the toolbar once it's available.
        previewMode = .source
    }

    /// Creates a formatted document that hasn't been saved anywhere yet — the
    /// result of extracting a PDF's text, for example.
    static func formatted(
        _ attributed: NSAttributedString,
        name: String,
        layout: PageLayout = PageLayout()
    ) -> EditorDocument {
        let document = EditorDocument(untitledName: name)
        document.kind = .rich
        document.languageOverride = .richText
        document.pageLayout = layout
        document.storage.setAttributedString(attributed)
        document.richIsEdited = true
        return document
    }

    /// Creates a PDF that has never been on disk — a document assembled out of
    /// scans rather than opened.
    ///
    /// It has no `url`, so Save asks where to put it like any other untitled
    /// document, and it counts as modified from the moment it exists: nothing
    /// has been *edited*, but closing the tab would throw away the only copy of
    /// what was scanned.
    static func pdf(_ data: Data, name: String) -> EditorDocument? {
        guard let pdf = PDFDocument(data: data) else { return nil }
        let document = EditorDocument(untitledName: name)
        document.load(pdf, data: data, from: nil)
        document.isUnsaved = true
        return document
    }

    /// Creates an unsaved Markdown document — what converting a formatted
    /// document or a PDF produces.
    static func markdown(_ text: String, name: String) -> EditorDocument {
        let document = EditorDocument(text: text, untitledName: name)
        document.languageOverride = .markdown
        document.previewMode = .split
        document.persistedText = ""
        document.scheduleDraft()
        return document
    }

    var displayName: String {
        (url ?? sourceURL)?.lastPathComponent ?? untitledName
    }

    /// The name to suggest in the Save panel, without an extension.
    var baseName: String {
        (url ?? sourceURL)?.deletingPathExtension().lastPathComponent ?? untitledName
    }

    var pathLabel: String {
        (url ?? sourceURL)?.deletingLastPathComponent().path(percentEncoded: false) ?? "Unsaved document"
    }

    /// What this document is, in order of how much the answer can be trusted:
    /// what the user said, what kind of file it is, what its name says, and —
    /// for anything still unaccounted for — what's actually written in it.
    var language: FileLanguage {
        if let chosenLanguage { return chosenLanguage }
        if let languageOverride { return languageOverride }
        if let url = url ?? sourceURL, let named = FileLanguage.known(for: url) { return named }
        return kind == .plain ? detectedLanguage : .plainText
    }

    /// True when nothing but the contents decided the language — the case the
    /// status bar labels as automatic.
    var languageWasDetected: Bool {
        guard chosenLanguage == nil, languageOverride == nil, kind == .plain else { return false }
        guard let url = url ?? sourceURL else { return true }
        return FileLanguage.known(for: url) == nil
    }

    /// Re-reads the contents shortly after the typing stops.
    ///
    /// A beat's delay is what keeps this off the keystroke path — and it also
    /// keeps the editor from changing its mind about a file halfway through the
    /// line that decides it.
    private func scheduleDetection() {
        guard languageWasDetected else { return }
        detectionTask?.cancel()
        detectionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.detectNow()
        }
    }

    /// Re-reads the contents straight away — for a file that has just been
    /// opened, where waiting would mean a visible beat of unhighlighted text.
    private func detectNow() {
        detectionTask?.cancel()
        let found = LanguageDetector.detect(in: text) ?? .plainText
        guard found != detectedLanguage else { return }
        detectedLanguage = found
        objectWillChange.send()
    }

    /// Sets the language by hand, or hands it back to detection with `nil`.
    func setLanguage(_ language: FileLanguage?) {
        chosenLanguage = language
        if language == nil {
            // Nothing has been watching the contents while a hand-picked
            // language was in force, so catch up before answering.
            if languageWasDetected { detectNow() }
        } else if supportsPreview, previewMode == .source {
            // Asking for Markdown or HTML by name is as good as asking to see
            // it rendered.
            previewMode = .split
        }
        objectWillChange.send()
    }

    /// True for a document whose contents exist only here — a PDF made out of
    /// scans, which has never been written anywhere.
    ///
    /// Not the same as having no `url`, which a PDF also has when it is one
    /// this engine refuses to write into. One of those is read-only and this
    /// one is merely unsaved, and the status bar has to be able to tell them
    /// apart.
    private(set) var isUnsaved = false

    var isModified: Bool {
        switch kind {
        case .plain: text != persistedText || textFormatIsEdited
        case .rich: richIsEdited
        case .pdf: isUnsaved || (pdfSession?.hasChanges ?? false)
        case .image: false
        }
    }

    /// Whether Save has anything it can write. A document still being read, or
    /// one that failed to open, is a placeholder standing in for the file on
    /// disk — writing its empty text back would wipe out the real thing.
    var canBeSaved: Bool {
        guard !isLoading, errorMessage == nil else { return false }
        return switch kind {
        case .plain, .rich: true
        // A PDF whose edits can't be written back is open to read, not to
        // save — see `PDFEditSession.blockedReason`.
        case .pdf: pdfSession?.canEdit == true
        case .image: false
        }
    }

    /// The kinds of source worth rendering as well as editing, and the renderer
    /// each one gets. `nil` for everything else — plain text, code, JSON — which
    /// is only ever edited, never previewed.
    enum PreviewKind {
        case markdown
        case html
        case svg
    }

    /// Which preview this document supports, if any. Language is checked before
    /// the SVG content sniff, so a Markdown or HTML file that merely *contains*
    /// an `<svg>` tag still previews as Markdown or HTML.
    var previewKind: PreviewKind? {
        guard kind == .plain else { return nil }
        if language == .html { return .html }
        if language == .markdown { return .markdown }
        if isSVG { return .svg }
        return nil
    }

    /// Source that's worth seeing rendered as well as edited.
    var supportsPreview: Bool {
        previewKind != nil
    }

    /// True when this text is an SVG — so it can be rasterised to PNG. Recognised
    /// by name for a file, and by a leading `<svg` for anything untitled or
    /// oddly named.
    var isSVG: Bool {
        guard kind == .plain else { return false }
        if (url ?? sourceURL)?.pathExtension.lowercased() == "svg" { return true }
        return text.prefix(1024).range(of: "<svg", options: .caseInsensitive) != nil
    }

    /// The folder a preview resolves its relative links, images, and scripts
    /// against. `nil` for a document that has never been saved.
    var resourceDirectory: URL? {
        (url ?? sourceURL)?.deletingLastPathComponent()
    }

    /// True when the file this came from can't be written back — either because
    /// macOS has no writer for it, or because it sits somewhere read-only.
    var needsSaveAs: Bool {
        url == nil
    }

    var attributedText: NSAttributedString {
        storage
    }

    // MARK: - Loading

    func apply(_ payload: DocumentImporter.Payload, from source: URL) {
        sourceURL = source
        importedFormat = payload.format
        documentAttributes = payload.documentAttributes
        pageLayout = payload.layout

        switch payload.content {
        case let .plain(text):
            kind = .plain
            self.text = text
            persistedText = text
            textFormat = payload.textFormat
            textFormatIsEdited = false
            languageOverride = nil
            url = source
            // A `.conf`, a `.zshrc`, or anything else the name doesn't explain
            // is read now rather than a beat later, so the file arrives already
            // highlighted.
            if languageWasDetected { detectNow() }
            if supportsPreview { previewMode = .split }

        case let .rich(attributed):
            kind = .rich
            languageOverride = .richText
            storage.setAttributedString(attributed)
            richIsEdited = false
            hasUnreadableImages = payload.hasUnreadableImages
            displayedImageCount = payload.displayedImageCount
            unsupportedFeatures = payload.unsupportedFeatures
            // Formats macOS can write are saved straight back where they came
            // from; the read-only ones start unsaved so Save can't clobber them.
            // A file whose images macOS couldn't read is treated as read-only
            // too — saving over it would delete pictures we never even saw.
            url = RichTextWriter.canWrite(source) && !hasUnreadableImages ? source : nil

        case let .pdf(document, data, password):
            load(document, data: data, password: password, from: source)

        case let .image(document):
            kind = .image
            languageOverride = .image
            image = document
            url = nil
        }

        followFile()
        objectWillChange.send()
    }

    // MARK: - The file on disk

    /// Takes the file as it is now for the one this document matches, and
    /// watches for that to stop being true.
    private func followFile() {
        diskState = .current
        stamp = url.flatMap(FileStamp.init)
        watcher = url.map { url in FileWatcher(url) { [weak self] in self?.checkDisk() } }
    }

    /// Catches up with the file, if something else has written it. With no
    /// changes here the new text simply appears; with some, the choice is the
    /// user's, and the banner over the editor puts it to them.
    func checkDisk() {
        guard let url, !isLoading, errorMessage == nil else { return }
        guard let now = FileStamp(url) else {
            diskState = .missing
            return
        }
        guard now != stamp else {
            if diskState == .missing { diskState = .current }
            return
        }
        guard kind == .plain else {
            diskState = .changed
            return
        }
        Task {
            guard let (text, format) = try? await Self.read(url, like: textFormat), url == self.url else { return }
            if !isModified || text == self.text {
                adopt(text, format)
            } else if text != persistedText {
                diskState = .changed
                return
            }
            stamp = now
            diskState = .current
        }
    }

    /// Takes the text on disk in place of what's here. The editor makes it a
    /// change like any other, so Undo brings back what it replaced.
    func revertToDisk() {
        guard let url, kind == .plain else { return }
        Task {
            guard let (text, format) = try? await Self.read(url, like: textFormat), url == self.url else { return }
            adopt(text, format)
            stamp = FileStamp(url)
            diskState = .current
        }
    }

    /// Settles a conflict in favour of what's here: the next save goes over the
    /// file as it now stands.
    func keepOverDisk() {
        stamp = url.flatMap(FileStamp.init)
        diskState = .current
    }

    /// Whether saving now would write over somebody else's changes.
    func wouldOverwriteChanges() -> Bool {
        guard let url, let stamp, let now = FileStamp(url), now != stamp else { return false }
        // The same words written again are nobody's change.
        if kind == .plain, let data = try? Data(contentsOf: url),
           let (text, _) = try? TextFileFormat.decode(data, as: Self.knownEncoding(textFormat)) {
            return text != persistedText
        }
        return true
    }

    private func adopt(_ text: String, _ format: TextFileFormat) {
        persistedText = text
        if self.text != text { self.text = text }
        textFormat = format
        textFormatIsEdited = false
        discardDraft()
    }

    private static func read(_ url: URL, like format: TextFileFormat) async throws -> (String, TextFileFormat) {
        let payload = try await DocumentImporter.loadPlainText(url, encoding: knownEncoding(format))
        guard case let .plain(text) = payload.content else { throw DocumentImporter.ImportError.notText }
        return (text, payload.textFormat)
    }

    /// An encoding other than UTF-8 was either marked in the file or settled by
    /// the user, so it's kept to rather than guessed at again.
    private static func knownEncoding(_ format: TextFileFormat) -> TextFileFormat.Encoding? {
        format.encoding == .utf8 ? nil : format.encoding
    }

    // MARK: - Drafts

    /// Puts unsaved text somewhere safe once the typing pauses. See `DraftStore`.
    private func scheduleDraft() {
        guard kind == .plain, !isLoading else { return }
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.updateDraft()
        }
    }

    private func updateDraft() {
        guard kind == .plain, isModified else { return discardDraft() }
        hasDraft = true
        DraftStore.standard.enqueue(.save(DraftStore.Draft(
            id: draftID,
            path: url?.path,
            name: untitledName,
            text: text,
            language: chosenLanguage?.rawValue ?? languageOverride?.rawValue,
            encoding: textFormat.encoding.rawValue,
            byteOrderMark: textFormat.byteOrderMark,
            lineEnding: textFormat.lineEnding.rawValue,
            fileModified: stamp?.modified
        )))
    }

    func discardDraft() {
        draftTask?.cancel()
        guard hasDraft else { return }
        hasDraft = false
        DraftStore.standard.enqueue(.remove(draftID))
    }

    /// Picks up where a session that ended badly left off: the draft's text,
    /// unsaved, over the file it belongs to. `nil` when there's nothing in it
    /// the file doesn't already have.
    static func restored(from draft: DraftStore.Draft) -> EditorDocument? {
        var format = TextFileFormat()
        format.encoding = TextFileFormat.Encoding(rawValue: draft.encoding) ?? .utf8
        format.byteOrderMark = draft.byteOrderMark
        format.lineEnding = TextFileFormat.LineEnding(rawValue: draft.lineEnding) ?? .lf

        let file = draft.path.map { URL(fileURLWithPath: $0) }
        let original = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? TextFileFormat.decode($0, as: knownEncoding(format)).0 }
        guard draft.text != original ?? "" else { return nil }

        // A file that has gone leaves an untitled document with its name.
        let document = EditorDocument(
            text: draft.text,
            url: original == nil ? nil : file,
            untitledName: file?.lastPathComponent ?? draft.name
        )
        document.draftID = draft.id
        document.hasDraft = true
        document.persistedText = original ?? ""
        document.textFormat = format
        document.textFormatIsEdited = false
        document.chosenLanguage = draft.language.flatMap(FileLanguage.init(rawValue:))
        if document.languageWasDetected { document.detectNow() }
        document.followFile()
        if original != nil, let modified = draft.fileModified, modified != document.stamp?.modified {
            document.diskState = .changed
        }
        return document
    }

    /// Takes on a PDF, whether it was read from a file or made here.
    ///
    /// `source` is where Save writes back to, and is nil for a document that
    /// has never been anywhere.
    private func load(_ pdf: PDFDocument, data: Data, password: String = "", from source: URL?) {
        kind = .pdf
        languageOverride = .pdf
        self.pdf = pdf
        let session = PDFEditSession(data: data, document: pdf, password: password)
        pdfSession = session
        // Whether Save can write back where it came from is the same
        // question as whether the file can be edited at all: a damaged or
        // encrypted PDF is shown, never written over.
        url = session?.canEdit == true || session?.needsOwnerPassword == true ? source : nil
        // The session owns the document once editing starts, and the tab's
        // modified dot has to follow it.
        pdfObserver = session?.objectWillChange.sink { [weak self] in
            Task { @MainActor in
                self?.pdf = self?.pdfSession?.document
                self?.objectWillChange.send()
            }
        }
    }

    // MARK: - Editing

    func markRichEdited() {
        guard !richIsEdited else { return }
        richIsEdited = true
    }

    func markSaved(at url: URL) {
        self.url = url
        sourceURL = sourceURL ?? url
        persistedText = text
        richIsEdited = false
        textFormatIsEdited = false
        isUnsaved = false
        if kind == .plain {
            // Once the text has a real home, the file on disk defines the language.
            languageOverride = nil
            // A saved-as `.py` is Python whatever the picker last said, and a
            // name that means nothing leaves the hand-picked answer standing.
            if FileLanguage.known(for: url) != nil { chosenLanguage = nil }
            importedFormat = .plainText
        } else if kind == .rich {
            // After a Save As, the document's format is whatever it was just
            // written as — not what it was originally opened from.
            importedFormat = DocumentImporter.format(for: url)
        }
        followFile()
        discardDraft()
        objectWillChange.send()
    }
}
