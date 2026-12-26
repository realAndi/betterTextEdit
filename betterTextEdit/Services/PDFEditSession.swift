import AppKit
import Foundation
import PDFKit

/// The state behind editing a PDF in place.
///
/// Every edit is applied for real: the operators are rewritten, the file is
/// rebuilt, and the `PDFDocument` on screen is replaced by one made from those
/// exact bytes. Nothing is previewed and reconciled later, so what the user is
/// looking at is always the file they would get if they saved — including the
/// parts that came out wrong.
///
/// The rebuilt file is opened before it is adopted. An edit that produces
/// something PDFKit won't reopen is thrown away with a message rather than
/// left on screen, because the alternative is a document that looks fine until
/// the moment it is saved.
@MainActor
final class PDFEditSession: ObservableObject {
    /// The document as it currently stands, edits included.
    @Published private(set) var document: PDFDocument

    /// The lines on the page in view, reassembled from its runs.
    @Published private(set) var lines: [PDFTextLine] = []
    /// Those lines gathered into paragraphs, which is what is actually edited.
    /// A line that joins no other is a paragraph of one, so nothing on the page
    /// is left unreachable by the grouping being cautious.
    @Published private(set) var blocks: [PDFTextBlock] = []
    @Published private(set) var pageIndex = 0
    @Published private(set) var hasChanges = false
    @Published private(set) var isBusy = false
    /// What a long job is doing, for a bar that has to say something while it
    /// runs. Nil whenever nothing is.
    @Published private(set) var progress: String?

    @Published var isEditing = false {
        didSet {
            guard isEditing != oldValue else { return }
            selection = nil
            if isEditing { loadPage(pageIndex) }
        }
    }

    /// The paragraph being retyped, if any.
    @Published var selection: PDFTextBlock?
    @Published var errorMessage: String?
    /// Something an operation has to say for itself that is not a failure.
    ///
    /// An edit that found nothing to do reports rather than apologises. A page
    /// whose every address is already a link is not a page where anything went
    /// wrong, and saying so through `errorMessage` would put "That edit
    /// couldn't be made" over a document that is exactly as it should be.
    @Published var notice: String?

    /// Why editing is unavailable, if it is.
    @Published private(set) var blockedReason: String?
    /// Whether the owner's password would make the difference.
    @Published private(set) var needsOwnerPassword = false

    private(set) var data: Data
    private(set) var password: String
    private(set) var file: PDFFile?
    private var model = PDFPageText()
    private var loadedPage = -1
    /// One step on either stack: the bytes as they were, and the version
    /// number that tells them apart from any other.
    private struct Version {
        let data: Data
        let password: String
        let id: Int
    }

    /// The form as it stands, and the version it was read from.
    private var formCache: (version: Int, fields: [PDFFormReader.Field])?

    /// Which pages a reader gets nothing out of, and the version that was read
    /// from.
    private var silentCache: (version: Int, pages: [Int])?

    private var pictureCache: (version: Int, page: Int, pictures: [PDFImagePlacer.Placement])?

    private var history: [Version] = []
    /// The versions stepped off, newest last. Undo and redo hand entries
    /// between the two stacks rather than copying them, so the pair together is
    /// held to the same limit the history alone is.
    private var redoStack: [Version] = []
    private static let historyLimit = 24
    /// Which version the bytes are on, which one is the one on disk, and how
    /// many have been handed out. `hasChanges` is the first two differing —
    /// the depth of the undo stack wouldn't do, since undoing back past a save
    /// and retyping lands at the same depth on different bytes.
    private var version = 0
    private var savedVersion = 0
    private var versionsIssued = 0

    var canEdit: Bool { blockedReason == nil }
    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // MARK: - Opening

    /// `password` is the one the document was opened with. The bytes stay
    /// protected by it, whatever is done to them, until it's taken off.
    init?(data: Data, document: PDFDocument, password: String = "") {
        self.data = data
        self.document = document
        self.password = password
        open()
    }

    /// Works out whether the document can be edited, and says why if not.
    private func open() {
        file = nil
        blockedReason = nil
        do {
            var file = try PDFFile(data: data, password: password)
            file.checkTable()

            if file.isEncrypted {
                blockedReason = "This PDF is protected in a way betterTextEdit can’t unlock, so it’s open read-only."
                return
            }
            if let security = file.security, !security.allowsEditing {
                blockedReason = "This PDF’s owner doesn’t allow changes. Its owner password unlocks it."
                needsOwnerPassword = true
                return
            }
            if let signature = file.signature {
                // A signed document is one whose bytes were promised, and an
                // incremental update breaks the promise as surely as a rewrite
                // does: Acrobat shows the appended revision as an alteration
                // and the signature as invalid. Reading, searching and copying
                // are PDFKit's and go on working; nothing that writes does.
                blockedReason = Self.reason(for: signature)
                return
            }
            if file.isRepaired {
                // A change appended to a table that's wrong is a good section on
                // a bad one. So the file is written out whole first, through
                // whatever it took to find everything, with a table that's
                // right — which is what Acrobat does, and says, too.
                let mended = try PDFDocumentRewriter.rewrite(file)
                guard let document = Self.document(mended, password: password), document.pageCount == self.document.pageCount,
                      let whole = try? PDFFile(data: mended, password: password), !whole.isRepaired
                else {
                    blockedReason = "This PDF is damaged. betterTextEdit can show it, but not well enough to edit."
                    return
                }
                file = whole
                data = mended
                self.document = document
                versionsIssued += 1
                version = versionsIssued
                hasChanges = true
                notice = "This PDF was damaged and has been repaired. Save it to keep the repaired version."
            }
            self.file = file
        } catch {
            blockedReason = (error as? LocalizedError)?.errorDescription
                ?? "This PDF’s structure couldn’t be read well enough to edit."
        }
    }

    /// Lifts the restrictions on a document, given its owner's password.
    func unlock(withOwnerPassword attempt: String) -> Bool {
        guard let unlocked = try? PDFFile(data: data, password: attempt), unlocked.security?.isOwner == true,
              let document = Self.document(data, password: attempt)
        else { return false }
        password = attempt
        needsOwnerPassword = false
        self.document = document
        open()
        return true
    }

    /// Bytes as PDFKit shows them, unlocked.
    private static func document(_ data: Data, password: String) -> PDFDocument? {
        guard let document = PDFDocument(data: data) else { return nil }
        if document.isLocked { document.unlock(withPassword: password) }
        return document
    }

    /// Why a signed document opens read-only, in the words the toolbar shows
    /// on one line and the properties sheet follows with a sentence of its own.
    private static func reason(for signature: PDFFile.Signature) -> String {
        switch signature {
        case .certified:
            "This PDF is certified. Editing it would invalidate the certifying signature, "
                + "so it’s open read-only."
        case .field, .flagged:
            "This PDF is digitally signed. Editing it would invalidate the signature, "
                + "so it’s open read-only."
        }
    }

    // MARK: - The page in view

    func showPage(_ index: Int) {
        guard index != pageIndex else { return }
        pageIndex = index
        selection = nil
        if isEditing { loadPage(index) }
    }

    private func loadPage(_ index: Int) {
        guard let file, let page = file.pageReference(at: index) else {
            lines = []
            blocks = []
            return
        }
        guard index != loadedPage || lines.isEmpty else { return }

        model = PDFTextReader.read(page: page, in: file)
        loadedPage = index
        lines = PDFTextLines.group(model.runs.filter(\.isVisible)).filter(\.isEditable)
        blocks = PDFTextBlocks.group(lines)
    }

    /// The paragraph under a point in page space, if the user clicked on one.
    ///
    /// The smallest box wins. Overlapping blocks happen — a heading sitting
    /// over a background label, a figure caption inside a chart — and the
    /// tighter box is always the more specific thing to have meant.
    func block(at point: CGPoint) -> PDFTextBlock? {
        blocks
            .filter { $0.bounds.insetBy(dx: -1, dy: -1).contains(point) }
            .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    /// The size most of the page's text is set at, for text being added to it
    /// to match.
    ///
    /// The commonest size across the lines rather than the average: a page of
    /// ten-point body under one twenty-four-point heading is a ten-point page,
    /// and an average would set new text at a size nothing on it uses. Nil for
    /// a page with nothing to go on, which the caller has to have its own
    /// answer for.
    var prevailingTextSize: CGFloat? {
        var counts: [CGFloat: Int] = [:]
        for block in blocks {
            // Half a point is as fine a distinction as anyone sets body text
            // by, and rounding is what stops one paragraph at 9.97 counting
            // against another at 10.
            let size = (block.renderedSize * 2).rounded() / 2
            guard size >= 4, size <= 48 else { continue }
            counts[size, default: 0] += block.lines.count
        }
        // Ties go to the smaller size, so the answer is the same twice running
        // over a dictionary that comes back in no order at all.
        return counts.max { left, right in
            left.value != right.value ? left.value < right.value : left.key > right.key
        }?.key
    }

    /// The same, for a page whose text nobody has asked to edit.
    ///
    /// Filling in a form works whether or not the text is being edited — the
    /// forms it is for are mostly ones this engine would refuse to retype a
    /// word of — so the page is read here rather than left to whether the
    /// reader happened to turn Edit Text on. Without it the first mark on a
    /// document would be placed against no text at all and the second against
    /// the page an edit had since loaded, and the two would come out different
    /// sizes.
    ///
    /// The read is the one `loadPage` does and is cached the same way, so it
    /// costs nothing after the first mark on a page.
    func prevailingTextSize(onPage index: Int) -> CGFloat? {
        loadPage(index)
        return prevailingTextSize
    }

    // MARK: - Fonts

    /// The document's other fonts that could set this text, so a change of
    /// face can be made out of what the file already carries instead of
    /// embedding a whole installed font for it.
    ///
    /// Only the resources this paragraph's own operators can name: the
    /// container it is drawn in, which for a form without its own
    /// `/Resources` is the page's. The paragraph's own font is not among them
    /// — that one is the toggle beside the picker, and two controls for one
    /// font is one too many.
    ///
    /// Answered against the text as it stands rather than once per paragraph,
    /// because coverage is a property of the characters: a font that has
    /// everything for "Invoice" may have nothing for the `#` typed after it.
    /// A font offered here can be overtaken by the next keystroke, so the
    /// answer is not kept: what a pick holds on to is the resource key, and
    /// this is asked again with the text as it stands by then.
    func reusableFonts(for text: String, in block: PDFTextBlock) -> [PDFFontInfo] {
        var byName: [String: PDFFontInfo] = [:]
        for font in (model.fonts[block.container] ?? [:]).values {
            guard font.displayName != block.font.displayName, canSet(text, in: font) else { continue }
            // `/Font` is a dictionary, so two keys onto one face arrive in no
            // order at all. Lowest key wins, so the list is at least the same
            // list twice running.
            if let already = byName[font.displayName], already.resourceName <= font.resourceName { continue }
            byName[font.displayName] = font
        }
        return byName.values.sorted { $0.displayName < $1.displayName }
    }

    /// Whether a font the file already carries has a glyph for every character
    /// of this text.
    private func canSet(_ text: String, in font: PDFFontInfo) -> Bool {
        guard let setter = PDFTextSetter(font: nil, original: font) else { return false }
        // Line breaks are not set in any font; they decide where a line ends.
        return setter.canSet(text.replacingOccurrences(of: "\n", with: ""))
    }

    /// What to offer in the picker when a paragraph is selected.
    func suggestedFont(for block: PDFTextBlock) -> PDFFontEmbedder.Choice? {
        PDFFontEmbedder.closestMatch(to: block.font, among: PDFFontEmbedder.availableFonts())
    }

    // MARK: - Editing

    /// Rewrites a paragraph: rewrapped to its own column, placed line by line,
    /// and written into the file before it goes back on screen.
    ///
    /// The text says what each character of it is set like, and what has been
    /// asked to change about that. Whatever hasn't been is left as the page has
    /// it, a character at a time: a bold word in a retyped sentence is still
    /// bold, and a word nobody touched is still drawn by the operator that
    /// always drew it.
    ///
    /// `frame` says where the paragraph is to sit and how wide its column is,
    /// for a drag that moved it, a handle that resized it, or a bar that
    /// re-aligned it. Nil leaves it exactly where it was found. Moving and
    /// retyping are one commit rather than two, because they are one edit: a
    /// paragraph dragged with a word half typed into it must not be written
    /// twice, once for each half.
    func commit(_ text: PDFStyledText, frame: PDFTextFrame? = nil, to block: PDFTextBlock) {
        isBusy = true
        defer { isBusy = false }

        do {
            // A paragraph of one line was never wrapped to a column, so a
            // longer sentence typed into it has nothing to break against and
            // would be set as one line running off the page — and an alignment
            // has no edges to be set against. The column the page says it was
            // always in stands in for the one it never stated, and from here it
            // is a frame like any other. The field on the page asks the same
            // question, so what is typed breaks where this writes it.
            let wanted = self.frame(for: block, typing: text, dragged: frame)

            // Nil means the paragraph came back the way it went in — including
            // the case where it was retyped into exactly the same words, and
            // the case where a drag put it back within a hundredth of a point
            // of where it started. There is nothing to write, and writing
            // anyway would append a revision to the file for no reason.
            guard let change = try PDFReflow.change(
                for: block, styled: text, frame: wanted, fallback: PDFFontFallback(for: block, in: model)
            ) else {
                selection = nil
                return
            }
            // A paragraph with another line in it needs somewhere to put it.
            if case let .rewrite(plan) = change, let file, let page = file.pageReference(at: pageIndex),
               let flow = flow(after: plan.setter) {
                var edit = PDFTextRewriter.PageEdit(page: page, model: model, rewrites: [plan] + (try flow.plans()))
                edit.flow = flow
                adopt(try PDFTextRewriter.apply([edit], file: file).data)
                return
            }
            try apply(change)
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// The frame a paragraph is going into, which is not always the one it
    /// arrived with: a line of one that has outgrown itself, or that has been
    /// asked for an alignment, gains the column the page says it was always in.
    ///
    /// Asked by the field the text is being typed into as well as by the commit
    /// that writes it, so what is on screen breaks where the file will break it.
    func frame(
        for block: PDFTextBlock, typing text: PDFStyledText, dragged: PDFTextFrame? = nil
    ) -> PDFTextFrame? {
        PDFReflow.frame(
            for: block, styled: text, dragged: dragged, among: blocks, on: model.cropBox,
            fallback: PDFFontFallback(for: block, in: model)
        )
    }

    /// The paragraph laid out as it stands, exactly as a commit would write it:
    /// where each line breaks and goes, and which of the characters typed have
    /// to be set in another face. Nil while something typed can't be set at all.
    func layout(of text: PDFStyledText, in block: PDFTextBlock, frame: PDFTextFrame?) -> PDFParagraphSetter? {
        try? PDFParagraphSetter(text, in: block, frame: frame, fallback: PDFFontFallback(for: block, in: model))
    }

    /// What has to move up or down for a paragraph laid out like this, if there
    /// is anything and it can.
    func flow(after layout: PDFParagraphSetter) -> PDFPageFlow? {
        PDFPageFlow(for: layout, among: blocks, in: model, fixed: fixedAreas)
    }

    /// The form fields and notes on the page in view, which are the reader's
    /// and not the page's, and aren't moved with it.
    private var fixedAreas: [CGRect] {
        guard let page = document.page(at: pageIndex) else { return [] }
        let follows: Set<String> = ["Link", "Highlight", "Underline", "StrikeOut", "Squiggly", "Popup"]
        return page.annotations.filter { !follows.contains($0.type ?? "") }.map(\.bounds)
    }

    /// The page in view without one of its paragraphs, for showing what is
    /// behind it while it is being typed into. Never adopted, and never saved.
    func page(without block: PDFTextBlock) -> PDFDocument? {
        guard let file, let page = file.pageReference(at: pageIndex),
              let data = try? PDFTextRewriter.apply(removing: block.allRuns, page: page, model: model, file: file).data
        else { return nil }
        return Self.document(data, password: password)
    }

    /// The lines and tints drawn for some of a paragraph's words.
    func marks(on block: PDFTextBlock) -> [(characters: Range<Int>, height: CGFloat, mark: PDFPageMark)] {
        guard let setter = try? PDFParagraphSetter(PDFStyledText(block), in: block) else { return [] }
        return model.marks.filter { $0.container == block.container }.compactMap { mark in
            setter.marked(mark.bounds).map { ($0.characters, $0.height, mark) }
        }
    }

    /// Puts text on the page that the document does not have.
    ///
    /// The frame is a box drawn over the page rather than one read off a
    /// paragraph, so there is nothing to rewrite and nothing to inherit: the
    /// face, the size and the colour are the ones handed in, and the lines are
    /// appended as a stream of the page's own. Everything after that is the
    /// path a retyped paragraph takes — the same batched write, the same reopen
    /// before anything is adopted, the same one step on the undo stack.
    ///
    /// `reusing` names one of the file's own fonts, for the caller that has one
    /// worth reusing; `font` is an installed face to embed. At most one of them
    /// is ever given, exactly as for a rewrite.
    ///
    /// `page` is the page the box was drawn on, which is not always the page in
    /// view by the time the typing is finished: a box holds the caret while the
    /// document is scrolled, and the frame is stated in the coordinates of the
    /// page it was drawn on. Nil means the page in view, for a caller with no
    /// box behind it.
    func insert(
        _ text: String,
        font: PDFFontEmbedder.Choice?,
        reusing: PDFFontInfo? = nil,
        size: CGFloat,
        color: PDFColor,
        in frame: PDFTextFrame,
        on page: Int? = nil
    ) {
        isBusy = true
        defer { isBusy = false }

        do {
            // Nil means there is nothing anyone would see — a box closed with
            // nothing typed into it, or with nothing but spaces. There is no
            // revision to write for that.
            guard let insertion = try PDFReflow.insertion(
                text: text, frame: frame, size: size, color: color,
                font: font, reusing: reusing
            ) else {
                selection = nil
                return
            }
            try apply(.promote(insertion), on: page)
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// Takes a paragraph off the page.
    ///
    /// Deliberately not "retype it to nothing", which arrives at the same page
    /// by way of a font: everything else the user can do to a paragraph has to
    /// be spelled in one, and a subsetted font that states no mapping back from
    /// its own codes cannot spell anything. Blanking asks nothing of it.
    func delete(_ block: PDFTextBlock) {
        isBusy = true
        defer { isBusy = false }

        do {
            guard let change = PDFReflow.deletion(of: block) else {
                selection = nil
                return
            }
            try apply(change)
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - Replacing

    /// Replaces the one occurrence the bar has highlighted, named by where it
    /// sits on the page rather than by which number it is.
    ///
    /// `box` is that highlight's own rectangle, in the page's coordinates. The
    /// matches in the bar are PDFKit's, found in a document it read in order to
    /// show; nothing the engine writes may be positioned by them, so the phrase
    /// is looked for again in the engine's own model of that page and the hit
    /// nearest the highlight is the one rewritten.
    @discardableResult
    func replace(
        _ query: String,
        with replacement: String,
        matchingCase: Bool,
        near box: CGRect,
        onPage index: Int
    ) -> PDFReplace.Outcome {
        write { file in
            try PDFReplace.one(
                of: query, with: replacement, matchingCase: matchingCase,
                near: box, onPage: index, in: file
            )
        }
    }

    /// Replaces every occurrence the engine trusts, across the whole document.
    ///
    /// One write and so one step on the undo stack, however many paragraphs and
    /// however many pages it touched. What it could not touch is in the outcome
    /// rather than left out of it: a replace-all that reported only its
    /// successes would be a replace-all nobody could check.
    @discardableResult
    func replaceAll(
        _ query: String,
        with replacement: String,
        matchingCase: Bool
    ) -> PDFReplace.Outcome {
        write { file in
            try PDFReplace.all(
                of: query, with: replacement, matchingCase: matchingCase, in: file
            )
        }
    }

    /// Runs one round of replacing and adopts whatever it produced.
    ///
    /// An outcome with no bytes in it is not a failure: it is a round that found
    /// nothing it could rewrite, and it still carries the counts the bar has to
    /// report.
    private func write(_ round: (PDFFile) throws -> PDFReplace.Outcome) -> PDFReplace.Outcome {
        guard let file else { return PDFReplace.Outcome() }

        isBusy = true
        defer { isBusy = false }

        do {
            let outcome = try round(file)
            if let data = outcome.data { adopt(data) }
            return outcome
        } catch {
            errorMessage = message(for: error)
            return PDFReplace.Outcome()
        }
    }

    /// Writes a change into the file, whichever kind it turned out to be, and
    /// puts what came back on screen.
    ///
    /// `index` is the page it is written to, for the edit that names one of its
    /// own. Everything read off a paragraph belongs to the page in view, which
    /// is what nil means.
    private func apply(_ change: PDFTextChange, on index: Int? = nil) throws {
        guard let file, let page = file.pageReference(at: index ?? pageIndex) else { return }

        let result: PDFTextRewriter.Result = switch change {
        case let .rewrite(plan):
            // The ordinary case: the operators that drew it are replaced
            // where they stand.
            try PDFTextRewriter.apply(plan, page: page, model: model, file: file)

        case let .promote(insertion):
            // Text the page draws itself. Either words the document never had,
            // which have no operator to be spliced into, or a paragraph that
            // has grown past the edge of the form it was drawn through — and a
            // form clips what is drawn through it, so left where it is that
            // text would be in the file, spelled correctly, and never drawn.
            try PDFTextRewriter.apply(insertion, page: page, model: model, file: file)

        case let .delete(runs):
            // Every run of it blanked, in the same batched write, adopted only
            // if the file it produces opens again.
            try PDFTextRewriter.apply(removing: runs, page: page, model: model, file: file)
        }
        adopt(result.data)
    }

    // MARK: - Pictures

    /// Puts a picture on a page.
    ///
    /// Where it lands is settled here rather than asked for — scaled to fit the
    /// middle of the page — because there is nothing yet that would move it
    /// afterwards. Dragging one somewhere else, or pulling it to another size,
    /// is the same work as dragging a paragraph and is not part of this.
    ///
    /// The path is the one every other edit takes: one incremental update,
    /// opened again before it is adopted, one step on the undo stack, and a
    /// document with something to save. A picture moves no page, so the count
    /// `adopt` insists on holds by construction.
    func addImage(_ url: URL, at index: Int) {
        guard let file, let page = file.pageReference(at: index) else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            // Read here rather than by the caller, so that a file that has gone
            // since it was picked is reported the way a picture that can't be
            // embedded is, instead of arriving as no picture at all.
            adopt(try PDFImageWriter.add(Data(contentsOf: url), toPage: page, in: file))
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// Puts a picture on a page in a rectangle somebody chose.
    ///
    /// The same write as above with the placement taken out of its hands, for
    /// the picture that is being put somewhere in particular rather than added
    /// to the page — a signature on the line that asks for one. It is still not
    /// movable afterwards: taking one back is undoing it.
    func addImage(_ image: Data, in rect: CGRect, on index: Int) {
        guard let file, let page = file.pageReference(at: index) else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try PDFImageWriter.add(image, at: rect, toPage: page, in: file))
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - Marking up

    /// Highlights, underlines or strikes out whatever a selection covers.
    ///
    /// The selection is PDFKit's, because it is PDFKit that knows where the
    /// words are on screen; what comes back from it is a box per line per page,
    /// which is exactly what a text markup states. A selection running across a
    /// page break is written to both pages in one revision — one step to undo,
    /// rather than one per page.
    ///
    /// PDFKit will paint a highlight over a selection on its own, and what it
    /// paints belongs to the document object rather than to the file: it is
    /// gone the moment the bytes are saved. Nothing here draws anything. The
    /// annotation goes into the file, the file is reopened, and the reopened
    /// document draws its own annotations — so what is on screen is what was
    /// written, the same as for every other edit.
    func annotate(
        _ selection: PDFSelection,
        as kind: PDFAnnotationWriter.Kind,
        color: PDFColor = PDFAnnotationWriter.highlightYellow
    ) {
        let quads = boxes(of: selection)
        guard !quads.isEmpty else { return }
        commitAnnotations(quads.mapValues { [.markup(kind, over: $0, color: color)] })
    }

    /// Puts a sticky note on a page, hanging from the point it was placed at.
    func addNote(
        _ text: String,
        at point: CGPoint,
        on index: Int,
        color: PDFColor = PDFAnnotationWriter.noteYellow
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A note with nothing in it is an icon on the page saying nothing, and
        // a revision appended to the file for it.
        guard !trimmed.isEmpty else { return }
        commitAnnotations([index: [.note(at: point, saying: trimmed, by: PDFComments.author, color: color)]])
    }

    /// Draws freehand on a page, one run of points per stroke of the pen.
    ///
    /// Nothing on screen draws one yet. The engine writes ink and shapes as
    /// completely as it writes a highlight — appearance stream included — and
    /// what is missing is the gesture, which is a drag tool of its own rather
    /// than a line on the end of this one.
    func addInk(
        _ strokes: [[CGPoint]], on index: Int, color: PDFColor = .black, width: CGFloat = 1.5
    ) {
        commitAnnotations([index: [.ink(strokes, color: color, width: width)]])
    }

    /// Draws a rectangle or an ellipse in a box on a page.
    func addShape(
        _ kind: PDFAnnotationWriter.Kind,
        in box: CGRect,
        on index: Int,
        color: PDFColor = .black,
        width: CGFloat = 1.5
    ) {
        commitAnnotations([index: [.shape(kind, in: box, color: color, width: width)]])
    }

    /// The boxes a selection covers, by the page they are on.
    ///
    /// One box per line rather than one for the whole selection: a paragraph
    /// selected from the middle of its first line to the middle of its last is
    /// not a rectangle, and highlighting the rectangle around it would mark up
    /// words nobody selected.
    func boxes(of selection: PDFSelection) -> [Int: [CGRect]] {
        var quads: [Int: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                // A page answers to the document it was read from, which is
                // not always the one on screen: a paragraph committed on the
                // way to marking up replaces the document, and a selection
                // made before that still names the pages of the old one. The
                // index is the same in both, since nothing that commits ahead
                // of a mark moves a page.
                let index = page.document?.index(for: page) ?? document.index(for: page)
                guard index != NSNotFound else { continue }
                let bounds = line.bounds(for: page)
                guard bounds.width > 0, bounds.height > 0 else { continue }
                quads[index, default: []].append(bounds)
            }
        }
        return quads
    }

    /// Writes annotations into the file, whichever pages they land on.
    ///
    /// The path every other edit takes: one incremental update, opened again
    /// before it is adopted, one step on the undo stack, and a document with
    /// something to save. An annotation moves no page, so the count `adopt`
    /// insists on holds by construction.
    private func commitAnnotations(_ markups: [Int: [PDFAnnotationWriter.Markup]]) {
        guard let file, !markups.isEmpty else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try PDFAnnotationWriter.add(markups, in: file))
        } catch PDFIncrementalWriter.WriteError.nothingToWrite {
            // Every mark handed over turned out to have no geometry — a
            // selection that resolved to no boxes, a stroke of no points. There
            // is no revision to write, and nothing anybody needs telling.
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - The conversation

    /// Every comment in the document, gathered into the threads the file's own
    /// `/IRT` entries describe.
    ///
    /// Read out of the bytes on every ask rather than kept beside them, exactly
    /// as the document's properties are. A commit replaces the file, and a
    /// `PDFAnnotation` held over from the document it replaced names an object
    /// this one may no longer reach — so nothing here is remembered across one.
    var comments: [PDFComments.Thread] {
        guard let file else { return [] }
        return PDFComments.threads(in: file)
    }

    /// Answers a comment, in the conversation the file itself keeps.
    func reply(_ text: String, to comment: PDFComments.Comment, as author: String) {
        commitComment(comment) { parent, file in
            try PDFAnnotationWriter.reply(
                PDFAnnotationWriter.Reply(text, by: author),
                to: parent, onPage: comment.page, in: file
            )
        }
    }

    /// Says where a conversation stands, which the file records as a reply of
    /// its own — because that is what it is: somebody, at some moment, decided
    /// something, and the note they decided it about is unchanged.
    func setStatus(
        _ status: PDFAnnotationWriter.Status, on comment: PDFComments.Comment, as author: String
    ) {
        commitComment(comment) { parent, file in
            try PDFAnnotationWriter.reply(
                PDFAnnotationWriter.Reply("", by: author, status: status),
                to: parent, onPage: comment.page, in: file
            )
        }
    }

    /// Retypes what a comment says.
    func setComment(_ text: String, on comment: PDFComments.Comment) {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != comment.contents else { return }
        commitComment(comment) { annotation, file in
            try PDFAnnotationWriter.setContents(text, of: annotation, in: file)
        }
    }

    /// Takes a comment out of the document, and everything said back to it.
    ///
    /// Nothing is asked first. The undo stack is what makes that safe, and it
    /// is the same stack every other edit lands on — a dialog before a deletion
    /// that can be taken back with one keystroke is a dialog that trains people
    /// to dismiss dialogs.
    func deleteComment(_ comment: PDFComments.Comment) {
        commitComment(comment) { annotation, file in
            try PDFAnnotationWriter.delete([annotation], in: file)
        }
    }

    /// The path every change to a conversation takes, which is the path an
    /// annotation takes: one incremental update, opened again before it is
    /// adopted, one step on the undo stack, and a document with something to
    /// save. None of these moves a page, so the count `adopt` insists on holds
    /// by construction.
    private func commitComment(
        _ comment: PDFComments.Comment, _ rewrite: (PDFValue, PDFFile) throws -> Data
    ) {
        // An annotation written straight into a page's array is not an object,
        // so there is nothing for a reply to name or for a rewritten array to
        // leave out. The panel doesn't offer any of this for one.
        guard let file, let reference = comment.reference else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try rewrite(reference, file))
        } catch PDFIncrementalWriter.WriteError.nothingToWrite {
            // A reply with nothing in it, or a deletion of something already
            // gone. There is no revision to write and nothing anybody needs
            // telling.
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - Filling in a form

    /// Puts a mark on a page: a tick in a box, a cross, a dot, a rule to sign
    /// above, a ring around a choice.
    ///
    /// Deliberately not an annotation, though the shapes above are. A mark is
    /// an answer to a question the form asked, and everything that flattens,
    /// prints or re-exports a PDF is entitled to drop an annotation — so the
    /// operators go into a stream of the page's own instead, where they are
    /// part of what the page draws and survive whatever it survives.
    ///
    /// Nothing here needs the text to be readable, which is the point: the
    /// forms this is for are scans and exports with no fields in them, and
    /// most of them are pages this engine would refuse to retype a word of.
    ///
    /// The path every other edit takes: one incremental update, opened again
    /// before it is adopted, one step on the undo stack, and a document with
    /// something to save. A mark moves no page, so the count `adopt` insists on
    /// holds by construction.
    func addMark(
        _ mark: PDFMarkWriter.Mark,
        in rect: CGRect,
        on index: Int,
        color: PDFColor = PDFMarkWriter.ink
    ) {
        guard let file, let page = file.pageReference(at: index) else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try PDFMarkWriter.add(mark, in: rect, color: color, toPage: page, in: file))
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - The form the document carries

    /// Whether the document was designed to be filled in — an `/AcroForm` with
    /// fields under it, rather than a sheet of ruled lines.
    var hasForm: Bool {
        guard let file else { return false }
        return PDFFormReader.hasForm(file)
    }

    /// Every field of that form, in the order the file states them.
    ///
    /// Read out of the bytes rather than kept beside them, exactly as the
    /// comments and the document's properties are: a commit replaces the file,
    /// and a field read out of the one it replaced names objects this one may
    /// no longer reach.
    ///
    /// Held for as long as the bytes are, though, which the comments are not.
    /// This is asked on every pass of the view that draws the boxes — several
    /// times a keystroke — and a real form is a tree of a few thousand objects
    /// with a widget's page to work out for each of them. The version number is
    /// what the answer belongs to, and versions are never reused, so a step
    /// back onto earlier bytes cannot be answered from the cache of later ones.
    var formFields: [PDFFormReader.Field] {
        if let formCache, formCache.version == version { return formCache.fields }
        guard let file else { return [] }
        let fields = PDFFormReader.read(file)
        formCache = (version, fields)
        return fields
    }

    /// Writes a value into one of them.
    ///
    /// The path every other edit takes: one incremental update, opened again
    /// before it is adopted, one step on the undo stack, and a document with
    /// something to save. Filling a field in moves no page, so the count
    /// `adopt` insists on holds by construction.
    func setField(_ value: PDFFormWriter.Value, on field: PDFFormReader.Field) {
        guard let file else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try PDFFormWriter.set(value, on: field, in: file))
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - The pictures on a page

    /// The pictures on a page, kept for as long as the bytes they were read
    /// from. This is asked on every pass of the view that outlines them.
    func pictures(onPage index: Int) -> [PDFImagePlacer.Placement] {
        if let pictureCache, pictureCache.version == version, pictureCache.page == index { return pictureCache.pictures }
        guard let file, let page = file.pageReference(at: index) else { return [] }
        let pictures = PDFImagePlacer.placements(onPage: page, in: file)
        pictureCache = (version, index, pictures)
        return pictures
    }

    // MARK: - Stamping

    /// Whether any page carries a header, footer or watermark this application
    /// put there.
    ///
    /// Read out of the bytes on every ask rather than remembered, exactly as
    /// the document's properties are. Remembering would be wrong twice over: an
    /// undo can step back past the stamping, and a document opened with
    /// decorations already in it was never stamped by this session at all —
    /// which is the whole reason they are recorded in the file.
    var hasDecorations: Bool {
        guard let file else { return false }
        return PDFDecorationWriter.isDecorated(file)
    }

    /// Puts a header, footer and watermark on a range of pages, replacing
    /// whatever any of them already carried.
    ///
    /// One revision however many pages it covers, so stamping a hundred-page
    /// report is one step to undo and one embedding of the face it is set in.
    func decorate(_ decoration: PDFDecorationWriter.Decoration, on pages: [Int]) {
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFDecorationWriter.apply(decoration, to: pages, in: $0)
        }
    }

    /// Takes them off again — every page by default, since that is what the
    /// menu item asks for and a page carrying nothing of ours is left alone
    /// anyway.
    func removeDecorations(from pages: [Int]? = nil) {
        guard let file else { return }
        let indices = pages ?? Array(0 ..< file.pageCount)
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFDecorationWriter.remove(from: indices, in: $0)
        }
    }

    // MARK: - Making it permanent

    /// Whether there is anything of each kind to flatten, read out of the bytes
    /// on every ask: a flatten leaves a document with neither, and an undo
    /// brings both back.
    var hasAnnotationsToFlatten: Bool {
        guard let file else { return false }
        return PDFFlattener.has(.annotations, in: file)
    }

    var hasFieldsToFlatten: Bool {
        guard let file else { return false }
        return PDFFlattener.has(.fields, in: file)
    }

    /// Draws every annotation of the kinds named into the page it stands on and
    /// takes it off.
    ///
    /// One revision however many pages it covers, so a flattened document is
    /// one step to undo — and asking for both kinds at once is that one step
    /// rather than two. Nothing here moves a page, so the count `adopt` insists
    /// on holds by construction.
    func flatten(_ targets: PDFFlattener.Targets) {
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFFlattener.flatten(targets, in: $0)
        }
    }

    // MARK: - Making a scan searchable

    /// Which pages say nothing, and the version that was read from.
    ///
    /// Asked by a menu, on every pass it makes — so the answer is kept beside
    /// the version it belongs to, exactly as the form's fields are. Versions
    /// are never reused, so a step back onto earlier bytes cannot be answered
    /// from the cache of later ones.
    ///
    /// Answered by PDFKit rather than by the engine, and this is the one place
    /// that is the right way round. `PDFOCRWriter` reads each page's operators
    /// properly and is what actually decides which pages get a layer; doing
    /// that for a three-hundred-page document while a menu is opening is not
    /// something a menu can afford. What is wanted here is only whether the
    /// item is worth offering, and PDFKit answers it from text it has already
    /// laid out to draw the page.
    private var pagesWithoutText: [Int] {
        if let silentCache, silentCache.version == version { return silentCache.pages }
        let pages = (0 ..< document.pageCount).filter { index in
            guard let page = document.page(at: index) else { return false }
            return !(page.string ?? "").contains { !$0.isWhitespace }
        }
        silentCache = (version, pages)
        return pages
    }

    /// Whether there is a page here worth showing a recognizer.
    var canMakeSearchable: Bool { file != nil && !pagesWithoutText.isEmpty }

    /// Reads the words off every page that has none and writes them into the
    /// file as text nobody can see.
    ///
    /// The whole document is one revision, which is what makes recognizing a
    /// forty-page scan one step to undo — and it is why the recognition of
    /// every page finishes before a byte is written rather than each page being
    /// committed as it comes back.
    ///
    /// Asynchronous, alone among the edits here. Recognition is a system
    /// service that takes the better part of a second per page, so the reader
    /// is left able to scroll and told which page is being looked at — which
    /// holds only because both halves of a page's turn go off this actor.
    /// Drawing the page is the more expensive half.
    ///
    /// Which means the file can move under it. Everything read here — the
    /// document, the pages, the boxes — belongs to the version it started
    /// from, and a layer written against those pages would put words where the
    /// pages have since stopped being. So the version is checked before
    /// anything is adopted, and a run overtaken by another edit is dropped
    /// rather than applied to bytes it never saw.
    func makeSearchable() {
        guard let file, !isBusy else { return }
        let pages = pagesWithoutText
        guard !pages.isEmpty else { return }

        let started = version
        let document = document
        isBusy = true
        progress = "Recognizing page 1 of \(pages.count)"

        Task {
            var recognized: [Int: [PDFRecognizedLine]] = [:]
            for (done, index) in pages.enumerated() {
                progress = "Recognizing page \(done + 1) of \(pages.count)"
                guard let page = document.page(at: index),
                      let reference = file.pageReference(at: index)
                else { continue }
                let turned = PDFOCRWriter.seen(page: reference, in: file)
                recognized[index] = await PDFTextRecognizer.lines(in: page, seenAs: turned)
            }

            progress = nil
            isBusy = false
            guard version == started else { return }

            do {
                adopt(try PDFOCRWriter.apply(recognized, in: file))
            } catch PDFIncrementalWriter.WriteError.nothingToWrite {
                errorMessage = "No words could be read from the pages that have none."
            } catch {
                errorMessage = message(for: error)
            }
        }
    }

    // MARK: - Linking what the page already reads

    /// Writes a link over every web and email address on a page that is not
    /// already inside one.
    ///
    /// The page in view rather than the whole document. Finding the addresses
    /// means walking every operator of a page and grouping what it drew back
    /// into paragraphs, which is the same work opening a page for editing does
    /// — affordable once, and a menu item that did it three hundred times over
    /// would be one nobody could tell from a hang.
    ///
    /// One revision, so a page of a dozen addresses is one step to undo. A link
    /// adds and loses no page, so the count `adopt` insists on holds by
    /// construction.
    func createLinks(onPage index: Int) {
        guard let file else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            let outcome = try PDFLinkWriter.apply(toPages: [index], in: file)
            if let data = outcome.data { adopt(data) }
            // Nothing to add over a failure that has already spoken for itself.
            // A revision that would not reopen was not applied, and "Linked 7
            // addresses" beside that message would be a count of links the
            // document does not have.
            if errorMessage == nil { notice = report(of: outcome) }
        } catch {
            errorMessage = message(for: error)
        }
    }

    /// What a round of linking has to say. The two numbers are different
    /// answers: a page with nothing to link and a page whose addresses were all
    /// linked already both write nothing, and telling them apart is the whole
    /// of what the reader wants to know.
    private func report(of outcome: PDFLinkWriter.Outcome) -> String {
        if outcome.found == 0 { return "There’s no web or email address on this page." }
        if outcome.linked == 0 { return "Every address here is already linked." }
        return outcome.linked == 1 ? "Linked 1 address." : "Linked \(outcome.linked) addresses."
    }

    // MARK: - Pages

    /// Takes a page out of the document.
    ///
    /// The page that slides up into its place is the one to look at next, which
    /// is the index the deleted page had — and for the last page there is
    /// nothing above it, so `adopt`'s clamp leaves the one before instead.
    func deletePage(at index: Int) {
        commitPages(expecting: document.pageCount - 1, showing: reading(afterDeleting: index)) {
            try PDFPageOperations.delete(page: index, in: $0)
        }
    }

    /// Moves a page to another place in the order.
    ///
    /// `to` is an index into the document as it stands, so moving the first
    /// page of three to 2 leaves it last.
    func reorder(from: Int, to index: Int) {
        guard from != index else { return }
        commitPages(expecting: nil, showing: reading(afterMoving: from, to: index)) {
            try PDFPageOperations.move(page: from, to: index, in: $0)
        }
    }

    /// Turns a page a quarter at a time, anticlockwise for a negative angle.
    func rotatePage(at index: Int, by degrees: Int) {
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFPageOperations.rotate(page: index, by: degrees, in: $0)
        }
    }

    /// Crops a page to a rectangle in its own coordinates, setting the rest of
    /// the box family along with it where asked.
    ///
    /// A crop adds and loses no page, so `adopt` holds the result to the count
    /// it had — the same as every edit to what is drawn on one.
    func cropPage(
        at index: Int, to rect: CGRect, setting boxes: [PDFPageOperations.Box] = [.crop]
    ) {
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFPageOperations.crop(page: index, to: rect, setting: boxes, in: $0)
        }
    }

    /// The same crop on every page of the document, in one step to undo.
    func cropPages(to rect: CGRect, setting boxes: [PDFPageOperations.Box] = [.crop]) {
        commitPages(expecting: nil, showing: pageIndex) {
            try PDFPageOperations.cropAll(to: rect, setting: boxes, in: $0)
        }
    }

    /// The sheet a page is on and the window a reader shows of it, in the
    /// page's own coordinates.
    ///
    /// Read out of the bytes on every ask rather than kept beside them, exactly
    /// as the document's properties are: an edit replaces the file, and the
    /// answer belongs to whichever version is on screen. A file the engine
    /// can't read is answered by PDFKit, whose numbers are worth showing even
    /// where nothing can be written back into them.
    func boxes(ofPage index: Int) -> (media: CGRect, crop: CGRect)? {
        if let file, let page = file.pageReference(at: index) {
            return (file.mediaBox(forPage: page), file.cropBox(forPage: page))
        }
        guard let page = document.page(at: index) else { return nil }
        return (page.bounds(for: .mediaBox), page.bounds(for: .cropBox))
    }

    /// Puts a second copy of a page immediately after it.
    func duplicatePage(at index: Int) {
        commitPages(expecting: document.pageCount + 1, showing: reading(afterInserting: index + 1)) {
            try PDFPageOperations.duplicate(page: index, in: $0)
        }
    }

    /// Adds an empty page after an existing one.
    func insertBlankPage(after index: Int) {
        commitPages(expecting: document.pageCount + 1, showing: reading(afterInserting: index + 1)) {
            try PDFPageOperations.insertBlank(after: index, in: $0)
        }
    }

    /// Where the reader is left when the pages move under them.
    ///
    /// One rule for all of it: they go on looking at the page they were looking
    /// at, rather than at the index they were at. A page put in above them
    /// pushes it down one, a page taken from above them pulls it up one, and a
    /// page carried past them in either direction shifts everything between the
    /// two ends by one — this included. The page they are actually on is the
    /// exception to nothing: when it is the page that moved, they go with it,
    /// and when it is the page that was deleted, the index it leaves behind is
    /// the neighbour that slid up into it.
    private func reading(afterInserting index: Int) -> Int {
        index <= pageIndex ? pageIndex + 1 : pageIndex
    }

    private func reading(afterDeleting index: Int) -> Int {
        index < pageIndex ? pageIndex - 1 : pageIndex
    }

    private func reading(afterMoving from: Int, to index: Int) -> Int {
        if pageIndex == from { return index }
        if from < pageIndex, index >= pageIndex { return pageIndex - 1 }
        if from > pageIndex, index <= pageIndex { return pageIndex + 1 }
        return pageIndex
    }

    /// The path every change to the pages themselves takes, which is the path a
    /// retyped paragraph takes: one incremental update, reopened before it is
    /// adopted, one step on the undo stack, and a document with something to
    /// save. What is added is the count — a page tree is the one thing an edit
    /// can get wrong without the page it produces looking wrong.
    func commitPages(
        expecting pages: Int?, showing index: Int, _ rewrite: (PDFFile) throws -> Data
    ) {
        guard let file else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try rewrite(file), expecting: pages, showing: index)
        } catch PDFIncrementalWriter.WriteError.nothingToWrite {
            // The pages already read the way they were asked to: a crop drawn
            // over the crop the page has, a removal over pages carrying nothing
            // of ours. There is no revision to write, and an edit that changed
            // nothing is not a failed edit.
        } catch {
            errorMessage = message(for: error)
        }
    }

    func undo() {
        // Read before it is taken: a version that won't reopen has to be left
        // on the stack rather than dropped off it, or the step back is lost
        // and the button that offered it quietly stops offering anything.
        guard let previous = history.last,
              let document = Self.document(previous.data, password: previous.password),
              let file = try? PDFFile(data: previous.data, password: previous.password)
        else { return }
        history.removeLast()
        // Recorded only once the step back is certain, so a version that won't
        // reopen leaves no way forward to bytes nothing ever came back from.
        redoStack.append(Version(data: data, password: password, id: version))
        data = previous.data
        password = previous.password
        version = previous.id
        self.file = file
        self.document = document
        hasChanges = version != savedVersion
        selection = nil
        loadedPage = -1
        clampPageIndex()
        loadPage(pageIndex)
    }

    /// Steps forward onto a version undo stepped off, under the id it was
    /// issued. Version numbers are never reused, so landing back on the bytes
    /// that were written is landing on `savedVersion` — a document with nothing
    /// left to save, the same as if it had never been undone.
    func redo() {
        guard let next = redoStack.last,
              let document = Self.document(next.data, password: next.password),
              let file = try? PDFFile(data: next.data, password: next.password)
        else { return }
        redoStack.removeLast()
        history.append(Version(data: data, password: password, id: version))
        data = next.data
        password = next.password
        version = next.id
        self.file = file
        self.document = document
        hasChanges = version != savedVersion
        selection = nil
        loadedPage = -1
        clampPageIndex()
        loadPage(pageIndex)
    }

    /// Takes on a rewritten file, but only once it has been opened again with
    /// the pages it was meant to come back with.
    ///
    /// `expecting` is the count the rewrite set out to produce. Nil means
    /// unchanged, which is every edit made to what is drawn on a page: the
    /// operators are rewritten where they stand, so a file that reopens a page
    /// short has lost one to the rewrite whatever else it says about itself.
    /// An edit to the pages themselves states the number it means to arrive at
    /// instead, and is held to it just as strictly — a delete that took two
    /// pages is as wrong as a rewrite that took one.
    ///
    /// `showing` is where the reader is to be left. An edit that moved the
    /// pages under them has moved the one they were looking at with it, and the
    /// index it now sits at is something only the edit knows. Nil leaves them
    /// on the index they were on, which is every edit to what is drawn.
    ///
    /// `password` is a new one to open it with, for the edits that change it.
    func adopt(_ rewritten: Data, expecting pages: Int? = nil, showing index: Int? = nil, password: String? = nil) {
        let password = password ?? self.password
        let expected = pages ?? document.pageCount
        guard let document = Self.document(rewritten, password: password), !document.isLocked,
              let file = try? PDFFile(data: rewritten, password: password), !file.isEncrypted
        else {
            errorMessage = "That edit produced a file that couldn’t be reopened, so it wasn’t applied."
            return
        }
        guard document.pageCount == expected else {
            errorMessage = "That edit produced a file of \(document.pageCount) "
                + "\(document.pageCount == 1 ? "page" : "pages") rather than \(expected), so it wasn’t applied."
            return
        }

        history.append(Version(data: data, password: self.password, id: version))
        if history.count > Self.historyLimit { history.removeFirst() }
        // An edit made after undoing forks the file: what was ahead describes
        // bytes these no longer lead to, and stepping onto them would be a jump
        // sideways rather than a redo.
        redoStack.removeAll()

        versionsIssued += 1
        version = versionsIssued
        data = rewritten
        self.password = password
        self.file = file
        self.document = document
        hasChanges = true
        selection = nil
        loadedPage = -1
        if let index { pageIndex = max(index, 0) }
        clampPageIndex()
        loadPage(pageIndex)
    }

    /// Puts the page in view back inside the document.
    ///
    /// A version can carry fewer pages than the one it replaces — the page
    /// being read was deleted, or a step back landed before the one that added
    /// it — and nothing may be read off the file while the index names a page
    /// that is no longer in it. A document of no pages is answered with zero,
    /// which reads as the empty page it is rather than as -1.
    private func clampPageIndex() {
        guard pageIndex >= document.pageCount else { return }
        pageIndex = max(document.pageCount - 1, 0)
    }

    func report(_ error: Error) {
        errorMessage = message(for: error)
    }

    /// For work done elsewhere that takes long enough to need saying so.
    func begin(_ doing: String) {
        isBusy = true
        progress = doing
    }

    func finish() {
        isBusy = false
        progress = nil
    }

    private func message(for error: Error) -> String {
        guard let described = error as? LocalizedError, let text = described.errorDescription else {
            return error.localizedDescription
        }
        guard let suggestion = described.recoverySuggestion else { return text }
        return "\(text) \(suggestion)"
    }

    // MARK: - Document properties

    /// What the file says about itself.
    ///
    /// Read out of the bytes on every ask rather than kept beside them: an edit
    /// replaces the file, and the answer belongs to whichever version is on
    /// screen.
    ///
    /// A file the engine can't read is answered by PDFKit instead. Its strings
    /// are worth showing even where they can't be written back — an encrypted
    /// document's are ciphertext to everything here, and PDFKit has already
    /// decrypted them to open it.
    var metadata: PDFMetadata {
        guard let file else { return PDFMetadata(attributes: document.documentAttributes) }
        return PDFMetadata(file: file)
    }

    /// Writes the document's properties into its `/Info`.
    ///
    /// The path a retyped paragraph takes, because it is the same kind of
    /// change to the same file: one incremental update, opened again before it
    /// is adopted, one step on the undo stack, and a document that now has
    /// something to save. Metadata moves no page, so the page count `adopt`
    /// insists on holds by construction.
    func commitMetadata(_ metadata: PDFMetadata) {
        guard let file, metadata != self.metadata else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try metadata.write(into: file))
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - Where the bytes have gone

    /// What the document as it stands is made of.
    ///
    /// Read out of the bytes on every ask rather than kept beside them, as the
    /// properties are: an edit replaces the file, and an audit belongs to
    /// whichever version is on screen.
    ///
    /// Read from a file of its own rather than from the one held for editing,
    /// because the two are not the same set of documents. Nothing here writes
    /// anything, so a PDF this engine refuses to edit — a damaged table, a
    /// password — is one it can still weigh, and those are the files somebody
    /// is most likely to be asking about. An encrypted one answers correctly
    /// without the key: what a stream holds is ciphered, and how long it is is
    /// not.
    func spaceAudit() -> PDFSpaceAudit.Report? {
        guard let file = file ?? (try? PDFFile(data: data, password: password)) else { return nil }
        return PDFSpaceAudit.audit(file)
    }

    /// Writes the document out whole, dropping everything nothing can reach.
    ///
    /// The one operation here that does not append. Every other edit is an
    /// incremental update over the bytes already there, so the file only ever
    /// grows; this replaces it with a file built from its own object graph, and
    /// what an audit calls reclaimable is exactly what does not come across.
    ///
    /// An edit like any other from this side of it: opened again before it is
    /// adopted, one step on the undo stack, and a document with something to
    /// save. The page count is stated rather than left to the default, because
    /// this is the one edit that rewrites every object in the file — "it moves
    /// no page" is not something it gets to claim by construction, and `adopt`
    /// is the only thing that would notice if it had.
    /// Whether there is a document here a rewrite could be held to.
    ///
    /// Not every file an audit can weigh: `spaceAudit()` answers for a document
    /// this parser declines to open, and rewriting one of those means writing
    /// out an object graph that was never read.
    var canCompact: Bool { file != nil }

    func compact() {
        guard let file else { return }

        isBusy = true
        defer { isBusy = false }

        do {
            adopt(try PDFDocumentRewriter.rewrite(file), expecting: document.pageCount)
        } catch {
            errorMessage = message(for: error)
        }
    }

    // MARK: - Saving

    func write(to url: URL) throws {
        try SafeFileWriter.write(data, to: url)
        // The undo stack survives the save. Saving is not a decision to give up
        // being able to take an edit back — no other editor treats it as one.
        savedVersion = version
        hasChanges = false
    }
}
