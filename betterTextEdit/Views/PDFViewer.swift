import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Shows a PDF as a PDF — and, on request, lets its text be retyped in place.
///
/// Anything that flattens a PDF to text throws away the part that took the
/// effort: the typography, the spacing, the colour, the figures. PDFKit renders
/// the pages exactly as they were authored, with selection, search, and zoom
/// included, and editing happens *through* that rendering rather than beside
/// it. Turn on Edit Text and every line the file will let you change is
/// outlined; click one and the caret lands on the line itself, so you type
/// where the words are rather than in a panel somewhere else. Drag a paragraph
/// and it goes somewhere else on the page; pull the handles at its sides and it
/// rewraps to the column you leave them in. Every committed change goes back
/// into the real file before it reappears on screen.
///
/// Zoom works the way it does for images: 0 means "fit the window" and re-fits
/// as the window resizes, and any other value is a fixed multiple of the page's
/// own size that stays put. The bar underneath is the same one, so the two
/// viewers behave identically.
///
/// The rest of the chrome is what any reader is expected to have: ⌘F opens a
/// find bar over the page, the bar underneath says which page of how many and
/// goes to any of them, and a sidebar shows the pages as thumbnails, the
/// document's own bookmarks, or every comment in it. The thumbnails are where the document is
/// organised — pages are dragged into another order there, turned, duplicated,
/// added and deleted, with the same in a Page menu for the page in view — and
/// every one of those is a change to the file like any other, undone and saved
/// like one.
struct PDFViewer: View {
    @ObservedObject var session: PDFEditSession
    @Binding var zoom: Double

    /// The paragraph being retyped, shared by the editor on the page and the
    /// format bar in the strip underneath.
    @StateObject private var edit = PDFInlineEditState()

    /// Find, the page field, and the sidebars, all of which drive the one
    /// `PDFView` the canvas builds.
    @StateObject private var chrome = PDFChromeState()

    /// What PDFKit is actually showing, which is not always what `zoom` says:
    /// under "fit" the scale moves on its own as the window resizes, and a
    /// pinch changes it without going through us.
    @State private var scale: Double = 1

    /// The page number as typed, which is only the page being shown once Return
    /// has made it so. A field bound straight to the page would go to page 1 on
    /// the way to typing 12.
    @State private var pageField = ""

    /// Whether the properties popover is open. Nothing outside this bar opens
    /// it, so it stays here rather than going into the chrome the page shares.
    @State private var isShowingProperties = false

    /// Whether the sheet that states the boxes as numbers is open. Opened from
    /// the page's own menu, and nowhere else.
    @State private var isShowingBoxes = false

    /// Whether the sheet that says where the file's bytes went is open. Opened
    /// from the properties popover, because it is a fact about the document
    /// rather than an edit to it — and it stays available on the documents the
    /// Page menu is unavailable for, which are the ones somebody is most likely
    /// to be asking about.
    @State private var isShowingSpace = false

    private static let limits = 0.05 ... 20.0
    private static let step = 1.25

    /// The strip under the page, whether it is holding the hint or the format
    /// bar. One height for both, so picking a line doesn't resize the page and
    /// slide the text out from under the pointer.
    private static let stripHeight: CGFloat = 36

    /// A thumbnail and a margin either side of it.
    private static let thumbnailsWidth: CGFloat = 132
    /// Bookmark titles are prose, and a narrower column truncates every one of
    /// them to the same first two words.
    private static let bookmarksWidth: CGFloat = 220
    /// A comment is a sentence with a reply field under it, so it needs the
    /// room a bookmark title does and a little more.
    private static let commentsWidth: CGFloat = 264

    var body: some View {
        messages(sheets(documentModes(pageTools(following(layout)))))
    }

    /// The bars around the page, and the page.
    private var layout: some View {
        VStack(spacing: 0) {
            if chrome.isFinding {
                PDFFindBar(chrome: chrome, session: session)
                Divider()
            }

            HStack(spacing: 0) {
                if showsSidebar {
                    sidebar
                        .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                }

                PDFCanvas(session: session, edit: edit, chrome: chrome, zoom: $zoom, scale: $scale)
            }

            // One strip under the page, and while a crop is being drawn it
            // belongs to the crop: the paragraphs are not outlined then, and a
            // hint about clicking them would be a hint about nothing.
            if chrome.isCropping {
                Divider()
                PDFCropBar(session: session, chrome: chrome)
                    .frame(height: Self.stripHeight)
            } else if let tool = chrome.tool {
                Divider()
                Group {
                    if tool == .redact {
                        PDFRedactBar(session: session, chrome: chrome)
                    } else {
                        PDFDrawBar(chrome: chrome)
                    }
                }
                .frame(height: Self.stripHeight)
            } else if session.isEditing, chrome.selectedPicture != nil {
                Divider()
                PDFPictureBar(session: session, chrome: chrome)
                    .frame(height: Self.stripHeight)
            } else if chrome.isFillingForm {
                Divider()
                PDFFormBar(session: session, chrome: chrome)
                    .frame(height: Self.stripHeight)
            } else if session.isEditing || chrome.isFilling {
                Divider()
                Group {
                    if isFormatting {
                        // A box open for typing wins over the mode it was
                        // armed from: what is on screen has to be the bar that
                        // sets what is being typed.
                        PDFFormatBar(state: edit, session: session)
                    } else if chrome.isFilling {
                        PDFFillBar(session: session, chrome: chrome, state: edit)
                    } else {
                        hint
                    }
                }
                .frame(height: Self.stripHeight)
                .animation(.easeOut(duration: 0.12), value: isFormatting)
            }

            Divider()
            controls
        }
    }

    /// Keeps the controls in step with the page and the document.
    private func following(_ content: some View) -> some View {
        content
        .onChange(of: session.pageIndex, initial: true) { _, index in
            pageField = String(index + 1)
        }
        .onChange(of: session.isEditing) { _, editing in
            // The tool belongs to Edit Text. Leaving that mode puts it away,
            // rather than leaving it armed for whenever the mode comes back.
            if !editing { chrome.isAddingText = false }
            chrome.selectedPicture = nil
            if editing { chrome.tool = nil }
        }
        .onChange(of: session.pageIndex) { _, _ in chrome.selectedPicture = nil }
        .onChange(of: session.selection?.id) { _, id in if id != nil { chrome.selectedPicture = nil } }
        .onChange(of: chrome.selectedPicture) { _, picked in
            guard picked != nil else { return }
            chrome.commitOpenEdit()
            session.selection = nil
        }
        // A tool that takes every drag leaves no room for anything else that
        // wants one.
        .onChange(of: chrome.tool) { _, tool in
            guard tool != nil else { return }
            chrome.commitOpenEdit()
            session.isEditing = false
            chrome.isPlacingNote = false
            chrome.isCropping = false
            chrome.isFilling = false
            chrome.isFillingForm = false
        }
    }

    /// Picking up one tool puts the others down: they all want the same click.
    private func pageTools(_ content: some View) -> some View {
        content
        // The three tools wait for the same click on the same page, so arming
        // any of them has to put the others away.
        .onChange(of: chrome.isAddingText) { _, adding in
            if adding {
                chrome.isPlacingNote = false
                chrome.isCropping = false
                chrome.isFillingForm = false
            }
        }
        .onChange(of: chrome.isPlacingNote) { _, placing in
            if placing {
                chrome.tool = nil
                chrome.isAddingText = false
                chrome.isCropping = false
                chrome.isFilling = false
                chrome.isFillingForm = false
            }
        }
        // A mode rather than one of the three tools, so it is the only one with
        // anything to put away on the way out: the text box inside it belongs
        // to it, the way Add Text belongs to Edit Text.
        .onChange(of: chrome.isFilling) { _, filling in
            guard filling else {
                chrome.isAddingText = false
                chrome.signatureToPlace = nil
                return
            }
            chrome.isPlacingNote = false
            chrome.isCropping = false
            chrome.isFillingForm = false
            chrome.tool = nil
        }
    }

    /// The same, for the modes that take over the whole page.
    private func documentModes(_ content: some View) -> some View {
        content
        // A mode of the document's own rather than one of the page: what it
        // arms is the boxes the file already carries. It puts every other tool
        // away for the same reason they put each other away — the click on the
        // page can only mean one thing.
        .onChange(of: chrome.isFillingForm) { _, filling in
            guard filling else {
                chrome.focusedField = nil
                return
            }
            chrome.isAddingText = false
            chrome.isPlacingNote = false
            chrome.isCropping = false
            chrome.isFilling = false
            chrome.tool = nil
            // A paragraph left open is written out before the page under it
            // stops offering paragraphs, the same rule a crop follows.
            chrome.commitOpenEdit()
            session.selection = nil
        }
        .onChange(of: chrome.isCropping) { _, cropping in
            guard cropping else { return }
            chrome.isAddingText = false
            chrome.isPlacingNote = false
            chrome.isFilling = false
            chrome.isFillingForm = false
            chrome.tool = nil
            // A paragraph left open is written out before the file it was read
            // from is replaced, which is the rule every page operation
            // follows — and the page under a crop is not one to be typing on.
            chrome.commitOpenEdit()
            session.selection = nil
        }
    }

    /// The sheets, and the menu commands that open them.
    private func sheets(_ content: some View) -> some View {
        content
        .sheet(isPresented: $isShowingBoxes) {
            PDFPageBoxes(session: session, chrome: chrome)
        }
        .sheet(item: $chrome.sheet) { sheet in
            switch sheet {
            case .compress: PDFCompressSheet(session: session)
            case .passwords: PDFPasswordSheet(session: session)
            case .hidden: PDFHiddenSheet(session: session)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pdfCommand)) { note in
            if let command = note.object as? PDFCommand { perform(command) }
        }
        .sheet(isPresented: $isShowingSpace) {
            PDFSpaceSheet(session: session)
        }
        .sheet(isPresented: $chrome.isSigning) {
            PDFSignatureSheet(chrome: chrome)
        }
        .sheet(isPresented: $chrome.isEditingRunningHeads) {
            PDFRunningHeadSheet(session: session, chrome: chrome)
        }
        .sheet(isPresented: $chrome.isWatermarking) {
            PDFWatermarkSheet(session: session, chrome: chrome)
        }
    }

    /// What an edit has to say for itself, and the View menu's zoom.
    private func messages(_ content: some View) -> some View {
        content
        .alert(
            "That edit couldn’t be made.",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { session.errorMessage = nil }
        } message: {
            Text(session.errorMessage ?? "")
        }
        // An edit that worked and had little to show for it still owes the
        // reader a sentence. Separate from the failure above because it is not
        // one: a page whose addresses were all already linked is a page that is
        // exactly as it should be, and putting that under "That edit couldn't
        // be made" would read as a fault.
        .alert(
            session.notice ?? "",
            isPresented: Binding(
                get: { session.notice != nil },
                set: { if !$0 { session.notice = nil } }
            )
        ) {
            Button("OK", role: .cancel) { session.notice = nil }
        }
        // ⌘+, ⌘- and ⌘0 from the View menu. A menu item has no view to aim at,
        // so it says what it wants and the viewer on screen does it — the same
        // arrangement ⌘F uses. It has to be the viewer rather than the menu:
        // stepping up out of "fit" carries on from the size the page is
        // actually being shown at, and `scale` is known only here.
        .onReceive(NotificationCenter.default.publisher(for: .editorZoomIn)) { _ in
            zoom(by: Self.step)
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorZoomOut)) { _ in
            zoom(by: 1 / Self.step)
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorZoomToFit)) { _ in
            zoom = 0
        }
    }

    /// Whether the strip is showing the format bar rather than the hint: a
    /// paragraph is being retyped, or a box is being typed into.
    private var isFormatting: Bool { session.selection != nil || edit.isPlacing }

    private var hint: some View {
        HStack(spacing: 8) {
            Image(systemName: chrome.isAddingText ? "rectangle.dashed" : "cursorarrow.click")
                .foregroundStyle(.secondary)
            Text(hintText)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hintText: String {
        if chrome.isPlacingNote {
            return "Click the page where the note should go. Esc puts the tool away."
        }
        if chrome.isAddingText {
            return "Drag a box on the page for the new text, or click where it should start. Esc puts the tool away."
        }
        return session.blocks.isEmpty
            ? "No editable text on this page. Scanned pages and text with no character mapping can’t be retyped."
            : "Click a paragraph to edit it, or drag one to move it. Click a picture to move, resize or replace it."
    }

    /// Whether a sidebar is worth the width it takes.
    ///
    /// Nothing guarantees the bookmarks outlast the document they were read
    /// from: a committed edit rewrites the file, and what comes back may carry
    /// no outline at all.
    private var showsSidebar: Bool {
        switch chrome.sidebar {
        case .hidden: false
        case .thumbnails: true
        case .bookmarks: hasBookmarks
        case .comments: true
        }
    }

    private var hasBookmarks: Bool {
        (session.document.outlineRoot?.numberOfChildren ?? 0) > 0
    }

    @ViewBuilder
    private var sidebar: some View {
        switch chrome.sidebar {
        case .hidden:
            EmptyView()
        case .thumbnails:
            PDFPageSidebar(session: session, chrome: chrome)
                .frame(width: Self.thumbnailsWidth)
        case .bookmarks:
            PDFBookmarkList(chrome: chrome, document: session.document)
                .frame(width: Self.bookmarksWidth)
        case .comments:
            PDFCommentsPanel(session: session, chrome: chrome)
                .frame(width: Self.commentsWidth)
        }
    }

    /// There is room for one sidebar, so turning any of them on turns the
    /// others off.
    private func sidebarToggle(_ which: PDFChromeState.Sidebar) -> Binding<Bool> {
        Binding(
            get: { chrome.sidebar == which },
            set: { chrome.sidebar = $0 ? which : .hidden }
        )
    }

    private func clamped(_ value: Double) -> Double {
        min(max(value, Self.limits.lowerBound), Self.limits.upperBound)
    }

    /// Zooms by a factor of what's on screen, so stepping up out of "fit"
    /// carries on from the size the page was actually being shown at.
    private func zoom(by factor: Double) {
        zoom = clamped(scale * factor)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Toggle(isOn: sidebarToggle(.thumbnails)) {
                Image(systemName: "sidebar.left")
            }
            .toggleStyle(.button)
            .help("Show the pages down the side")

            if hasBookmarks {
                Toggle(isOn: sidebarToggle(.bookmarks)) {
                    Image(systemName: "list.bullet.indent")
                }
                .toggleStyle(.button)
                .help("Show the document’s bookmarks")
            }

            Toggle(isOn: sidebarToggle(.comments)) {
                Image(systemName: "bubble.left.and.bubble.right")
            }
            .toggleStyle(.button)
            .help("Show every comment in the document, and reply to them")

            Button {
                isShowingProperties = true
            } label: {
                Image(systemName: "info.circle")
            }
            .help("Show what the file says about itself")
            .popover(isPresented: $isShowingProperties, arrowEdge: .top) {
                PDFDocumentProperties(session: session) {
                    // The popover is dismissed on the way rather than left
                    // standing behind the sheet: what it was showing is the
                    // first line of what the sheet shows.
                    isShowingProperties = false
                    isShowingSpace = true
                }
            }

            documentMenu

            pageMenu

            markupMenu

            Divider().frame(height: 16)

            Toggle(isOn: $session.isEditing) {
                Label("Edit", systemImage: "character.cursor.ibeam")
            }
            .toggleStyle(.button)
            .disabled(!session.canEdit)
            .help(session.blockedReason ?? "Retype the text on the page, and move or replace its pictures")

            // Not while a form is being filled in: the mode's own bar carries
            // the same tool, and two controls for one armed tool is one too
            // many.
            if session.isEditing, !chrome.isFilling {
                Toggle(isOn: $chrome.isAddingText) {
                    Label("Add Text", systemImage: "character.textbox")
                }
                .toggleStyle(.button)
                .help("Draw a box anywhere on the page and type into it")
            }

            Toggle(isOn: $chrome.isFilling) {
                Label("Fill & Sign", systemImage: "signature")
            }
            .toggleStyle(.button)
            .disabled(!session.canEdit)
            .help(session.blockedReason
                ?? "Tick, cross, dot, rule or ring a form that has no fields in it, and type on it")

            // Offered only where there is a form to fill in. A document with no
            // `/AcroForm` has no boxes for this to open, and Fill & Sign beside
            // it is the mode for one.
            if session.hasForm {
                Toggle(isOn: $chrome.isFillingForm) {
                    Label("Fill Form", systemImage: "list.bullet.rectangle.portrait")
                }
                .toggleStyle(.button)
                .disabled(!session.canEdit)
                .help(session.blockedReason
                    ?? "Fill in the boxes this document’s own form asks for")
            }

            // Always here, dimmed rather than absent: wrapped in an `if`, the
            // whole bar reflowed the moment the first edit was made and again
            // when it was undone, moving every control under the pointer.
            //
            // Both go through the undo manager rather than straight to the
            // session, so that the button and ⌘Z are the same action taken two
            // ways round. Stepping the session behind the manager's back would
            // leave the Edit menu offering a step that had already been taken.
            Button {
                PDFUndoBridge.manager(for: session).undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .help("Undo the last change")
            .disabled(!session.canUndo)

            Button {
                PDFUndoBridge.manager(for: session).redo()
            } label: {
                Image(systemName: "arrow.uturn.forward")
            }
            .help("Redo the last undone change")
            .disabled(!session.canRedo)

            if let reason = session.blockedReason, !session.canEdit {
                Text(reason)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(reason)
                if session.needsOwnerPassword {
                    Button("Unlock…", action: unlock)
                }
            }

            // Recognition is the one edit here that takes long enough to need
            // saying so, and long enough that a spinner alone would not: which
            // page of how many is the difference between waiting and wondering.
            if let progress = session.progress {
                ProgressView()
                    .controlSize(.small)
                Text(progress)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 12)

            if session.document.pageCount > 1 {
                pageControls
                Divider().frame(height: 16)
            }

            Button {
                zoom(by: 1 / Self.step)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("Zoom out")
            .disabled(scale <= Self.limits.lowerBound)

            Text("\(Int((scale * 100).rounded()))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 54)

            Button {
                zoom(by: Self.step)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("Zoom in")
            .disabled(scale >= Self.limits.upperBound)

            Button("Fit") { zoom = 0 }
                .disabled(zoom == 0)
                .help("Resize the page to the window, and keep it there")

            Button("100%") { zoom = 1 }
                .disabled(zoom == 1)
                .help("The page at its authored size")
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    /// What can be done to the page itself rather than to the text on it.
    ///
    /// Every one of these acts on the page in view, so none of them needs a
    /// page to be picked first — and each is a change to the file like any
    /// other, undoable and unsaved until saved. It sits outside Edit Text
    /// because it has nothing to do with retyping: a page can be turned the
    /// right way up in a document whose text this engine would refuse to touch.
    ///
    /// Every item goes through the same `PDFPageActions` the thumbnail column
    /// does, so that a paragraph left open is written out before the pages move
    /// under it whichever of the two the operation was asked for from.
    private var pageMenu: some View {
        Menu {
            Button("Rotate Left") { actions.rotate(session.pageIndex, by: -90) }
            Button("Rotate Right") { actions.rotate(session.pageIndex, by: 90) }
            Divider()
            Button("Duplicate Page") { actions.duplicate(session.pageIndex) }
            Button("Insert Blank Page After") { actions.insertBlank(after: session.pageIndex) }
            Divider()
            Toggle("Crop Page", isOn: $chrome.isCropping)
            Button("Set Page Boxes…") { isShowingBoxes = true }
            Divider()
            Button("Add Image…") { addImage() }
            Divider()
            Button("Header & Footer…") { chrome.isEditingRunningHeads = true }
            Button("Watermark…") { chrome.isWatermarking = true }
            Button("Remove Headers, Footers & Watermarks") {
                chrome.commitOpenEdit()
                session.removeDecorations()
            }
            // Offered only where there is something of ours to take off. A page
            // carrying somebody else's stamp is not one this can help with, and
            // an item that would report that is better shown as unavailable.
            .disabled(!session.hasDecorations)
            Divider()
            Button("Make Searchable (OCR)…") { makeSearchable() }
                // Offered only where some page says nothing. A document whose
                // every page already carries text has nothing to recognise, and
                // an item that would only ever report that is better shown as
                // unavailable.
                .disabled(!session.canMakeSearchable || session.isBusy)
            // Always offered, unlike the item above it. Whether there is an
            // address on the page is a question only the engine's own reading
            // of it can answer, and answering it while a menu is opening is the
            // work the item itself does — so this one reports rather than
            // hiding, and reports both ways round.
            Button("Create Links from URLs") { createLinks() }
                .disabled(session.isBusy)
            Divider()
            Button("Flatten Annotations") { flatten(.annotations) }
                .disabled(!session.hasAnnotationsToFlatten)
            Button("Flatten Form Fields") { flatten(.fields) }
                .disabled(!session.hasFieldsToFlatten)
            // The two together are one revision rather than two, which is what
            // makes a document finished in one step and taken back in one.
            Button("Flatten Annotations & Form Fields") { flatten([.annotations, .fields]) }
                .disabled(!session.hasAnnotationsToFlatten || !session.hasFieldsToFlatten)
            Divider()
            Button("Delete Page", role: .destructive) { actions.delete(session.pageIndex) }
                // A PDF has to have a page, and an item that would only ever
                // report that is better shown as unavailable.
                .disabled(session.document.pageCount <= 1)
        } label: {
            Text("Page")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!session.canEdit)
        .help(session.blockedReason
            ?? "Rotate, crop, duplicate, delete or add a page, put a picture on this one, "
                + "stamp the document with a header, footer or watermark, "
                + "turn the addresses on this page into links, "
                + "or make its marks and fields part of the paper")
    }

    /// What can be done to the document as a whole.
    private var documentMenu: some View {
        Menu {
            Group {
                Button("Insert Pages from File…") { perform(.insertPages) }
                    .disabled(!session.canEdit)
                Button("Extract Pages…") { perform(.extractPages) }
                Button("Delete Pages…") { perform(.deletePages) }
                    .disabled(!session.canEdit || session.document.pageCount < 2)
                Button("Split into Files…") { perform(.splitPages) }
                    .disabled(session.document.pageCount < 2)
            }
            Divider()
            Group {
                Button("Redact…") { perform(.redact) }
                Button("Redact Selected Text…") { perform(.redactSelection) }
                    .disabled(!chrome.hasSelection)
                Button("Remove Hidden Information…") { perform(.removeHidden) }
                Divider()
                Button("Reduce File Size…") { perform(.compress) }
                Button("Password…") { perform(.passwords) }
            }
            .disabled(!session.canEdit || session.isBusy)
        } label: {
            Text("Document")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Trade pages with other files, redact, reduce the size, or set a password")
    }

    private func perform(_ command: PDFCommand) {
        switch command {
        case .extractPages: return extract()
        case .splitPages: return split()
        default: break
        }
        guard session.canEdit, !session.isBusy else { return }
        // Anything being typed goes into the file first, since most of these
        // replace it.
        chrome.commitOpenEdit()
        switch command {
        case .insertPages: insertPages()
        case .deletePages: deletePages()
        case .rotateLeft: actions.rotate(session.pageIndex, by: -90)
        case .rotateRight: actions.rotate(session.pageIndex, by: 90)
        case .highlight: mark(as: .highlight)
        case .underline: mark(as: .underline)
        case .strikeOut: mark(as: .strikeOut)
        case .note: chrome.isPlacingNote = true
        case let .draw(tool): chrome.tool = tool
        case .edit: session.isEditing.toggle()
        case .fillAndSign: chrome.isFilling.toggle()
        case .makeSearchable: if session.canMakeSearchable { makeSearchable() }
        case .redact: chrome.tool = .redact
        case .redactSelection:
            let areas = chrome.pdfView?.currentSelection.map(session.boxes(of:)) ?? [:]
            chrome.tool = .redact
            chrome.markForRedaction(areas)
            chrome.pdfView?.clearSelection()
        case .compress: chrome.sheet = .compress
        case .passwords: chrome.sheet = .passwords
        case .removeHidden: chrome.sheet = .hidden
        case .extractPages, .splitPages: break
        }
    }

    private func insertPages() {
        let panel = NSOpenPanel()
        panel.title = "Insert Pages"
        panel.message = "Choose PDFs or pictures to put in after page \(session.pageIndex + 1)."
        panel.prompt = "Insert"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.pdf, .image]
        guard panel.runModal() == .OK else { return }
        session.insertPages(from: panel.urls, after: session.pageIndex)
    }

    /// Some of the pages as a document of their own, in a new tab.
    private func extract() {
        guard let pages = PDFPagePrompt.ask(
            "Extract which pages?", "They open as a new document. This one isn’t changed.", button: "Extract",
            page: session.pageIndex, of: session.document.pageCount
        ), let data = session.extract(pages) else { return }
        AppModel.shared.openExtracted(data)
    }

    private func deletePages() {
        let count = session.document.pageCount
        guard count > 1, let pages = PDFPagePrompt.ask(
            "Delete which pages?", "You can undo this.", button: "Delete", page: session.pageIndex, of: count
        ) else { return }
        guard Set(pages).count < count else {
            session.errorMessage = "A PDF has to have at least one page."
            return
        }
        session.deletePages(Set(pages))
    }

    private func split() {
        AppModel.shared.splitPDF(session)
    }

    private func unlock() {
        let name = AppModel.shared.selectedDocument?.displayName ?? "This PDF"
        _ = PDFPasswordPrompt.ask(
            for: name, saying: "Enter its owner password to make changes.", accepting: session.unlock(withOwnerPassword:)
        )
    }

    /// What can be marked *on* the page rather than changed on it.
    ///
    /// The three text markups act on whatever is selected, which is why they
    /// are unavailable until something is — and why the page's own menu carries
    /// the same three: a selection is made with the pointer, and the pointer is
    /// already there. The note is the one mark with nothing to select, so it is
    /// placed by the next click on the page instead.
    ///
    /// Outside Edit Text as well as inside it. Marking a document up is reading
    /// it, not rewriting it, and it works on the many documents whose text this
    /// engine would refuse to retype.
    private var markupMenu: some View {
        Menu {
            Group {
                Button("Highlight") { mark(as: .highlight) }
                Button("Underline") { mark(as: .underline) }
                Button("Strike Through") { mark(as: .strikeOut) }
            }
            .disabled(!chrome.hasSelection)

            Divider()

            Menu("Colour") {
                ForEach(PDFChromeState.palette) { swatch in
                    Button(swatch.name) { chrome.markupColor = swatch.color }
                }
            }

            Divider()

            Toggle("Add Note", isOn: $chrome.isPlacingNote)
            Button("Draw") { chrome.tool = .pen }
            Button("Rectangle") { chrome.tool = .rectangle }
            Button("Oval") { chrome.tool = .oval }
        } label: {
            Text("Markup")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!session.canEdit)
        .help(session.blockedReason ?? "Highlight, underline or strike out the selected text, or leave a note")
    }

    /// The page operations, on the terms the thumbnail column states them.
    private var actions: PDFPageActions {
        PDFPageActions(session: session, chrome: chrome)
    }

    /// Marks up whatever is selected, in the colour the menu is set to.
    ///
    /// The selection goes with the mark. An annotation replaces the document
    /// wholesale, and a selection found in the one it replaced names pages the
    /// view no longer has — so leaving it in place would leave the items
    /// offering to mark up text that is no longer selected anywhere.
    private func mark(as kind: PDFAnnotationWriter.Kind) {
        guard let selection = chrome.pdfView?.currentSelection else { return }
        // A mark replaces the document, so anything being typed goes into the
        // file first — the same rule the page operations follow, for the same
        // reason. The selection is read before that and survives it: it names
        // pages of the document being replaced, and `annotate` resolves those
        // against the document they came from.
        chrome.commitOpenEdit()
        session.annotate(selection, as: kind, color: chrome.markupColor)
        chrome.pdfView?.clearSelection()
    }

    /// Makes marks, fields, or both into part of the page.
    ///
    /// Fill Form is put away with them. What that mode arms is the boxes the
    /// document carries, and a flattened form has none — so leaving it on would
    /// leave a bar offering to fill in nothing, on a page where the boxes it
    /// drew are now the paper.
    private func flatten(_ targets: PDFFlattener.Targets) {
        chrome.commitOpenEdit()
        chrome.isFillingForm = false
        session.flatten(targets)
    }

    /// Reads the words off the pages that have none and writes them in.
    ///
    /// The paragraph being typed goes into the file first, the same rule every
    /// operation that replaces the document follows: recognition finishes
    /// against the file it started from, and an edit still open when it began
    /// would be written over bytes that no longer exist.
    private func makeSearchable() {
        chrome.commitOpenEdit()
        session.makeSearchable()
    }

    /// Turns the addresses the page already reads into links.
    ///
    /// The paragraph being typed goes into the file first, the same rule every
    /// operation that replaces the document follows — and here for a second
    /// reason: the addresses are found in the text as the file holds it, and an
    /// address still sitting in an open text box is not in the file yet.
    private func createLinks() {
        chrome.commitOpenEdit()
        session.createLinks(onPage: session.pageIndex)
    }

    /// Puts a picture on the page in view, in the middle of it.
    ///
    /// Where it lands is not asked for, because nothing here can move it
    /// afterwards yet — so it goes where a picture with nothing said about it
    /// belongs, and the next thing to build is the drag that moves it.
    private func addImage() {
        let panel = NSOpenPanel()
        panel.title = "Add Image"
        panel.message = "Choose a picture to put on this page."
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.image]

        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Written after the panel rather than before it, so cancelling really
        // does leave everything as it was.
        chrome.commitOpenEdit()
        session.addImage(url, at: session.pageIndex)
    }

    /// Which page of how many, and the three ways of getting to another one.
    private var pageControls: some View {
        HStack(spacing: 6) {
            Button {
                chrome.go(toPage: session.pageIndex - 1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous page")
            .disabled(session.pageIndex <= 0)

            TextField("", text: $pageField)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .monospacedDigit()
                .frame(width: 44)
                .onSubmit(goToTypedPage)

            Text("of \(session.document.pageCount)")
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button {
                chrome.go(toPage: session.pageIndex + 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next page")
            .disabled(session.pageIndex >= session.document.pageCount - 1)
        }
    }

    /// Anything that isn't a page of this document leaves the view where it is
    /// and puts the real number back, rather than leaving the field naming a
    /// page nothing ever went to.
    private func goToTypedPage() {
        guard let number = Int(pageField.trimmingCharacters(in: .whitespaces)),
              number >= 1, number <= session.document.pageCount
        else {
            pageField = String(session.pageIndex + 1)
            return
        }
        chrome.go(toPage: number - 1)
    }
}

// MARK: - What the bars and the page have to agree on

/// The state behind the chrome around the page: what is being looked for, and
/// which sidebar is open.
///
/// Find, the page field, and the sidebars all drive one `PDFView`, and that view
/// is built inside an `NSViewRepresentable`, where no SwiftUI view can reach it.
/// So they meet here instead — the same arrangement the format bar and the field
/// on the page already use.
@MainActor
final class PDFChromeState: ObservableObject {
    enum Sidebar {
        case hidden
        case thumbnails
        case bookmarks
        case comments
    }

    @Published var sidebar: Sidebar = .hidden
    @Published var isFinding = false
    @Published var query = ""
    @Published var replacement = ""
    /// Whether "Report" and "report" are the same word. Held here rather than
    /// beside the replace controls because find and replace must never disagree
    /// about it: the count in the bar and the occurrences the engine rewrites
    /// have to be counts of the same thing.
    @Published var matchesCase = false
    /// Whether the next drag on the page draws a box for new text instead of
    /// picking a paragraph. Spent on one box, and put away by Escape.
    @Published var isAddingText = false
    /// Whether the next click on the page places a sticky note. Spent on one
    /// note, and put away by Escape. Never armed alongside the text tool: two
    /// tools waiting for the same click is one too many.
    @Published var isPlacingNote = false

    /// Whether the bar under the page is offering the marks a flat form gets
    /// filled in with.
    ///
    /// A mode rather than a tool, and the one thing here that holds a tool of
    /// its own: one of the five marks, or the text box, which overrides the
    /// mark for as long as it is armed rather than clearing it. So finishing a
    /// box leaves the mark armed again instead of leaving the page waiting on a
    /// click that would mean nothing.
    @Published var isFilling = false

    /// Which mark the next click leaves, while the mode is on and the text box
    /// is not what is armed. Always one: a picker in the bar with nothing
    /// picked is a mode with nothing to do.
    @Published var markToPlace = PDFMarkWriter.Mark.check
    /// How big the next mark is placed, before anything moves it.
    @Published var markSize = PDFMarkWriter.Size.medium

    /// Whether the bar under the page is offering the document's own form.
    ///
    /// A mode rather than a tool, and unlike Fill & Sign it arms nothing: what
    /// takes the clicks is every widget on the page at once, and a click
    /// anywhere else means nothing at all. Offered only for a document that has
    /// a form to fill in.
    @Published var isFillingForm = false

    /// Whether every box that can be filled in is tinted.
    ///
    /// On to begin with, and the reason the mode is worth having: a great many
    /// forms draw their fields as nothing whatever, and a page of ruled lines
    /// with invisible boxes on it cannot be filled in by clicking.
    @Published var highlightsFields = true

    /// Which field the mode is on, by object number — which survives a commit,
    /// where a field read out of the file it replaced does not.
    @Published var focusedField: Int?

    /// Whether the sheet a signature is made in and picked from is open.
    @Published var isSigning = false

    /// Whether the sheet the running heads are typed into is open, and whether
    /// the watermark's is.
    @Published var isEditingRunningHeads = false
    @Published var isWatermarking = false

    /// What the two sheets between them describe.
    ///
    /// One value for both of them, because a page carries one decoration: the
    /// header, the footer and the watermark go into a single stream so that a
    /// single `/PieceInfo` entry can name it and a single act can take it off.
    /// So the watermark sheet's Apply writes the header that is already in the
    /// fields, and the header sheet's writes the watermark — which is also what
    /// stops one of them silently wiping the other.
    @Published var decoration = PDFDecorationWriter.Decoration()

    /// Which pages the next stamping covers, and the numbers the range fields
    /// hold whether or not the range is what is picked.
    @Published var decorationScope = PDFDecorationWriter.Pages.Kind.all
    @Published var decorationFirst = 1
    @Published var decorationLast = 0

    var decorationPages: PDFDecorationWriter.Pages {
        PDFDecorationWriter.Pages(decorationScope, first: decorationFirst, last: decorationLast)
    }

    /// The signature the next click on the page places, or nil where a click
    /// goes on meaning whatever it otherwise means.
    ///
    /// Overrides the mark the way the text box does, and for the same reason:
    /// both are waiting on the same click. Not spent on one placement — a
    /// contract asks to be signed and initialled in four places — and the bar
    /// names the armed one the whole time it is armed, which is what earns a
    /// tool the right not to put itself away.
    @Published var signatureToPlace: SignatureStore.Signature?

    /// Whether a drag on the page draws a crop rather than picking a paragraph.
    ///
    /// Not spent on one drag, unlike the other two: what a drag leaves behind
    /// is a proposal, and the bar under the page is where it is answered. So
    /// the mode outlasts the box, and leaving it drops the box — a rectangle
    /// nobody confirmed is not a setting to come back to.
    @Published var isCropping = false {
        didSet {
            guard isCropping != oldValue else { return }
            cropRect = nil
        }
    }

    /// The pen, shape or redaction marker in hand, if any.
    @Published var tool: PDFTool? {
        didSet {
            guard tool != oldValue else { return }
            // Marks nobody acted on go with the tool that made them.
            if oldValue == .redact { redactions = [:] }
        }
    }

    /// What's marked to be redacted, by page, in each page's own coordinates.
    @Published var redactions: [Int: [CGRect]] = [:]
    @Published var penColor = PDFColor(red: 0.86, green: 0.15, blue: 0.13)
    @Published var penWidth: CGFloat = 2
    /// Which of the pictures on the page in view is picked.
    @Published var selectedPicture: Int?
    @Published var sheet: PDFSheet?

    /// The crop as drawn, in the page's own coordinates — which is where it
    /// has to be kept for it to stay over the same part of the paper through a
    /// scroll and a zoom, and is the form the engine takes it in.
    @Published private(set) var cropRect: CGRect?
    /// The page it was drawn on, which is what "this page" goes on meaning
    /// however far the document is scrolled before it is answered.
    @Published private(set) var cropPage = 0

    func cropDrawn(_ rect: CGRect, on page: Int) {
        cropPage = page
        cropRect = rect
    }

    /// Whether there is text selected to mark up.
    ///
    /// PDFKit owns the selection and says when it changes; the bar has no way
    /// to ask, and an item that is offered with nothing selected does nothing
    /// when it is picked.
    @Published private(set) var hasSelection = false

    /// What a mark is made in until it is changed.
    @Published var markupColor = PDFAnnotationWriter.highlightYellow

    /// Which conversation the comments column has open, by the identity the
    /// engine gives it — an object number, which survives every commit, rather
    /// than a row or an annotation object, neither of which does.
    @Published var selectedComment: String?

    /// A colour a mark can be made in, and what it is called.
    struct Swatch: Identifiable {
        let name: String
        let color: PDFColor
        var id: String { name }
    }

    /// The colours on offer.
    ///
    /// A short list rather than the colour well the format bar carries: a
    /// highlighter comes in four colours, and being asked to pick one off a
    /// wheel with a sentence selected is a decision nobody wanted to make.
    static let palette = [
        Swatch(name: "Yellow", color: PDFAnnotationWriter.highlightYellow),
        Swatch(name: "Green", color: PDFColor(red: 0.45, green: 0.9, blue: 0.36)),
        Swatch(name: "Blue", color: PDFColor(red: 0.42, green: 0.72, blue: 1)),
        Swatch(name: "Pink", color: PDFColor(red: 1, green: 0.55, blue: 0.76)),
    ]

    /// Every hit in the document, in reading order, and which of them is the one
    /// being shown.
    @Published private(set) var matches: [PDFSelection] = []
    @Published private(set) var current = 0
    /// The query `matches` were found for, which is not `query` while a
    /// keystroke is still waiting to be searched for. "No matches" is only
    /// honest about something that has actually been looked for.
    @Published private(set) var searched = ""
    /// Counted rather than flagged: ⌘F is usually pressed at a bar that is
    /// already open, and re-opening what is open still has to put the caret back
    /// in the field.
    @Published private(set) var findRequests = 0

    /// What the last round of replacing did, which is what the bar reports.
    /// Dropped the moment either field changes, so it never describes a phrase
    /// nobody is looking for any more.
    @Published private(set) var lastReplace: PDFReplace.Outcome?

    /// Built by the canvas, and owned by it.
    weak var pdfView: PDFView?

    private var search: DispatchWorkItem?

    /// Long enough that a word typed at speed is searched for once.
    private static let searchDelay = 0.2
    private static let matchColor = NSColor.systemYellow.withAlphaComponent(0.5)
    private static let currentColor = NSColor.systemOrange.withAlphaComponent(0.6)

    // MARK: Marking up

    /// PDFKit says when the selection changes; nothing else can be asked.
    func selectionChanged(to selection: PDFSelection?) {
        let selected = !(selection?.string?.isEmpty ?? true)
        guard selected != hasSelection else { return }
        hasSelection = selected
    }

    // MARK: Find

    func beginFind() {
        isFinding = true
        findRequests += 1
        // The query outlives being dismissed — ⌘F twice over is how the same
        // thing is looked for again — but the highlights do not, so they are put
        // back rather than leaving a count that describes an unmarked page.
        if !query.isEmpty { runSearch(revealing: false) }
    }

    func endFind() {
        isFinding = false
        lastReplace = nil
        clearMatches()
        // Focus has to land somewhere deliberate. The field is going, and what
        // AppKit would reach for next could be a default button that finishes an
        // open edit on a space bar.
        if let pdfView { pdfView.window?.makeFirstResponder(pdfView) }
    }

    func queryChanged() {
        search?.cancel()
        lastReplace = nil
        guard !query.isEmpty else {
            clearMatches()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.runSearch(revealing: true) }
        search = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchDelay, execute: work)
    }

    /// Wraps at both ends, so walking past the last hit is a way back to the
    /// first rather than a dead stop with nothing to say why.
    func step(by delta: Int) {
        guard !matches.isEmpty else { return }
        current = (current + delta + matches.count) % matches.count
        paint()
        reveal()
    }

    /// An edit replaces the document wholesale, and every hit found in the one
    /// it replaced names a page the view no longer has: highlighting them paints
    /// nothing and walking them goes nowhere. Only the query is worth keeping.
    func documentChanged() {
        guard isFinding, !query.isEmpty else {
            clearMatches()
            return
        }
        runSearch(revealing: false)
    }

    /// PDFKit searches on whichever thread asks, and the document being searched
    /// is replaced from the main thread by every committed edit — so this stays
    /// where the replacing happens.
    private func runSearch(revealing: Bool) {
        guard let document = pdfView?.document else { return }
        matches = document.findString(query, withOptions: matchesCase ? [] : [.caseInsensitive])
        searched = query
        current = revealing ? 0 : min(current, max(0, matches.count - 1))
        paint()
        if revealing { reveal() }
    }

    private func clearMatches() {
        search?.cancel()
        search = nil
        matches = []
        searched = ""
        current = 0
        pdfView?.highlightedSelections = nil
        pdfView?.clearSelection()
    }

    /// Assigning the array is what repaints; a colour changed in place on a
    /// selection PDFKit is already holding goes unnoticed.
    private func paint() {
        for (index, match) in matches.enumerated() {
            match.color = index == current ? Self.currentColor : Self.matchColor
        }
        pdfView?.highlightedSelections = matches.isEmpty ? nil : matches
    }

    private func reveal() {
        guard let pdfView, matches.indices.contains(current) else { return }
        pdfView.setCurrentSelection(matches[current], animate: true)
        pdfView.scrollSelectionToVisible(nil)
    }

    // MARK: Replacing

    /// Where the match being shown sits: a page, and a box in that page's own
    /// coordinates.
    ///
    /// The one thing PDFKit's reading of a page and the engine's have in common
    /// is where things are, so that is what the match is handed over as. Nothing
    /// about how PDFKit counted its matches, or about where in some string of
    /// its own this one starts, crosses over.
    var currentMatch: (page: Int, box: CGRect)? {
        guard matches.indices.contains(current),
              let document = pdfView?.document,
              let page = matches[current].pages.first
        else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        return (index, matches[current].bounds(for: page))
    }

    func forgetLastReplace() {
        lastReplace = nil
    }

    func replace(in session: PDFEditSession) {
        // Whatever paragraph is open in the field on the page is written out
        // first, exactly as it is before a page is left: a replace rewrites the
        // file the field's paragraph was read out of.
        commitOpenEdit()
        guard let match = currentMatch else { return }
        lastReplace = session.replace(
            query, with: replacement, matchingCase: matchesCase,
            near: match.box, onPage: match.page
        )
    }

    func replaceAll(in session: PDFEditSession) {
        commitOpenEdit()
        lastReplace = session.replaceAll(query, with: replacement, matchingCase: matchesCase)
    }

    // MARK: Going somewhere

    func go(toPage index: Int) {
        commitOpenEdit()
        guard let view = pdfView, let document = view.document,
              index >= 0, index < document.pageCount,
              let page = document.page(at: index)
        else { return }
        view.go(to: page)
    }

    /// Goes to the annotation a comment was made on, and says which one it was.
    ///
    /// Two things, because either alone is not an answer. Turning to the page
    /// leaves the reader looking at a page with a dozen notes on it and no way
    /// to tell which of them the row was about; ringing it without going there
    /// rings something off screen. The ring fades on its own — what it marks is
    /// already drawn on the page, so it is the answer to "where", not a
    /// selection anybody has to dismiss.
    func reveal(_ comment: PDFComments.Comment) {
        commitOpenEdit()
        selectedComment = comment.id
        guard let view = pdfView, let page = view.document?.page(at: comment.page) else { return }
        // An annotation with no rectangle worth the name — a file that left
        // `/Rect` out, or wrote it inside out — is still on a page worth
        // turning to.
        if comment.rect.isEmpty {
            view.go(to: page)
        } else {
            view.go(to: comment.rect.insetBy(dx: -Self.revealMargin, dy: -Self.revealMargin), on: page)
        }
        (view.superview as? PDFEditingCanvas)?.overlay.pulse(comment.rect, onPage: comment.page)
    }

    /// How much of the page around an annotation is brought into view with it,
    /// so a note at the top of a paragraph arrives with the paragraph.
    private static let revealMargin: CGFloat = 48

    /// Goes to the field before or after the one the mode is on.
    ///
    /// The order the file states them in, not the order they appear on the
    /// page: a form's tab order is its own, and a field can sit anywhere on any
    /// page. Wrapping round, because the point of the two chevrons is to be
    /// able to walk the whole form and be sure nothing was missed.
    ///
    /// Only the fields anybody can fill in are stepped through. Stopping on a
    /// signature field or one the author locked would be offering an edit that
    /// is then refused.
    func goToField(_ step: Int, among fields: [PDFFormReader.Field], in session: PDFEditSession) {
        let fillable = fields.filter(\.isFillable)
        guard !fillable.isEmpty else { return }

        let current = fillable.firstIndex { $0.number == focusedField }
        let next = current.map { ($0 + step + fillable.count) % fillable.count }
            ?? (step > 0 ? 0 : fillable.count - 1)
        reveal(fillable[next])
    }

    /// Turns to a field's page and rings the box, which together are the answer
    /// to "which one" — the same pair a comment gets, for the same reason.
    func reveal(_ field: PDFFormReader.Field) {
        focusedField = field.number
        guard let widget = field.widgets.first(where: { $0.page == field.page }),
              let view = pdfView, let page = view.document?.page(at: field.page)
        else { return }
        commitOpenEdit()
        if widget.rect.isEmpty {
            view.go(to: page)
        } else {
            view.go(to: widget.rect.insetBy(dx: -Self.revealMargin, dy: -Self.revealMargin), on: page)
        }
        (view.superview as? PDFEditingCanvas)?.overlay.pulse(widget.rect, onPage: field.page)
    }

    /// A `PDFDestination` names a `PDFPage`, and that page belongs to the
    /// document it was read from. Going to one from a document the view has
    /// since replaced leaves the view with no current page at all — so the
    /// destination is restated as the same page of what is on screen now.
    func go(to destination: PDFDestination) {
        commitOpenEdit()
        guard let view = pdfView, let document = view.document,
              let page = destination.page,
              let index = page.document?.index(for: page), index != NSNotFound,
              let current = document.page(at: index)
        else { return }
        view.go(to: PDFDestination(page: current, at: destination.point))
    }

    /// Writes out whatever paragraph is open before the page it is on is left
    /// — or rewritten.
    ///
    /// Changing page tears the field down, and a page reached from the
    /// chevrons, the page field, or a bookmark is as deliberate a move as a
    /// click on another paragraph — which has always committed first. Without
    /// this the two halves of the same window disagree about what becomes of
    /// work in progress. The page operations in the thumbnail column ask for
    /// the same thing and more strongly: they replace the document the open
    /// field's paragraph was read out of.
    func commitOpenEdit() {
        (pdfView?.superview as? PDFEditingCanvas)?.commitEditing()
    }
}

// MARK: - The find bar

/// The bar ⌘F opens over the page: what to look for, how much of it there is,
/// the two ways through it, and what to put in its place.
///
/// It searches the whole document rather than the page in view, because that is
/// what every other reader means by find — and what the count has to mean for
/// "3 of 17" to be worth printing.
///
/// The replace half reports rather than announces. PDFKit finds the matches and
/// the engine rewrites them, and the two do not always agree about which of them
/// can be rewritten at all: a phrase in a font that says nothing about its own
/// codes is on the page, is highlighted, and cannot be written into. So what
/// comes back is "Replaced 12 of 14 — 2 couldn’t be edited" rather than a
/// number that quietly leaves the other two out.
private struct PDFFindBar: View {
    @ObservedObject var chrome: PDFChromeState
    @ObservedObject var session: PDFEditSession
    @FocusState private var focused: Bool

    /// Silent until the query has actually been searched for, so a word being
    /// typed doesn't flash "No matches" between keystrokes.
    private var count: String {
        guard !chrome.query.isEmpty, chrome.searched == chrome.query else { return "" }
        guard !chrome.matches.isEmpty else { return "No matches" }
        return "\(chrome.current + 1) of \(chrome.matches.count)"
    }

    /// What the last round of replacing did.
    ///
    /// Every occurrence found is in the count, and only the ones actually
    /// rewritten are in `replaced` — a round that found the page already
    /// reading the way it was going to be written produced no bytes and no step
    /// on the undo stack, and reporting it as a replacement would be a number
    /// nothing backs up.
    private var report: String {
        guard let outcome = chrome.lastReplace else { return "" }
        if outcome.found == 0 { return "Nothing to replace" }
        if outcome.replaced == 0, outcome.refusedCount == 0 { return "Already reads that way" }
        var said = outcome.replaced == outcome.found
            ? "Replaced \(outcome.replaced)"
            : "Replaced \(outcome.replaced) of \(outcome.found)"
        if outcome.refusedCount > 0 { said += " — \(outcome.refusedCount) couldn’t be edited" }
        return said
    }

    /// Why the ones that couldn't be, couldn't be — for the tooltip, since the
    /// bar has room for the count and not for the reasons.
    private var reasons: String {
        guard let outcome = chrome.lastReplace, outcome.refusedCount > 0 else { return "" }
        return outcome.refused.keys.map(\.reason).sorted().joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Find", text: $chrome.query)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
                .focused($focused)
                .onSubmit { chrome.step(by: 1) }
                .onChange(of: chrome.query) { _, _ in chrome.queryChanged() }

            Text(count)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 92, alignment: .leading)

            Button {
                chrome.step(by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous match")
            .disabled(chrome.matches.isEmpty)

            Button {
                chrome.step(by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next match")
            .disabled(chrome.matches.isEmpty)

            Toggle(isOn: $chrome.matchesCase) {
                Image(systemName: "textformat")
            }
            .toggleStyle(.button)
            .help("Match case")
            .onChange(of: chrome.matchesCase) { _, _ in chrome.queryChanged() }

            if session.canEdit {
                replacing
            }

            Text(report)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(reasons)
                .frame(minWidth: 12, maxWidth: .infinity, alignment: .trailing)

            Button("Done") { chrome.endFind() }
                .keyboardShortcut(.cancelAction)
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .onChange(of: chrome.findRequests, initial: true) { _, _ in
            // A field cannot take focus on the pass that brings it into
            // existence.
            DispatchQueue.main.async { focused = true }
        }
    }

    /// What to put in the matches' place, and the two ways of doing it.
    ///
    /// Replace acts on the match being shown, so it is offered only while there
    /// is one. Replace All acts on the document and needs nothing highlighted,
    /// only something to look for.
    @ViewBuilder private var replacing: some View {
        Divider()
            .frame(height: 18)

        TextField("Replace", text: $chrome.replacement)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 200)
            .onSubmit { chrome.replace(in: session) }
            .onChange(of: chrome.replacement) { _, _ in chrome.forgetLastReplace() }

        Button("Replace") { chrome.replace(in: session) }
            .disabled(chrome.currentMatch == nil)

        Button("All") { chrome.replaceAll(in: session) }
            .help("Replace every match in the document")
            .disabled(chrome.query.isEmpty)
    }
}

// MARK: - Cropping

/// A measurement in points, written short — whole numbers where they are whole.
private func points(_ value: CGFloat) -> String {
    Double(value).formatted(.number.precision(.fractionLength(0 ... 1)))
}

/// The bar under the page while a crop is being drawn: what has been drawn, and
/// the answers to it.
///
/// A crop is not applied by the drag that draws it. What the drag leaves is a
/// proposal, because the two ways of taking it are different edits — this page,
/// or every page — and because a rectangle dragged by hand is worth a second
/// look before it goes into the file.
private struct PDFCropBar: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "crop")
                .foregroundStyle(.secondary)

            if let rect = chrome.cropRect {
                Text(described(rect))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button("Apply to This Page") { apply(rect, toEveryPage: false) }
                    .keyboardShortcut(.defaultAction)
                Button("All Pages") { apply(rect, toEveryPage: true) }
                    .disabled(session.document.pageCount <= 1)
                Button("Cancel") { chrome.isCropping = false }
            } else {
                Text("Drag the part of the page to keep. Esc leaves crop mode.")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button("Done") { chrome.isCropping = false }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What is being kept, and which page it was drawn on — because "this page"
    /// means that one however far the document has been scrolled since.
    private func described(_ rect: CGRect) -> String {
        "\(points(rect.width)) × \(points(rect.height)) pt, drawn on page \(chrome.cropPage + 1)"
    }

    private func apply(_ rect: CGRect, toEveryPage: Bool) {
        let index = chrome.cropPage
        // The mode goes with the crop. The rectangle describes the page as it
        // stands, and the page it describes is about to be replaced by the
        // cropped one.
        chrome.isCropping = false

        let actions = PDFPageActions(session: session, chrome: chrome)
        if toEveryPage {
            actions.cropEveryPage(to: rect)
        } else {
            actions.crop(index, to: rect)
        }
    }
}

/// The bar under the page while a form is being filled in.
///
/// A form with no fields in it is answered with marks, and the marks are so few
/// that a menu of them would be slower than the row: tick, cross, dot, a rule
/// to sign above, a ring around the answer. One is always armed — a picker in a
/// mode with nothing picked is a mode with nothing to do — and the text box
/// overrides whichever it is rather than clearing it, so finishing a box arms
/// the mark again instead of leaving the next click meaning nothing.
///
/// The signature at the end is the other half of the mode's name, and the one
/// thing here that is a picture rather than a shape: it is made or picked in a
/// sheet, and placed by the click after that.
///
/// The ink is the format bar's, because there is one colour for everything a
/// person adds to a page and the two bars are never on screen together.
private struct PDFFillBar: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState
    @ObservedObject var state: PDFInlineEditState

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: textTool) {
                Label("Text", systemImage: "character.textbox")
            }
            .toggleStyle(.button)
            .help("Draw a box anywhere on the page and type into it")

            Divider().frame(height: 16)

            ForEach(PDFMarkWriter.Mark.allCases) { mark in
                Toggle(isOn: armed(mark)) {
                    Image(systemName: Self.symbol(for: mark))
                        .frame(width: 14)
                }
                .toggleStyle(.button)
                .help(Self.help(for: mark))
            }

            Picker("", selection: $chrome.markSize) {
                Text("S").tag(PDFMarkWriter.Size.small)
                Text("M").tag(PDFMarkWriter.Size.medium)
                Text("L").tag(PDFMarkWriter.Size.large)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("How big the next mark is placed")

            ColorPicker("", selection: $state.color, supportsOpacity: false)
                .labelsHidden()
                .help("What the next mark is drawn in")

            Divider().frame(height: 16)

            Toggle(isOn: signTool) {
                Label("Sign", systemImage: "signature")
            }
            .toggleStyle(.button)
            .help(chrome.signatureToPlace == nil
                ? "Draw, type, or import a signature, and place it on the page"
                : "Put the signature away")

            Spacer(minLength: 12)

            Text(hint)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Button("Done") { chrome.isFilling = false }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What the page is waiting for, which is whichever of the three tools is
    /// armed.
    private var hint: String {
        if chrome.isAddingText {
            return "Drag a box on the page and type into it."
        }
        if let signature = chrome.signatureToPlace {
            let named = signature.label.isEmpty ? "the signature" : "“\(signature.label)”"
            return "Click the page to place \(named). Esc puts it away."
        }
        return "Click the page to leave a mark. Esc leaves Fill & Sign."
    }

    /// Typing on the page is the one thing in this mode that changes the text
    /// rather than drawing over it, so it brings Edit Text with it — it is the
    /// same tool the toolbar arms, on the same terms, rather than a second one
    /// that happens to look like it.
    private var textTool: Binding<Bool> {
        Binding(
            get: { chrome.isAddingText },
            set: { armed in
                if armed {
                    session.isEditing = true
                    chrome.signatureToPlace = nil
                }
                chrome.isAddingText = armed
            }
        )
    }

    /// Lit while a signature is armed, so the one control both offers the
    /// signatures and takes the armed one back — there is nothing else the
    /// button could usefully mean while a click on the page is already spoken
    /// for.
    private var signTool: Binding<Bool> {
        Binding(
            get: { chrome.signatureToPlace != nil },
            set: { armed in
                if armed {
                    chrome.isSigning = true
                } else {
                    chrome.signatureToPlace = nil
                }
            }
        )
    }

    /// Picking a mark puts the text box away, since both are waiting on the
    /// same click. Picking the armed one again leaves it armed: there is no
    /// state here with no mark in it.
    private func armed(_ mark: PDFMarkWriter.Mark) -> Binding<Bool> {
        Binding(
            get: {
                chrome.markToPlace == mark && !chrome.isAddingText
                    && chrome.signatureToPlace == nil
            },
            set: { _ in
                chrome.isAddingText = false
                chrome.signatureToPlace = nil
                chrome.markToPlace = mark
            }
        )
    }

    private static func symbol(for mark: PDFMarkWriter.Mark) -> String {
        switch mark {
        case .check: "checkmark"
        case .cross: "xmark"
        case .dot: "circle.fill"
        case .line: "minus"
        case .circle: "circle"
        }
    }

    private static func help(for mark: PDFMarkWriter.Mark) -> String {
        switch mark {
        case .check: "Tick a box"
        case .cross: "Cross a box"
        case .dot: "Fill a box in"
        case .line: "A rule to sign or write above"
        case .circle: "Ring the answer"
        }
    }
}

/// The boxes of the page in view, as numbers.
///
/// Dragging on the page is how a crop is usually chosen, and it is no way to
/// ask for six points off three sides of a report. So the same edit is here in
/// the terms the file itself states it in: points, from the bottom left corner
/// of the sheet.
///
/// `/MediaBox` is shown and not offered. It is the sheet — every other box is
/// measured against it and clipped to it — and resizing the paper under a
/// page's content is a different operation with different consequences.
private struct PDFPageBoxes: View {
    @ObservedObject var session: PDFEditSession
    let chrome: PDFChromeState
    @Environment(\.dismiss) private var dismiss

    /// The numbers as typed, seeded when the sheet opens. Bound straight to the
    /// file they would append a revision to it on every keystroke.
    @State private var draft = Edges()
    /// Whether the print boxes come along with the crop.
    @State private var everyBox = false

    /// A box the way a PDF states one: two opposite corners, in points from the
    /// bottom left of the sheet.
    private struct Edges: Equatable {
        var left: Double = 0
        var bottom: Double = 0
        var right: Double = 0
        var top: Double = 0

        init() {}

        init(_ box: CGRect) {
            left = Double(box.minX)
            bottom = Double(box.minY)
            right = Double(box.maxX)
            top = Double(box.maxY)
        }

        /// Either corner may be typed into either pair of fields, so what comes
        /// back is the rectangle the four numbers describe rather than the
        /// order they were given in.
        var rect: CGRect {
            CGRect(x: left, y: bottom, width: right - left, height: top - bottom).standardized
        }
    }

    private static let width: CGFloat = 420

    /// What the file says as of now, which the draft is only a copy of.
    private var boxes: (media: CGRect, crop: CGRect)? { session.boxes(ofPage: session.pageIndex) }

    private var current: Edges { Edges(boxes?.crop ?? .zero) }

    /// Whether the numbers describe a crop the engine would take: a rectangle
    /// with something in it, and something of it on the paper.
    private var isUsable: Bool {
        guard let paper = boxes?.media else { return false }
        let visible = draft.rect.intersection(paper)
        return !visible.isNull && !visible.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Page Boxes")
                .font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Crop Box")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    corners
                }
                GridRow {
                    Text("Media Box")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    Text(stated(boxes?.media))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.callout)

            Toggle("Set the bleed, trim and art boxes to match", isOn: $everyBox)
                .font(.callout)
            note(
                "Those three say where a printer bleeds to, cuts, and finds the artwork. "
                    + "A file that states them keeps them where they were unless they are brought "
                    + "along, which can leave them outside the new crop."
            )

            if !isUsable {
                note("Those numbers don’t describe a rectangle on this page, so there is nothing to crop to.")
            } else if let paper = boxes?.media, !paper.contains(draft.rect) {
                note("A crop is held to the media box, so whatever reaches past the paper is trimmed off it.")
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("All Pages") { apply(toEveryPage: true) }
                    .disabled(!isUsable || session.document.pageCount <= 1)
                    .help("Crop every page of the document to these numbers, held to each page’s own paper")
                Button("Apply to This Page") { apply(toEveryPage: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isUsable || draft == current)
            }
        }
        .padding(18)
        .frame(width: Self.width)
        .onAppear { draft = current }
    }

    private var corners: some View {
        HStack(spacing: 6) {
            number("Left", $draft.left)
            number("Bottom", $draft.bottom)
            number("Right", $draft.right)
            number("Top", $draft.top)
        }
    }

    private func number(_ label: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("", value: value, format: .number.precision(.fractionLength(0 ... 2)))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 64)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// A box written out as the file states it, corner to corner.
    private func stated(_ box: CGRect?) -> String {
        guard let box else { return "—" }
        return "\(points(box.minX)), \(points(box.minY)) to \(points(box.maxX)), \(points(box.maxY)) pt"
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func apply(toEveryPage: Bool) {
        let rect = draft.rect
        let boxes: [PDFPageOperations.Box] = everyBox ? PDFPageOperations.Box.allCases : [.crop]
        let index = session.pageIndex
        dismiss()

        let actions = PDFPageActions(session: session, chrome: chrome)
        if toEveryPage {
            actions.cropEveryPage(to: rect, setting: boxes)
        } else {
            actions.crop(index, to: rect, setting: boxes)
        }
    }
}

// MARK: - The page, the boxes over it, and the editor on top

/// The PDFKit view, with an editing overlay above it and, when a line is being
/// edited, a field and a format bar over that line.
private struct PDFCanvas: NSViewRepresentable {
    @ObservedObject var session: PDFEditSession
    let edit: PDFInlineEditState
    /// Observed rather than merely held: what's marked, drawn with or picked
    /// changes here and nowhere else, and nothing about this view's own values
    /// would say so.
    @ObservedObject var chrome: PDFChromeState
    @Binding var zoom: Double
    @Binding var scale: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, chrome: chrome, zoom: $zoom, scale: $scale)
    }

    func makeNSView(context: Context) -> PDFEditingCanvas {
        let canvas = PDFEditingCanvas()
        canvas.session = session
        canvas.state = edit
        let view = canvas.pdfView
        view.document = session.document
        canvas.lockFormWidgets()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.autoScales = true
        view.backgroundColor = .underPageBackgroundColor

        canvas.overlay.onPick = { [weak coordinator = context.coordinator] page, point in
            coordinator?.pick(page: page, point: point)
        }
        canvas.overlay.onFrame = { [weak coordinator = context.coordinator] page, box in
            coordinator?.place(page: page, box: box)
        }
        canvas.overlay.onNote = { [weak coordinator = context.coordinator] page, point, anchor in
            coordinator?.placeNote(page: page, at: point, from: anchor)
        }
        canvas.overlay.onCrop = { [weak coordinator = context.coordinator] page, box in
            coordinator?.cropDrawn(page: page, box: box)
        }
        canvas.overlay.onMark = { [weak coordinator = context.coordinator] page, mark, point in
            coordinator?.placeMark(page: page, mark: mark, at: point)
        }
        canvas.overlay.onSignature = { [weak coordinator = context.coordinator] page, point in
            coordinator?.placeSignature(page: page, at: point)
        }
        canvas.overlay.onDisarm = { [weak coordinator = context.coordinator] in
            coordinator?.disarmTool()
        }
        canvas.overlay.onFormField = { [weak coordinator = context.coordinator] field, widget in
            coordinator?.editFormField(field, widget: widget)
        }
        canvas.overlay.onReframe = { [weak coordinator = context.coordinator] id, frame in
            coordinator?.reframe(block: id, to: frame)
        }
        canvas.overlay.onTool = { [weak coordinator = context.coordinator] page, tool, box in
            coordinator?.used(tool, on: page, box: box)
        }
        canvas.overlay.onStroke = { [weak coordinator = context.coordinator] page, points in
            coordinator?.drew(points, on: page)
        }
        canvas.overlay.onPicture = { [weak coordinator = context.coordinator] event in
            coordinator?.picture(event)
        }
        context.coordinator.canvas = canvas
        canvas.chrome = chrome
        // The bars around the page drive this view, and here is the only place
        // it exists.
        chrome.pdfView = view

        // PDFKit does its own pinch handling, and does it well — page-aware and
        // properly centred. Rather than fight it with a gesture of our own, we
        // listen for the result and adopt it.
        let centre = NotificationCenter.default
        centre.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.scaleChanged),
            name: .PDFViewScaleChanged,
            object: view
        )
        centre.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged),
            name: .PDFViewPageChanged,
            object: view
        )
        centre.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.selectionChanged),
            name: .PDFViewSelectionChanged,
            object: view
        )
        centre.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.showFind),
            name: .editorShowFind,
            object: nil
        )

        DispatchQueue.main.async { scale = view.scaleFactor }
        return canvas
    }

    func updateNSView(_ canvas: PDFEditingCanvas, context: Context) {
        let view = canvas.pdfView
        context.coordinator.zoom = $zoom
        context.coordinator.scale = $scale
        context.coordinator.session = session
        canvas.session = session
        canvas.state = edit
        canvas.chrome = chrome

        if view.document !== session.document {
            // Keep the reader where they were: an edit replaces the document
            // wholesale, and losing your place on every commit would make
            // editing a long file unusable.
            //
            // The place has to be restated against the new document, though. A
            // `PDFDestination` names a `PDFPage`, and the one PDFKit hands back
            // belongs to the document being replaced — going to it leaves the
            // view with *no* current page, after which `page(for:nearest:)`
            // returns nil for every point on screen and not one line can be
            // clicked again. That is what made the second edit impossible: the
            // first one worked, and took the view's sense of where it was with
            // it.
            //
            // Which page they are left on is the session's to say rather than
            // this view's. Every edit to what is drawn leaves them on the index
            // they were on, and an edit to the pages themselves has moved the
            // page they were reading to an index only that edit knows — a page
            // put in above them, taken from above them, or carried past them.
            // Restating the old index instead would leave the reader on
            // whatever slid into it, disagreeing with the page field, the
            // highlight in the thumbnails, and the session itself. The point
            // within the page is worth keeping either way: it is where they
            // were on the page that moved.

            // A paragraph's field is torn down by the sync below, its selection
            // having gone with the document. A box drawn for new text has no
            // selection to be torn down by, so it is put away by name.
            canvas.abandonPlacement()
            // A form field's box belongs to a page of the file being replaced,
            // and the field it names may not be in the one replacing it.
            canvas.closeFormEditor()

            let previous = view.currentDestination
            // Read before the document goes in: a view given a new one says
            // it's on the first page of it, and that must not be taken for the
            // reader having gone there.
            let index = session.pageIndex
            context.coordinator.isReplacingDocument = true
            defer { context.coordinator.isReplacingDocument = false }
            view.document = session.document
            canvas.lockFormWidgets()
            if let page = session.document.page(at: index) {
                if let previous {
                    view.go(to: PDFDestination(page: page, at: previous.point))
                } else {
                    view.go(to: page)
                }
            }
            // Whatever was found in the old document was found on its pages.
            DispatchQueue.main.async { [chrome] in chrome.documentChanged() }
        }

        // The note, crop and mark tools have nothing to do with retyping, so
        // they take the overlay's clicks whether or not Edit Text is on.
        canvas.overlay.isActive = session.isEditing || chrome.isPlacingNote
            || chrome.isCropping || chrome.isFilling || chrome.isFillingForm || chrome.tool != nil
        canvas.overlay.tool = chrome.tool
        canvas.overlay.toolColor = NSColor(
            srgbRed: chrome.penColor.red, green: chrome.penColor.green, blue: chrome.penColor.blue, alpha: 1
        )
        canvas.overlay.toolWidth = chrome.penWidth
        canvas.overlay.redactions = chrome.redactions
        canvas.overlay.pictures = session.isEditing && !chrome.isAddingText && !chrome.isFilling && !chrome.isFillingForm
            && !chrome.isCropping ? session.pictures(onPage: session.pageIndex) : []
        canvas.overlay.selectedPicture = chrome.selectedPicture
        canvas.overlay.isPlacingText = session.isEditing && chrome.isAddingText
        canvas.overlay.isPlacingNote = chrome.isPlacingNote
        canvas.overlay.isCropping = chrome.isCropping
        // The text box overrides the mark rather than replacing it, so the mark
        // is armed again the moment the box is finished with — and read off the
        // tool that was actually armed above rather than off the flag behind
        // it, so the two can never both be waiting on the same click.
        canvas.overlay.markToPlace = chrome.isFilling && !canvas.overlay.isPlacingText
            && chrome.signatureToPlace == nil ? chrome.markToPlace : nil
        // Only the shape of it: what the overlay does with a signature is draw
        // the box it would land in and report the click, and neither needs the
        // picture.
        canvas.overlay.signature = chrome.isFilling && !canvas.overlay.isPlacingText
            ? chrome.signatureToPlace?.size : nil
        // A crop belongs to the page it was drawn on and to no other, however
        // far the document is scrolled while it waits to be answered.
        canvas.overlay.cropBox = chrome.cropPage == session.pageIndex ? chrome.cropRect : nil
        // Outlining the paragraphs under a crop would be offering an edit the
        // page is not taking: the drag there draws a box instead. The same
        // while a form is being filled in, where the page is something to add
        // to rather than a set of paragraphs to retype.
        canvas.overlay.isFillingForm = chrome.isFillingForm
        canvas.overlay.highlightsFields = chrome.highlightsFields
        canvas.overlay.focusedField = chrome.focusedField
        // Read here rather than as the boxes are drawn: the overlay redraws on
        // every scroll, and the answer comes out of the file's own bytes.
        canvas.overlay.formFields = chrome.isFillingForm ? session.formFields : []
        canvas.overlay.blocks = session.isEditing && !chrome.isCropping
            && !chrome.isFilling && !chrome.isFillingForm ? session.blocks : []
        canvas.overlay.selectedID = session.selection?.id
        canvas.overlay.pageIndex = session.pageIndex
        canvas.overlay.needsDisplay = true

        canvas.syncEditing()

        // 0 is "fit", which is exactly what `autoScales` does — including
        // re-fitting when the window changes size.
        if zoom > 0 {
            view.autoScales = false
            if abs(view.scaleFactor - zoom) > 0.001 {
                view.scaleFactor = zoom
            }
        } else if !view.autoScales {
            view.autoScales = true
        }
    }

    static func dismantleNSView(_ canvas: PDFEditingCanvas, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class Coordinator: NSObject {
        var session: PDFEditSession
        let chrome: PDFChromeState
        var zoom: Binding<Double>
        var scale: Binding<Double>
        weak var canvas: PDFEditingCanvas?
        var isReplacingDocument = false

        init(
            session: PDFEditSession,
            chrome: PDFChromeState,
            zoom: Binding<Double>,
            scale: Binding<Double>
        ) {
            self.session = session
            self.chrome = chrome
            self.zoom = zoom
            self.scale = scale
        }

        @MainActor
        func pick(page: Int, point: CGPoint) {
            // A click somewhere else commits what's open before it moves on, so
            // the edit is never silently lost.
            canvas?.commitEditing()
            if page != session.pageIndex { session.showPage(page) }
            // Nothing on the page is outlined while a form is being filled in,
            // and a paragraph that opens for typing without ever having been
            // offered is a paragraph opened by accident.
            session.selection = chrome.isFilling ? nil : session.block(at: point)
        }

        /// A box drawn on the page: the tool is spent on it, and the field opens
        /// inside what was drawn.
        @MainActor
        func place(page: Int, box: CGRect) {
            // A box drawn while a paragraph is open commits it, exactly as a
            // click on another paragraph would.
            canvas?.commitEditing()
            if page != session.pageIndex { session.showPage(page) }
            // A box is not a paragraph, so nothing on the page stays selected
            // behind it.
            session.selection = nil
            chrome.isAddingText = false
            canvas?.beginPlacement(in: box, on: page)
        }

        /// A crop drawn on the page. The tool stays armed and nothing is
        /// written: the bar under the page is where the box is answered.
        @MainActor
        func cropDrawn(page: Int, box: CGRect) {
            chrome.cropDrawn(box, on: page)
        }

        /// A click on one of the document's own form fields.
        @MainActor
        func editFormField(_ number: Int, widget index: Int) {
            // The same rule every other write follows: anything being typed
            // goes into the file before the file is replaced under it.
            canvas?.commitEditing()
            // A field already open is written out first. Clicking the next box
            // is how anybody moves through a form, and it must not also be how
            // what was typed gets lost — the overlay takes the click without
            // the field ever losing focus, so nothing else would notice. That
            // may replace the document, so which field this click was about is
            // looked up afterwards rather than before.
            canvas?.commitFormEditor()
            guard let field = session.formFields.first(where: { $0.number == number }),
                  field.widgets.indices.contains(index)
            else { return }
            // The page the clicked widget is on, which for a field repeated in
            // the footer of several pages is not the field's own — `Field.page`
            // is the first page any of its widgets sits on. Turning to that one
            // would leave the index saying page 1 while the reader is looking
            // at page 4, and the overlay only hit-tests the widgets of the page
            // the index names: every further click would be dropped.
            let page = field.widgets[index].page
            if page != session.pageIndex { session.showPage(page) }
            canvas?.beginFormEdit(field, widget: index)
        }

        /// Escape, with whichever tool is armed to put away.
        ///
        /// Inside Fill & Sign it takes back the text box or the signature
        /// first and the mode only once nothing inside it is armed — two
        /// presses rather than one, the way leaving a crop takes back the
        /// rectangle before the mode.
        @MainActor
        func disarmTool() {
            chrome.isPlacingNote = false
            chrome.isCropping = false
            chrome.isFillingForm = false
            chrome.tool = nil
            guard chrome.isFilling, chrome.isAddingText || chrome.signatureToPlace != nil else {
                chrome.isAddingText = false
                chrome.isFilling = false
                return
            }
            chrome.isAddingText = false
            chrome.signatureToPlace = nil
        }

        /// A box drawn with a tool, or a click with one. Every tool here stays
        /// in hand: nobody draws one box and is done.
        @MainActor
        func used(_ tool: PDFTool, on page: Int, box: CGRect) {
            let isClick = box.width < 2 && box.height < 2
            switch tool {
            case .redact:
                if isClick { chrome.unmark(at: box.origin, on: page) } else { chrome.markForRedaction([page: [box]]) }
            case .rectangle, .oval:
                guard !isClick else { return }
                session.addShape(tool == .oval ? .circle : .square, in: box, on: page, color: chrome.penColor, width: chrome.penWidth)
            case .pen: break
            }
        }

        @MainActor
        func drew(_ points: [CGPoint], on page: Int) {
            session.addInk([points], on: page, color: chrome.penColor, width: chrome.penWidth)
        }

        @MainActor
        func picture(_ event: PDFRunOverlayView.PictureEvent) {
            switch event {
            case let .picked(id):
                canvas?.commitEditing()
                chrome.selectedPicture = id
            case let .moved(id, frame):
                guard let picture = session.pictures(onPage: session.pageIndex).first(where: { $0.id == id }) else { return }
                session.movePicture(picture, to: frame, on: session.pageIndex)
                chrome.selectedPicture = id
            case .deleted: chrome.deletePicture(in: session)
            }
        }

        /// A click that placed a mark. The tool stays armed, so the click after
        /// it leaves another one.
        @MainActor
        func placeMark(page: Int, mark: PDFMarkWriter.Mark, at point: CGPoint) {
            // A mark replaces the document, so anything being typed goes into
            // the file first — the same rule every other write follows.
            canvas?.commitEditing()
            if page != session.pageIndex { session.showPage(page) }
            // Asked of the page rather than read off whatever is loaded: this
            // mode does not need Edit Text, so the page's text is often text
            // nobody has read yet. A scan has none, and answers with the
            // default — which is what a form printed to be filled in by hand is
            // set at anyway.
            let em = session.prevailingTextSize(onPage: page) ?? PDFMarkWriter.defaultEm
            session.addMark(
                mark,
                in: PDFMarkWriter.frame(for: mark, at: point, em: em, size: chrome.markSize),
                on: page,
                color: canvas?.state.asPDFColor ?? PDFMarkWriter.ink
            )
        }

        /// A click that placed a signature. The tool stays armed, so a
        /// document that has to be signed in four places is signed in four
        /// places.
        ///
        /// It goes on the page as a picture, through the same writer any other
        /// picture does — which is also why it cannot be moved afterwards:
        /// nothing here drags a placed image, so a signature in the wrong place
        /// is undone and placed again.
        ///
        /// The page's own box is PDFKit's rather than the file's, because the
        /// click arrived in PDFKit's coordinates and holding a signature onto
        /// the paper is arithmetic that has to be done in one space. It is the
        /// same box the overlay drew the outline in, so what was shown is what
        /// lands.
        @MainActor
        func placeSignature(page: Int, at point: CGPoint) {
            guard let signature = chrome.signatureToPlace else { return }
            // A picture replaces the document, so anything being typed goes
            // into the file first — the same rule every other write follows.
            canvas?.commitEditing()
            if page != session.pageIndex { session.showPage(page) }

            guard let image = SignatureStore.shared.image(of: signature) else {
                // The picture has gone from under the index — thrown away in
                // the Finder, or on a volume that isn't there. A folder of
                // files anybody can open is a folder anybody can empty, so the
                // row goes with it rather than staying to fail again.
                SignatureStore.shared.remove(signature)
                chrome.signatureToPlace = nil
                return
            }
            guard let sheet = session.document.page(at: page) else { return }
            let box = canvas?.pdfView.displayBox ?? .cropBox

            session.addImage(
                image,
                in: PDFSignature.frame(
                    for: signature.size, at: point, on: sheet.bounds(for: box)
                ),
                on: page
            )
        }

        /// A click that placed a note: the tool is spent on it, and the little
        /// window it is typed into opens where the click landed.
        @MainActor
        func placeNote(page: Int, at point: CGPoint, from anchor: NSRect) {
            canvas?.commitEditing()
            if page != session.pageIndex { session.showPage(page) }
            chrome.isPlacingNote = false
            canvas?.composeNote(at: point, on: page, from: anchor)
        }

        /// A paragraph dragged somewhere else, or its column pulled wider or
        /// narrower. No page comes with it: a drag starts and ends on the page
        /// the paragraph is on, which is the page in view.
        @MainActor
        func reframe(block id: UUID, to frame: PDFTextFrame) {
            canvas?.reframe(id, to: frame)
        }

        /// PDFKit changed the scale — because the window resized under "fit",
        /// because the user pinched, or because we asked it to.
        ///
        /// Telling those apart is what `autoScales` is for. While it's on we're
        /// fitting, and the scale is only worth reporting for the percentage on
        /// the bar; adopting it into `zoom` there would turn the first window
        /// resize into a fixed zoom and quietly break fitting. Once it's off,
        /// the number *is* the setting, so a pinch sticks.
        @objc func scaleChanged(_ note: Notification) {
            guard let view = note.object as? PDFView else { return }
            scale.wrappedValue = view.scaleFactor
            canvas?.overlay.needsDisplay = true
            canvas?.repositionEditing()

            guard !view.autoScales, abs(view.scaleFactor - zoom.wrappedValue) > 0.001 else { return }
            zoom.wrappedValue = view.scaleFactor
        }

        @MainActor
        @objc func pageChanged(_ note: Notification) {
            guard !isReplacingDocument, let view = note.object as? PDFView,
                  let page = view.currentPage,
                  let index = view.document?.index(for: page)
            else { return }
            // Two pages are often in view at once, and the one that counts as
            // current changes well before the other is gone. A paragraph that
            // is still in sight is still being edited.
            guard canvas?.isHoldingPage != true else { return }
            session.showPage(index)
        }

        /// ⌘F is a menu item, and a menu item has no view to aim at, so every
        /// editor in the app is told. Only the one in the key window answers.
        @MainActor
        @objc func selectionChanged(_ note: Notification) {
            chrome.selectionChanged(to: (note.object as? PDFView)?.currentSelection)
        }

        @MainActor
        @objc func showFind() {
            guard canvas?.window?.isKeyWindow == true else { return }
            chrome.beginFind()
        }
    }
}

// MARK: - Undo, in the Edit menu

/// An `UndoManager` that mirrors one PDF's edit history, step for step.
///
/// `PDFEditSession` doesn't use AppKit's undo machinery at all: it keeps whole
/// versions of the file's bytes and steps between them, because that is the
/// only way to undo an edit that was made by rewriting the file. So the Edit
/// menu has to be handed something that *looks* like an undo manager and
/// speaks to the session instead. Handing it up the responder chain rather
/// than replacing the Edit menu's Undo with an app-wide command is the whole
/// point: an app-wide command takes ⌘Z away from every text view in the app,
/// whereas a manager on the canvas is only ever reached when a page is what
/// you are looking at.
///
/// The mirroring works by letting AppKit file the steps. Every version the
/// session adopts registers one undo action here; invoking it steps the
/// session, which registers the opposite action — and because that
/// registration arrives while the manager is undoing, AppKit files it on the
/// redo stack, and vice versa. So the two stacks stay exactly as deep as the
/// session's own, without this class counting anything itself.
///
/// One bridge per session, in a table with weak keys. The viewer is torn down
/// and rebuilt every time the user switches tabs, and an undo history that
/// emptied itself on a tab switch would be worse than no history at all.
@MainActor
final class PDFUndoBridge {
    private static let bridges = NSMapTable<PDFEditSession, PDFUndoBridge>.weakToStrongObjects()

    /// Builds the bridge for a session if it doesn't have one yet, so that it
    /// is watching before the first edit rather than from whenever something
    /// first asks for the manager.
    static func prepare(for session: PDFEditSession) {
        _ = bridge(for: session)
    }

    static func manager(for session: PDFEditSession) -> UndoManager {
        bridge(for: session).manager
    }

    private static func bridge(for session: PDFEditSession) -> PDFUndoBridge {
        if let existing = bridges.object(forKey: session) { return existing }
        let made = PDFUndoBridge(session: session)
        bridges.setObject(made, forKey: session)
        return made
    }

    let manager = UndoManager()
    private let session: PDFEditSession
    private var observer: AnyCancellable?

    private init(session: PDFEditSession) {
        self.session = session
        // Every step the session takes replaces the document, and nothing else
        // does — so this fires once for each, whether it was an edit, an undo
        // or a redo. The stacks are already updated by the time it arrives:
        // the session sets `document` last.
        observer = session.$document.dropFirst().sink { [weak self] _ in
            self?.record()
        }
    }

    private func record() {
        guard session.canUndo || session.canRedo else {
            // Nothing left to step to in either direction: the history has been
            // cleared, and an action left registered here would offer a step
            // the session would refuse to take.
            manager.removeAllActions()
            return
        }
        manager.registerUndo(withTarget: self) { bridge in
            MainActor.assumeIsolated { bridge.step() }
        }
    }

    /// Which way to step is decided by the manager, not by us: an action taken
    /// off the redo stack is a redo, and everything else is an undo.
    private func step() {
        if manager.isRedoing {
            session.redo()
        } else {
            session.undo()
        }
    }
}

/// Holds the PDF view, the editing overlay, and — while a line is being edited
/// — the field the caret sits in.
final class PDFEditingCanvas: NSView {
    /// What new text is set at on a page with no text of its own to match —
    /// a scan, an empty form — and the face it is set in when the format bar
    /// has not been used yet.
    private static let defaultTextSize: CGFloat = 12
    private static let defaultTextFace = "Helvetica"

    let pdfView = PDFMarkupView()
    let overlay = PDFRunOverlayView()
    weak var session: PDFEditSession? {
        // Built here rather than on first use: the bridge learns about an edit
        // by watching the session, and one created after the first edit would
        // have missed it. By the time anything can be edited, the canvas
        // showing it exists.
        didSet { if let session { PDFUndoBridge.prepare(for: session) } }
    }

    /// The Edit menu's Undo, for the page on screen.
    ///
    /// `NSResponder.undoManager` walks up from the first responder, so putting
    /// the session's manager here is what puts PDF undo in the Edit menu —
    /// under ⌘Z, with the stock item, and without an app-wide command that
    /// would take ⌘Z off every text view in the app.
    override var undoManager: UndoManager? {
        guard let session else { return super.undoManager }
        return PDFUndoBridge.manager(for: session)
    }
    /// Shared with the bar above, which is where the markup colour is picked.
    /// Reached by the page's own menu as well, which has nothing else to ask.
    weak var chrome: PDFChromeState?

    /// Shared with the format bar in the strip below, which is where the font,
    /// size, and colour controls live.
    var state = PDFInlineEditState()

    private var editor: PDFInlineTextView?
    private var editingBlock: PDFTextBlock?
    /// How that paragraph's runs are shown, which takes measuring each of them
    /// and doesn't change while it is open.
    private var looks: PDFStyledPreview.Looks?
    /// The paragraph laid out as it would be written this moment. What is on
    /// screen is put where this puts it.
    private var layoutNow: PDFParagraphSetter?
    /// The page with the paragraph taken off it, under the field.
    private let backdrop = PDFBackdropView()
    /// The box drawn on the page for new text, in page coordinates, when what
    /// is open is not a paragraph the page already had.
    ///
    /// The box is kept rather than the frame it stands for, because the frame
    /// depends on the size in the format bar: a box is the same box whatever is
    /// typed into it, and the first baseline inside it moves as the size does.
    private var placingBox: CGRect?
    /// The page that box was drawn on.
    ///
    /// A box is not a selection, so nothing tears the field down when the page
    /// in view changes under it — and a document can be scrolled with the caret
    /// still in the box. The box, the paper behind it, and the write all have
    /// to go on meaning the page it was drawn on rather than the one that has
    /// since scrolled into view.
    private var placingPage: Int?
    /// The paper behind the paragraph being edited. Measuring it means
    /// rendering a strip of the page, which is far too much work to repeat on a
    /// keystroke.
    private var editingPaper: NSColor = .white
    /// Catches the click that would otherwise only dismiss the editor, so
    /// clicking another paragraph commits this one and opens that one in a
    /// single click rather than being swallowed by the editor losing focus.
    private var clickMonitor: Any?
    /// The little window a sticky note is typed into, while one is open.
    private var notePopover: NSPopover?
    /// The box a form field's value is typed into, while one is open, and which
    /// field and widget it belongs to.
    private var formEditor: PDFFormFieldEditor?
    private var formField: PDFFormReader.Field?
    private var formWidget = 0
    /// Watches for the window becoming key again, so an edit left open while
    /// the user was in another app is still what the keyboard is talking to
    /// when they come back. Without it the caret returns to nothing and the
    /// next keystroke goes to whichever control the window restored focus to —
    /// which, for a bar with a default button on it, means the edit can be
    /// finished by a space bar.
    private var keyObserver: Any?
    /// Restyling rewrites the text storage's attributes, and a text view can
    /// answer that by reporting a change. Without this the two call each other
    /// until the stack runs out.
    private var isRestyling = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Since macOS 14 a layer-backed view paints outside its own bounds
        // unless told not to, and SwiftUI backs everything it hosts. Without
        // this the outlines and the field spill past the bottom of the page
        // view and onto the controls underneath.
        clipsToBounds = true
        pdfView.autoresizingMask = [.width, .height]
        overlay.autoresizingMask = [.width, .height]
        addSubview(pdfView)
        addSubview(backdrop, positioned: .above, relativeTo: pdfView)
        addSubview(overlay, positioned: .above, relativeTo: backdrop)
        overlay.pdfView = pdfView
        overlay.watchScrolling { [weak self] in
            self?.repositionEditing()
            self?.settleAfterScrolling()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        pdfView.frame = bounds
        overlay.frame = bounds
        repositionEditing()
    }

    // MARK: Editing lifecycle

    /// Brings the editor and format bar into line with the session's selection
    /// — opening them on a fresh paragraph, moving them to another, or tearing
    /// them down when nothing is selected.
    func syncEditing() {
        guard let session, session.isEditing else {
            teardownEditor()
            return
        }
        // A box being typed into is not a selection, and nothing on the page
        // stands for it, so the sync that follows the selection leaves it be.
        guard placingBox == nil else {
            attachState()
            repositionEditing()
            return
        }
        guard let block = session.selection else {
            teardownEditor()
            return
        }
        guard editingBlock?.id != block.id else {
            attachState()
            repositionEditing()
            return
        }
        openEditor(for: block, session: session)
    }

    private func openEditor(for block: PDFTextBlock, session: PDFEditSession) {
        teardownEditor()
        editingBlock = block
        editingPaper = pdfView.document?.page(at: overlay.pageIndex)
            .map { PDFPageColor.background(around: block.bounds, textSize: block.renderedSize, page: $0) }
            ?? .white
        looks = PDFStyledPreview.Looks(block)
        state.begin(block, suggestion: session.suggestedFont(for: block))
        if let page = pdfView.document?.page(at: overlay.pageIndex), page.rotation == 0 {
            backdrop.cleared = session.page(without: block)
            backdrop.pageIndex = overlay.pageIndex
            backdrop.box = pdfView.displayBox
            backdrop.paper = editingPaper
        }
        let marks = session.marks(on: block).compactMap { found in
            PDFStyledPreview.Mark(found.mark, height: found.height, size: block.renderedSize)
                .map { (found.characters, $0) }
        }
        openField(with: PDFStyledPreview.text(PDFStyledText(block), over: block, looks: looks, marks: marks))
    }

    /// Opens the field inside a box drawn on the page, for text the document
    /// does not have yet.
    ///
    /// The same field, the same format bar, and the same keys as retyping a
    /// paragraph, because it is the same work: the only difference is that
    /// there is nothing underneath, so the size is the page's prevailing one
    /// and the face and the ink are the bar's own current pick rather than
    /// something read off the words being replaced.
    func beginPlacement(in box: CGRect, on page: Int) {
        guard let session, session.isEditing else { return }
        teardownEditor()
        // The page the box was drawn on. Everything below measures against
        // `overlay.pageIndex`, and the update that moves it there has not run.
        overlay.pageIndex = page
        placingBox = box
        placingPage = page

        state.beginPlacing(
            size: session.prevailingTextSize ?? Self.defaultTextSize,
            color: state.asPDFColor,
            suggestion: placementFont()
        )
        editingPaper = pdfView.document?.page(at: page)
            .map { PDFPageColor.background(around: box, textSize: state.size, page: $0) }
            ?? .white
        openField(with: NSAttributedString())
    }

    // MARK: Filling in the document's own form

    /// Stops PDFKit editing the document's form inside the view.
    ///
    /// `PDFView` has interactive form handling of its own, and what it edits is
    /// the `PDFDocument` in memory: not the bytes, not the undo stack, and
    /// nothing the save path would ever see. A field typed into that way looks
    /// filled in until the file is written, at which point it is blank.
    ///
    /// The overlay already takes the click while Fill Form is on. This is for
    /// the rest of the time, when it does not — the flag is set on the copy on
    /// screen rather than written into the file, so what it locks is PDFKit's
    /// editor and not the field.
    func lockFormWidgets() {
        guard session?.hasForm == true, let document = pdfView.document else { return }
        for index in 0 ..< document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations where annotation.widgetFieldType != nil {
                annotation.isReadOnly = true
            }
        }
    }

    /// Opens whatever control a form field asks for over the box it is drawn
    /// in.
    ///
    /// Every one of the four writes through the engine rather than through
    /// PDFKit. `PDFView` edits interactive forms itself, and what it edits is
    /// the `PDFDocument` in memory: not the bytes, not the undo stack, and not
    /// anything the save path would ever see. Harvesting its values back out at
    /// field exit would work until the moment two of them disagreed — and the
    /// one that disagreed silently is the one on screen. So the overlay takes
    /// the click before PDFKit sees it, and there is exactly one editor.
    ///
    /// A box and a button need no control at all: what was clicked *is* the
    /// answer, so they are written immediately.
    func beginFormEdit(_ field: PDFFormReader.Field, widget index: Int) {
        closeFormEditor()
        guard let session, field.isFillable, field.widgets.indices.contains(index) else { return }
        chrome?.focusedField = field.number
        formField = field
        formWidget = index
        let widget = field.widgets[index]

        switch field.kind {
        case .checkbox:
            session.setField(.state(widget.isOn ? nil : widget.onState), on: field)
        case .radio:
            // One field, many widgets: picking this one is picking its own
            // state, and the writer is what turns every other one off.
            session.setField(.state(widget.onState), on: field)
        case .combo, .list:
            showOptions(of: field, widget: widget)
        case .text:
            openFormField(field, widget: widget)
        case .signature, .pushButton:
            break
        }
    }

    /// A choice field's options, as a menu at the box.
    ///
    /// The display halves, not the export values: a form's `/Opt` very often
    /// pairs `(N)` with `(North)`, and a menu of the first halves is a menu of
    /// database codes.
    private func showOptions(of field: PDFFormReader.Field, widget: PDFFormReader.Widget) {
        guard let box = overlay.viewRect(widget.rect, onPage: widget.page) else { return }

        let menu = NSMenu()
        for option in field.options {
            let item = NSMenuItem(
                title: option.display, action: #selector(pickOption(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.export
            item.state = option.export == field.value ? .on : .off
            menu.addItem(item)
        }
        // A combo box may be typed into as well as picked from, and one with no
        // options at all is nothing but a box to type in.
        if field.isEditable || field.options.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(
                title: "Type a Value…", action: #selector(typeIntoField(_:)), keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: box.minX, y: box.minY), in: self)
    }

    @objc private func pickOption(_ sender: NSMenuItem) {
        guard let field = formField, let session,
              let export = sender.representedObject as? String, export != field.value
        else { return }
        session.setField(.text(export), on: field)
    }

    @objc private func typeIntoField(_ sender: NSMenuItem) {
        guard let field = formField, field.widgets.indices.contains(formWidget) else { return }
        openFormField(field, widget: field.widgets[formWidget])
    }

    /// Puts the field over the box with the caret at the end of what is in it.
    private func openFormField(_ field: PDFFormReader.Field, widget: PDFFormReader.Widget) {
        guard let box = overlay.viewRect(widget.rect, onPage: widget.page),
              box.width > 2, box.height > 2
        else { return }

        let view = PDFFormFieldEditor()
        view.takesLineBreaks = field.isMultiline
        view.string = field.value
        view.onCommit = { [weak self, weak view] in self?.commitFormEditor(view) }
        view.onCancel = { [weak self] in self?.closeFormEditor() }
        view.frame = box.insetBy(dx: 1, dy: 1)
        // Sized to the box rather than to the `/DA`, because the box is what is
        // on screen: the size the value will be *written* at is worked out from
        // the rectangle in page units, and matching it here would mean
        // repeating that arithmetic in view units on every scroll.
        view.font = .systemFont(ofSize: max(9, min(box.height * 0.62, 22)))
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        addSubview(view, positioned: .above, relativeTo: overlay)
        formEditor = view
        formField = field

        window?.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: (field.value as NSString).length, length: 0))
    }

    /// Writes what was typed, if it is different from what was there.
    ///
    /// A field closed without being changed writes nothing at all: every commit
    /// appends a revision to the file and a step to the undo stack, and tabbing
    /// through a form to check it must not leave forty of each behind.
    func commitFormEditor(_ asked: PDFFormFieldEditor? = nil) {
        // A field that has already been closed and replaced still has a
        // deferred commit of its own on the way: losing focus finishes a field,
        // and the click that took the focus was a click on the next box, which
        // committed and reopened before the run loop came back round. So a
        // commit names the field it is for, and one that is no longer what is
        // open is a commit that already happened. Nil means "whatever is open",
        // which is what the click itself asks for.
        guard let editor = formEditor, asked == nil || asked === editor,
              let field = formField, let session
        else { return }

        let text = editor.string
        closeFormEditor()
        guard text != field.value else { return }
        session.setField(.text(text), on: field)
    }

    /// Takes the field away without writing anything.
    ///
    /// Called on the way out of the mode and whenever the document is replaced
    /// under it: what is open was opened over a box of a file that is gone, and
    /// the field it names may no longer be reachable.
    func closeFormEditor() {
        formField = nil
        guard let editor = formEditor else { return }
        editor.isClosing = true
        formEditor = nil
        if window?.firstResponder === editor { window?.makeFirstResponder(self) }
        editor.removeFromSuperview()
    }

    /// Opens the little window a sticky note is typed into, where the click
    /// that placed it landed.
    ///
    /// The note is written when the window says so rather than as it is typed.
    /// A note is one annotation with one message in it, and writing on every
    /// keystroke would put a revision in the file per letter and a step on the
    /// undo stack to match.
    func composeNote(at point: CGPoint, on page: Int, from anchor: NSRect) {
        notePopover?.close()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PDFNoteComposer(
            color: chrome?.markupColor ?? PDFAnnotationWriter.noteYellow,
            onCancel: { [weak self] in self?.notePopover?.close() },
            onAdd: { [weak self] text in
                guard let self else { return }
                notePopover?.close()
                session?.addNote(text, at: point, on: page, color: chrome?.markupColor ?? PDFAnnotationWriter.noteYellow)
            }
        ))
        notePopover = popover
        popover.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
    }

    /// Puts the field on the page with the caret at the end of what is in it.
    private func openField(with text: NSAttributedString) {
        let view = PDFInlineTextView()
        view.textStorage?.setAttributedString(text)
        view.onChange = { [weak self] in self?.textChanged() }
        view.onCommit = { [weak self] in self?.commitEditing() }
        view.onCancel = { [weak self] in self?.cancelEditing() }
        view.onSelect = { [weak self] in self?.showSelectionStyle() }
        addSubview(view, positioned: .above, relativeTo: overlay)
        editor = view

        attachState()

        styleEditor()
        repositionEditing()
        window?.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: text.length, length: 0))

        installClickMonitor()
        watchWindowFocus()
    }

    /// Wires the bar in the strip below to the field up on the line.
    ///
    /// The bar drives font, size, and colour and its buttons finish the edit;
    /// the editor is what actually holds the text. They meet through the state
    /// they share — and this is re-run on every sync rather than only when a
    /// paragraph opens, so a state object replaced underneath us can't leave
    /// the bar's buttons doing nothing.
    private func attachState() {
        state.onCommit = { [weak self] in self?.commitEditing() }
        state.onCancel = { [weak self] in self?.cancelEditing() }
        state.onRestyle = { [weak self] in self?.restyle() }
    }

    /// Puts away a box drawn for new text, for the document being replaced
    /// under it.
    ///
    /// A box is not a selection and nothing on the page stands for it, which is
    /// what lets the document be scrolled with the caret still inside it — the
    /// sync that follows the selection leaves it alone. A document *replaced*
    /// under it is the other thing entirely: the box is stated in the
    /// coordinates of a page of a file that is gone, and the index it was drawn
    /// on may now be a different page altogether, so a Return after a delete or
    /// a reorder would write the text onto the wrong one.
    func abandonPlacement() {
        guard placingBox != nil else { return }
        teardownEditor()
    }

    /// Whether a paragraph is open, which keeps the document on its page.
    var isHoldingPage: Bool { editingBlock != nil }

    private var settling: DispatchWorkItem?

    /// Finishes with a paragraph that has been scrolled out of sight, once the
    /// scrolling is over.
    ///
    /// Finishes rather than drops: scrolling away isn't saying no to what was
    /// typed, any more than clicking away is. And afterwards rather than at
    /// once, because writing it replaces the document, and doing that under a
    /// moving page stops it dead.
    private func settleAfterScrolling() {
        settling?.cancel()
        guard editingBlock != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, editingBlock != nil, let editor, !editor.frame.intersects(bounds) else { return }
            commitEditing()
        }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Lets the session know which page is being looked at, where an open
    /// paragraph has kept it on another.
    private func followPage() {
        guard let session, let page = pdfView.currentPage, let index = pdfView.document?.index(for: page),
              index != NSNotFound, index != session.pageIndex
        else { return }
        session.showPage(index)
    }

    /// Abandons whatever is open. A paragraph goes back to being selected by
    /// nothing; a box drawn for new text goes away with the field, since
    /// nothing on the page stands for it until something has been written.
    private func cancelEditing() {
        guard placingBox == nil else {
            teardownEditor()
            return
        }
        editingBlock = nil
        session?.selection = nil
        followPage()
    }

    private func teardownEditor() {
        removeClickMonitor()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        state.detach()
        // An editor removed while it is still first responder leaves the
        // window pointing at a view that is no longer in the hierarchy.
        if let editor, window?.firstResponder === editor { window?.makeFirstResponder(self) }
        editor?.removeFromSuperview()
        editor = nil
        editingBlock = nil
        looks = nil
        layoutNow = nil
        backdrop.clear()
        overlay.displaced = nil
        placingBox = nil
        placingPage = nil
    }

    /// The typed text has to reach the format bar, which says from it how many
    /// lines the paragraph has grown to, and whether anything in it has to be
    /// set in a font the page hasn't got.
    private func textChanged() {
        state.text = editor?.string ?? ""
        styleEditor()
    }

    /// Lays the paragraph out as it stands.
    private func refreshLayout() {
        guard let session, let block = editingBlock, let text = styledText else {
            layoutNow = nil
            return
        }
        layoutNow = session.layout(of: text, in: block, frame: reframed(block, dragged: nil))
        noteStandIns()
    }

    private func noteStandIns() {
        let found = layoutNow?.standIns ?? []
        // Only when it differs: publishing on every keystroke would lay the bar
        // out again for each letter typed.
        guard !found.elementsEqual(state.standIns, by: ==) else { return }
        state.standIns = found
    }

    /// The open paragraph as it stands, with what each character is set like.
    private var styledText: PDFStyledText? {
        guard let block = editingBlock, let storage = editor?.textStorage else { return nil }
        return PDFStyledPreview.styled(storage, over: block)
    }

    /// The characters the bar is about: the ones selected, or all of them.
    private func styledRange(of text: PDFStyledText) -> (characters: Range<Int>, isSelection: Bool) {
        guard let editor else { return (0 ..< 0, false) }
        let selected = PDFStyledPreview.characters(editor.selectedRange(), in: editor.string)
        let whole = text.elements.indices
        return selected.isEmpty || selected == whole ? (whole, false) : (selected, true)
    }

    /// Puts the bar to the style of what has just been selected.
    private func showSelectionStyle() {
        guard !isRestyling, let block = editingBlock, let text = styledText, !text.elements.isEmpty else { return }
        let (range, isSelection) = styledRange(of: text)
        guard isSelection || state.isOnSelection else { return }

        let lead = text.leadingRun(in: range)
        let run = block.allRuns[lead]
        let change = text.elements[range].first { $0.run == lead }?.change ?? PDFStyleChange()
        let suggestion = change.font ?? PDFFontEmbedder.closestMatch(
            to: change.reusing ?? run.font, among: PDFFontEmbedder.availableFonts()
        )
        state.show(.init(
            useOriginalFont: !change.changesFace,
            documentFontResource: change.reusing?.resourceName,
            family: suggestion?.familyName ?? "", style: suggestion?.displayName ?? "",
            size: change.size ?? run.renderedSize, color: change.color ?? run.color
        ), onSelection: isSelection)
    }

    /// Does what the bar has just been asked for, to the characters it is about.
    ///
    /// Only the control that moved. The bar shows one style for a stretch that
    /// may have several, and applying all of it because its colour was changed
    /// would flatten the rest.
    private func restyle() {
        guard let editor, let block = editingBlock, let session, var text = styledText else {
            styleEditor()
            return
        }
        let wanted = state.controls, was = state.shown
        guard wanted != was else {
            // An alignment, which is the paragraph's and not its characters'.
            styleEditor()
            return
        }
        let (range, _) = styledRange(of: text)
        let installed = PDFFontEmbedder.availableFonts()

        let facesMoved = wanted.useOriginalFont != was.useOriginalFont || wanted.family != was.family
            || wanted.style != was.style || wanted.documentFontResource != was.documentFontResource
        if facesMoved, wanted.useOriginalFont {
            text.restoreFace(range)
        } else if facesMoved {
            let reusing = wanted.documentFontResource.flatMap { key in
                session.reusableFonts(for: text.string, in: block).first { $0.resourceName == key }
            }
            let choice = installed.first { $0.displayName == wanted.style }
                ?? installed.first { $0.familyName == wanted.family }
            text.restyle(
                range, of: block, font: reusing == nil ? choice : nil, reusing: reusing, among: installed
            )
        }
        if abs(wanted.size - was.size) > 0.005, wanted.size >= 1 { text.restyle(range, of: block, size: wanted.size) }
        if !wanted.color.matches(was.color) { text.restyle(range, of: block, color: wanted.color) }
        state.settle()

        isRestyling = true
        let selection = editor.selectedRange()
        // Through the view's own change calls, so ⌘Z takes a colour back off
        // the way it takes a word back out.
        let whole = NSRange(location: 0, length: (editor.string as NSString).length)
        if editor.shouldChangeText(in: whole, replacementString: nil) {
            var offset = 0
            for element in text.elements {
                let range = NSRange(location: offset, length: element.character.utf16.count)
                // What only the page knows about it, it goes on knowing.
                var record = PDFStyledPreview.record(run: element.run, change: element.change)
                for key in PDFStyledPreview.pageKeys {
                    record[key] = editor.textStorage?.attribute(key, at: offset, effectiveRange: nil)
                }
                editor.textStorage?.setAttributes(record, range: range)
                offset += range.length
            }
        }
        editor.setSelectedRange(selection)
        isRestyling = false
        styleEditor()
    }

    /// A click on the page while a field is open is caught here rather than left
    /// to AppKit, which would spend it on dismissing the field and never pass it
    /// on. So the one click both commits what's open and opens whatever line it
    /// landed on — the behaviour of editing a document, where moving to the next
    /// line is a single motion.
    ///
    /// Clicks on the editor itself, or anywhere outside the page — the format
    /// bar in the strip below, the toolbar, the controls — are left entirely
    /// alone.
    private func installClickMonitor() {
        removeClickMonitor()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleClickWhileEditing(event) ?? event
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    private func watchWindowFocus() {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        guard let window else { return }
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            guard let self, let editor, window.firstResponder !== editor else { return }
            window.makeFirstResponder(editor)
        }
    }

    private func handleClickWhileEditing(_ event: NSEvent) -> NSEvent? {
        guard editor != nil, let window, event.window == window else { return event }

        let point = convert(event.locationInWindow, from: nil)
        // Not on the page at all — a control somewhere else — so let it behave
        // normally and end the edit the way any click outside a field would.
        guard bounds.contains(point) else { return event }
        // A tool is armed, so this press belongs to the overlay: it draws the
        // box, leaves the mark, or puts the signature down, and each of
        // `place`, `placeMark` and `placeSignature` commits whatever is open
        // before writing anything of its own. Spending it here instead would
        // leave a lit button and a crosshair promising something that never
        // appears.
        if overlay.isPlacingText || overlay.isCropping || overlay.tool != nil || overlay.markToPlace != nil
            || overlay.signature != nil {
            return event
        }
        // On the editor: its own to handle, so the caret can be moved by
        // clicking, and a selection dragged across the paragraph.
        if let editor, editor.frame.insetBy(dx: -1, dy: -1).contains(point) { return event }

        // On the paragraph's own frame — the band that moves it, the handles
        // that widen it — which is the overlay's to handle. Committing on the
        // way past would replace the paragraph the drag is about while the drag
        // is still holding it.
        if overlay.isOnSelectionFrame(overlay.convert(point, from: self)) { return event }

        // On the page, but not on the editor: commit this paragraph and select
        // whatever was clicked. The page geometry doesn't move when the document
        // is swapped for the edited one, so the point still resolves against the
        // reloaded model.
        let inPDF = convert(point, to: pdfView)
        commitEditing()
        if let page = pdfView.page(for: inPDF, nearest: true),
           let index = pdfView.document?.index(for: page) {
            if index != session?.pageIndex { session?.showPage(index) }
            session?.selection = session?.block(at: pdfView.convert(inPDF, to: page))
        } else {
            session?.selection = nil
        }
        return nil
    }

    /// Reads the editor and the format bar and writes the change into the file.
    ///
    /// It clears `editingBlock` before doing anything, so the two things that
    /// can both ask to commit at once — Return reaching the editor and the
    /// format bar's default button — don't apply the same edit twice, the second
    /// time against a paragraph the first has already replaced.
    ///
    /// `frame` is where a drag on the page has just left the paragraph. It
    /// arrives here rather than going straight to the session because the
    /// paragraph being dragged is usually the one being typed into, and the two
    /// halves of that are one edit: written separately, the first would replace
    /// the paragraph the second was still holding.
    func commitEditing(frame: PDFTextFrame? = nil) {
        guard let session, let editor else { return }

        // New text first: there is no paragraph behind it, and the selection
        // that would name one is nil the whole time the box is open.
        if let page = placingPage, let frame = editingFrame {
            let text = editor.string
            let choice = placementFont()
            let size = state.size
            let color = state.asPDFColor
            teardownEditor()
            session.insert(text, font: choice, size: size, color: color, in: frame, on: page)
            return
        }

        guard let block = editingBlock, let text = styledText else { return }
        let wanted = reframed(block, dragged: frame)
        editingBlock = nil
        session.commit(text, frame: wanted, to: block)
        followPage()
    }

    /// Moves, resizes, or re-aligns a paragraph on the page.
    ///
    /// A drag on the paragraph the caret is in goes through the commit that
    /// paragraph is already going to make, carrying the typing with it; a drag
    /// on any other one is a commit of its own text at its new frame, which is
    /// what leaves it saying exactly what it said before.
    func reframe(_ id: UUID, to frame: PDFTextFrame) {
        guard let session, session.isEditing else { return }
        guard editingBlock?.id != id else {
            commitEditing(frame: frame)
            return
        }
        guard let block = session.blocks.first(where: { $0.id == id }) else { return }
        session.commit(PDFStyledText(block), frame: frame, to: block)
    }

    /// The frame the open paragraph is written into: where a drag left it, set
    /// against the edge the bar is naming.
    ///
    /// Nil when that is within a hundredth of a point of the frame it already
    /// has, so an ordinary retype writes no move and a drag that wandered back
    /// to where it started writes nothing at all.
    private func reframed(_ block: PDFTextBlock, dragged: PDFTextFrame?) -> PDFTextFrame? {
        let wanted = wantedFrame(for: block, dragged: dragged)
        return wanted.matches(block.frame) ? nil : wanted
    }

    /// Where a paragraph is going, asked of the engine rather than worked out
    /// here.
    ///
    /// A drag says where; the bar says which edge; and the engine says how wide
    /// — a line of one that has outgrown itself, or been asked for an
    /// alignment, is given the column the page states. Asked here as well as at
    /// the commit so the field is laid out in that same column: what is typed
    /// breaks on screen where it will break in the file.
    private func wantedFrame(for block: PDFTextBlock, dragged: PDFTextFrame?) -> PDFTextFrame {
        var wanted = dragged ?? block.frame
        wanted.alignment = state.alignment
        guard let session else { return wanted }
        return session.frame(
            for: block, typing: styledText ?? PDFStyledText(block), dragged: wanted
        ) ?? wanted
    }

    /// The installed face new text is set in: whatever the format bar is
    /// naming, while that is still a face this machine has, and otherwise the
    /// one every PDF reader already knows.
    ///
    /// Nothing of the document's own is offered for it. A `/Font` the page
    /// carries is nearly always a subset holding only the characters that page
    /// already used, so a box typed into from scratch would refuse most of what
    /// was typed — an embedded face is the honest starting point.
    private func placementFont() -> PDFFontEmbedder.Choice? {
        let installed = PDFFontEmbedder.availableFonts()
        return installed.first { $0.displayName == state.style }
            ?? installed.first { $0.familyName == state.family }
            ?? installed.first { $0.postScriptName == Self.defaultTextFace }
            ?? installed.first
    }

    // MARK: Geometry

    /// Puts the editor over the paragraph, and follows the page as it scrolls
    /// or scales.
    ///
    /// Two things are matched rather than approximated. The width is the
    /// column's own width, so the text breaks on screen where it will break in
    /// the file. And the view is placed by its *first baseline* rather than its
    /// top edge, because the baseline is what has to sit on the page's baseline
    /// — line up the boxes instead and the typed text floats a little above or
    /// below the words it is replacing, which is exactly the sort of wrongness
    /// that is obvious and hard to name.
    func repositionEditing() {
        repositionFormEditor()
        guard let editor, let page = pdfView.document?.page(at: editingPageIndex) else { return }
        // Written, and about to be put away. Laid out again now it would be
        // laid over the page it has just become part of.
        guard editingBlock != nil || placingBox != nil else { return }
        if let layoutNow, let lines = layoutNow.shown {
            place(editor, on: lines, of: layoutNow, page: page)
            return
        }
        editor.place([], ascent: 0)
        backdrop.isHidden = true
        overlay.displaced = nil
        editor.drawsBackground = true
        guard let frame = editingFrame else { return }

        // The frame is already in page units, so only the zoom is left to
        // apply.
        let zoom = pdfView.scaleFactor
        // And a point, because the column is exactly as wide as its longest
        // line and a rounding error either way would break that line.
        let width = max(24, frame.width * zoom + 1)

        editor.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)

        // The frame's origin is the body's left edge on the first baseline,
        // which is exactly the corner the editor has to line up with.
        let corner = convert(pdfView.convert(frame.origin, from: page), from: pdfView)
        let baseline = corner
        let left = corner.x

        // Measured after the container is sized, because both depend on where
        // the text breaks.
        let height = max(editor.usedHeight, editor.font?.pointSize ?? 12)

        editor.frame = NSRect(
            x: left,
            y: baseline.y + editor.firstBaselineOffset - height,
            width: width,
            height: height
        )
    }

    /// Whether a line the paragraph didn't have before is on top of another
    /// paragraph.
    private var isOverNeighbour: Bool {
        guard let session, let layoutNow, let lines = layoutNow.shown else { return false }
        let block = layoutNow.block, size = block.renderedSize
        return lines.dropFirst(block.lines.count).contains { line in
            let box = CGRect(x: line.origin.x, y: line.origin.y, width: max(1, line.width), height: size * 0.6)
            return session.blocks.contains { other in
                other.id != block.id && other.lines.contains { $0.bounds.insetBy(dx: 0, dy: size * 0.15).intersects(box) }
            }
        }
    }

    /// Puts every line of the field where the page will have it.
    private func place(
        _ editor: PDFInlineTextView, on lines: [PDFParagraphSetter.Shown], of layout: PDFParagraphSetter, page: PDFPage
    ) {
        let zoom = pdfView.scaleFactor
        let block = layout.block
        let left = lines.map(\.origin.x).min() ?? block.penLeft
        let right = lines.map { $0.origin.x + $0.width }.max() ?? block.penRight
        guard let first = lines.first, let last = lines.last else { return }

        // Tall enough for the tallest thing in the first line to be drawn.
        let size = layout.pieceSizes.max() ?? block.renderedSize
        let ascent = (size * 1.1 * zoom).rounded(.up)
        let leading = max(layout.frame.leading, block.renderedSize)

        // The lines say where text goes. This only says what is in view of it.
        let extent = NSSize(width: max(24, (right - left) * zoom + 6), height: CGFloat.greatestFiniteMagnitude)
        if editor.textContainer?.containerSize != extent { editor.textContainer?.containerSize = extent }

        // Counted in characters by the engine and in UTF-16 by AppKit.
        var offsets = [0]
        for character in editor.string { offsets.append(offsets[offsets.count - 1] + character.utf16.count) }
        editor.place(lines.enumerated().map { index, line in
            let next = index + 1 < lines.count ? line.origin.y - lines[index + 1].origin.y : leading
            return PDFInlineTextView.Line(
                start: offsets[min(line.characters.lowerBound, offsets.count - 1)],
                x: (line.origin.x - left) * zoom,
                // Room for what is on it and not for the word after. A
                // stretched line is stretched to exactly its width.
                width: line.isStretched
                    ? line.width * zoom + 0.5
                    : min(line.width + max(line.slack, 0.5), line.width + 2000) * zoom,
                top: (first.origin.y - line.origin.y) * zoom, height: max(1, next * zoom)
            )
        }, ascent: ascent)
        editor.drawsBackground = !backdrop.isReady

        let corner = convert(pdfView.convert(first.origin, from: page), from: pdfView)
        let depth = (first.origin.y - last.origin.y) * zoom
        let tails = (size * 0.35 * zoom).rounded(.up)
        editor.frame = NSRect(
            x: convert(pdfView.convert(CGPoint(x: left, y: first.origin.y), from: page), from: pdfView).x,
            y: corner.y - depth - tails,
            // The caret at the end of a line has to have somewhere to be.
            width: extent.width,
            height: ascent + depth + tails
        )

        // Under it, the page without the paragraph, and whatever has to make
        // way for it already out of the way.
        let flow = session?.flow(after: layout)
        overlay.displaced = flow.map { (Set($0.blocks.map(\.id)), $0.drop) }
        guard backdrop.isReady else { return }
        var area = block.bounds.insetBy(dx: -block.renderedSize * 0.3, dy: -block.renderedSize * 0.2)
        for box in block.lines.map(\.bounds) { area = area.union(box) }
        if let flow { area = area.union(flow.band).union(flow.band.offsetBy(dx: 0, dy: -flow.drop)) }
        area = area.intersection(page.bounds(for: pdfView.displayBox))
        backdrop.show(area, moving: flow.map { ($0.band, $0.drop) }, zoom: zoom)
        backdrop.frame = convert(pdfView.convert(area, from: page), from: pdfView)
        backdrop.isHidden = false
    }

    /// Keeps the box a form field is typed into over the widget it belongs to
    /// as the page scrolls and scales under it.
    private func repositionFormEditor() {
        guard let editor = formEditor, let field = formField,
              field.widgets.indices.contains(formWidget)
        else { return }
        let widget = field.widgets[formWidget]
        guard let box = overlay.viewRect(widget.rect, onPage: widget.page) else { return }
        editor.frame = box.insetBy(dx: 1, dy: 1)
        editor.textContainer?.containerSize = NSSize(
            width: editor.frame.width, height: CGFloat.greatestFiniteMagnitude
        )
    }

    /// The frame the field is laid out in and the commit will write to,
    /// whichever kind of edit is open.
    ///
    /// A paragraph's is the column it is going into; a box drawn on the page is
    /// turned into one against the size in the format bar, so changing that
    /// size moves the first baseline down inside the box the user drew rather
    /// than leaving the text hanging out of the top of it.
    private var editingFrame: PDFTextFrame? {
        // Set against the edge the bar is naming rather than the one the
        // paragraph arrived with, so re-aligning shows under the caret before
        // anything is written — and in the column the commit will use, so a
        // sentence typed into a heading wraps on screen as it will on the page.
        if let editingBlock { return wantedFrame(for: editingBlock, dragged: nil) }
        guard let placingBox, let page = pdfView.document?.page(at: editingPageIndex) else { return nil }
        return PDFTextFrame.drawn(
            in: placingBox,
            on: page.bounds(for: pdfView.displayBox),
            size: state.size,
            ascent: placementFont().flatMap { NSFont(name: $0.postScriptName, size: 1)?.ascender },
            alignment: state.alignment
        )
    }

    /// The page whatever is open belongs to: the one a box was drawn on, or
    /// the one in view for a paragraph — which is the same thing, since a
    /// paragraph's field is torn down the moment the page changes under it.
    private var editingPageIndex: Int { placingPage ?? overlay.pageIndex }

    /// The page's own rectangle, in this view's coordinates.
    private func pageBox(for page: PDFPage) -> NSRect {
        convert(pdfView.convert(page.bounds(for: pdfView.displayBox), from: page), from: pdfView)
    }

    /// Matches the editor's font, size, colour, leading, and indent to what will
    /// be written, and keeps its background the colour of the paper it covers.
    private func styleEditor() {
        guard let editor, let frame = editingFrame, !isRestyling else { return }
        isRestyling = true
        defer { isRestyling = false }

        // The page's own leading, so the typed lines land on the baselines the
        // rewrite will place them at rather than on the font's default spacing.
        let style = NSMutableParagraphStyle()
        let leading = frame.leading * pdfView.scaleFactor
        if leading > 1 {
            style.minimumLineHeight = leading
            style.maximumLineHeight = leading
        }
        style.firstLineHeadIndent = max(0, frame.firstLineIndent * pdfView.scaleFactor)
        style.lineBreakMode = .byWordWrapping
        style.alignment = switch frame.alignment {
        case .left: .left
        case .centred: .center
        case .right: .right
        case .justified: .justified
        }

        // Measured after the text has settled and before it is dressed, since
        // how it is spaced depends on whether there is a layout to match.
        refreshLayout()
        if let shown = layoutNow?.shown {
            // Where each line goes is said line by line. A paragraph style on
            // top of that would indent the indent.
            style.minimumLineHeight = 0
            style.maximumLineHeight = 0
            style.firstLineHeadIndent = 0
            style.alignment = shown.contains(where: \.isStretched) ? .justified : .left
        }

        editor.backgroundColor = editingPaper
        editor.defaultParagraphStyle = style
        let selection = editor.selectedRange()
        // What the next letter will take after, asked before the text is
        // dressed: with a word selected, that is the word being typed over.
        var typing = editor.typingAttributes
        if let block = editingBlock, let looks, let storage = editor.textStorage {
            PDFStyledPreview.dress(storage, as: block, looks: looks, paragraph: style, zoom: pdfView.scaleFactor)
            let own = PDFStyledPreview.style(in: typing, of: block)
            let mark = typing[PDFStyledPreview.markKey]
            typing = PDFStyledPreview.record(run: own.run, change: own.change)
            typing[PDFStyledPreview.markKey] = mark
            typing.merge(looks.attributes(run: own.run, change: own.change, zoom: pdfView.scaleFactor)) { $1 }
        } else {
            // New text, which is all one style: the bar's.
            let size = max(1, state.size * pdfView.scaleFactor)
            typing = [
                .font: NSFont(name: placementFont()?.postScriptName ?? state.family, size: size)
                    ?? .systemFont(ofSize: size),
                .foregroundColor: NSColor(state.color),
            ]
            editor.textStorage?.setAttributes(
                typing.merging([.paragraphStyle: style]) { $1 },
                range: NSRange(location: 0, length: editor.textStorage?.length ?? 0)
            )
        }
        typing[.paragraphStyle] = style
        editor.setSelectedRange(selection)
        editor.typingAttributes = typing

        // Counted only once the column has been sized, because how many lines
        // the text takes is entirely a question of how wide it is allowed to be.
        repositionEditing()
        state.lineCount = layoutNow?.lines.count ?? editor.displayedLineCount
        let isMakingRoom = overlay.displaced != nil
        if state.isMakingRoom != isMakingRoom { state.isMakingRoom = isMakingRoom }
        let isOverlapping = !isMakingRoom && isOverNeighbour
        if state.isOverlapping != isOverlapping { state.isOverlapping = isOverlapping }
    }
}

/// What is behind a paragraph that is being typed into.
///
/// The paragraph is still on the page while it is edited: nothing is written
/// until it is finished. Covering it with a patch the colour of the paper hid it
/// only as long as the new text took up exactly the room of the old. This is the
/// page itself, drawn without the paragraph, so there is nothing to show through
/// and whatever was behind the words — a tint, a rule, the tail of a letter from
/// the line above — is still there.
final class PDFBackdropView: NSView {
    var cleared: PDFDocument?
    var pageIndex = 0
    var box = PDFDisplayBox.cropBox
    var paper = NSColor.white
    var isReady: Bool { cleared?.page(at: pageIndex) != nil }

    private var area = CGRect.null
    private var moving: (band: CGRect, drop: CGFloat)?
    private var zoom: CGFloat = 1

    /// Only ever looked at. The page underneath it is what is clicked on.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ area: CGRect, moving: (band: CGRect, drop: CGFloat)?, zoom: CGFloat) {
        guard area != self.area || zoom != self.zoom || moving?.drop != self.moving?.drop
            || moving?.band != self.moving?.band
        else { return }
        self.area = area
        self.moving = moving
        self.zoom = zoom
        needsDisplay = true
    }

    func clear() {
        cleared = nil
        area = .null
        moving = nil
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let page = cleared?.page(at: pageIndex), !area.isNull, area.width > 0, area.height > 0,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // Page coordinates from here on.
        context.scaleBy(x: bounds.width / area.width, y: bounds.height / area.height)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.clip(to: area)

        guard let moving else {
            draw(page, in: context)
            return
        }
        // Everything but the part that moves, then that part where it is going.
        // What it leaves behind is bare paper.
        context.saveGState()
        context.addRect(area)
        context.addRect(moving.band)
        context.clip(using: .evenOdd)
        draw(page, in: context)
        context.restoreGState()
        context.setFillColor(paper.cgColor)
        context.fill(moving.band)

        context.clip(to: moving.band.offsetBy(dx: 0, dy: -moving.drop))
        context.translateBy(x: 0, y: -moving.drop)
        draw(page, in: context)
    }

    private func draw(_ page: PDFPage, in context: CGContext) {
        context.setFillColor(.white)
        context.fill(page.bounds(for: box))
        // It puts the corner of the box it is given at the origin.
        let corner = page.bounds(for: box).origin
        context.saveGState()
        context.translateBy(x: corner.x, y: corner.y)
        page.draw(with: box, to: context)
        context.restoreGState()
    }
}

extension PDFView {
    /// Scrolls or zooms for something laid over the page.
    ///
    /// Asking the view itself does nothing. What scrolls is a scroll view it
    /// keeps inside, and an event only gets there by landing on the page and
    /// being passed up — which is what everything on top of the page stops it
    /// doing. So it is handed to the page's own scroll view directly.
    func pass(_ event: NSEvent) {
        if event.type == .magnify {
            zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
        } else {
            scroller?.scrollWheel(with: event)
        }
    }

    /// Makes the page bigger or smaller, and keeps what is under a point under
    /// it. A pinch is watched for by the view itself, over its own page and
    /// nothing else, so over anything on top of the page it has to be done.
    func zoom(by factor: CGFloat, at point: NSPoint) {
        guard factor > 0, abs(factor - 1) > 0.0001, let page = page(for: point, nearest: true) else { return }
        let held = convert(point, to: page)
        autoScales = false
        scaleFactor = min(max(scaleFactor * factor, minScaleFactor), maxScaleFactor)
        guard let scroller, let documentView else { return }
        layoutDocumentView()
        let now = documentView.convert(convert(held, from: page), from: self), wanted = documentView.convert(point, from: self)
        let clip = scroller.contentView
        clip.scroll(to: clip.constrainBoundsRect(
            clip.bounds.offsetBy(dx: now.x - wanted.x, dy: now.y - wanted.y)
        ).origin)
        scroller.reflectScrolledClipView(clip)
    }

    private var scroller: NSScrollView? {
        var queue = subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scroll = view as? NSScrollView { return scroll }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// The PDF view, with the three text markups on the menu a right-click opens.
///
/// Everything else in this file reaches the page through the overlay, which is
/// not there at all while Edit Text is off — and marking up is done with the
/// text selected, which is a thing you can only do while it is off. So this is
/// the one gesture that has to be taken on the PDF view itself.
final class PDFMarkupView: PDFView {
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, let canvas = superview as? PDFEditingCanvas,
              canvas.session?.canEdit == true,
              let selection = currentSelection, !(selection.string ?? "").isEmpty
        else { return menu }

        menu.addItem(.separator())
        for (title, kind) in [
            ("Highlight", PDFAnnotationWriter.Kind.highlight),
            ("Underline", .underline),
            ("Strike Through", .strikeOut),
        ] {
            let item = NSMenuItem(title: title, action: #selector(markUp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            menu.addItem(item)
        }
        return menu
    }

    @objc private func markUp(_ sender: NSMenuItem) {
        guard let canvas = superview as? PDFEditingCanvas, let session = canvas.session,
              let raw = sender.representedObject as? String,
              let kind = PDFAnnotationWriter.Kind(rawValue: raw),
              let selection = currentSelection
        else { return }
        session.annotate(selection, as: kind, color: canvas.chrome?.markupColor
            ?? PDFAnnotationWriter.highlightYellow)
        clearSelection()
    }
}

/// The little window a sticky note is typed into before it goes into the file.
private struct PDFNoteComposer: View {
    let color: PDFColor
    let onCancel: () -> Void
    let onAdd: (String) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .background(Color(red: color.red, green: color.green, blue: color.blue).opacity(0.35))
                .focused($focused)
                .frame(width: 240, height: 100)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color(nsColor: .separatorColor))
                )

            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add Note") { onAdd(text) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(isEmpty)
            }
        }
        .padding(12)
        // The window opened because a click asked for it, so the caret belongs
        // in it rather than one click further on.
        .task { focused = true }
    }
}

/// Draws a box around every paragraph that can be edited, turns a click into a
/// point on the page, and turns a drag into a paragraph's new frame.
///
/// Three gestures share the one surface, and which of them a press turns out to
/// be is settled by where it lands and how far it travels. With the Add Text
/// tool armed the drag draws a box and nothing else is offered at all. Failing
/// that, a press on the selected paragraph's own frame — the border drawn
/// around it, the handles at its sides — moves it or sets its column's width;
/// and a press on any other paragraph opens it for typing if it stays put, or
/// moves it if it travels. A press on the text of the paragraph being edited
/// never reaches here: that one belongs to the caret, and the field over the
/// line has it.
final class PDFRunOverlayView: NSView {
    weak var pdfView: PDFView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var blocks: [PDFTextBlock] = []
    var selectedID: UUID?
    var pageIndex = 0
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            hovered = nil
            drag = nil
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    /// Whether a drag draws a box for new text rather than picking a paragraph.
    ///
    /// Spent on one box: the tool disarms itself the moment a box is finished,
    /// so the click after it goes back to picking paragraphs.
    var isPlacingText = false {
        didSet {
            guard isPlacingText != oldValue else { return }
            toolChanged()
        }
    }

    /// Whether a click on the page places a sticky note rather than picking a
    /// paragraph.
    ///
    /// Spent on one note, like the text tool, and put away by the same Escape.
    /// Unlike the text tool it does not belong to Edit Text: a document can be
    /// annotated without its text being touched, so this is the one thing that
    /// brings the overlay to life on its own.
    var isPlacingNote = false {
        didSet {
            guard isPlacingNote != oldValue else { return }
            toolChanged()
        }
    }

    /// Whether a drag on the page draws a crop.
    ///
    /// The one tool that is not spent on what it draws: the box it leaves is a
    /// proposal for the bar under the page to answer, so the mode stays armed
    /// until that bar or Escape puts it away.
    var isCropping = false {
        didSet {
            guard isCropping != oldValue else { return }
            toolChanged()
        }
    }

    /// The crop that has been drawn and not yet answered, in the coordinates of
    /// the page in view, or nil where the page in view is not the one it was
    /// drawn on.
    var cropBox: CGRect?

    /// Whether a click on one of the document's own form fields opens it.
    ///
    /// A mode rather than a tool: what is waiting on the click is every widget
    /// on the page at once, and a click anywhere else means nothing. It is also
    /// what keeps `PDFView` out of the way — PDFKit edits interactive forms
    /// itself, in the `PDFDocument` in memory, which is not the file and is not
    /// anything the save path would ever see. The overlay takes the click
    /// first, so there is only ever one editor and one place the value goes.
    var isFillingForm = false {
        didSet {
            guard isFillingForm != oldValue else { return }
            hoveredField = nil
            toolChanged()
        }
    }

    /// Whether every box that can be filled in is tinted.
    var highlightsFields = false

    /// The document's form, or nothing while no form is being filled in.
    /// Filtered to the page in view as it is drawn, since a field's widgets
    /// carry the page they are on.
    var formFields: [PDFFormReader.Field] = []

    /// Which field the bar is on, by object number.
    var focusedField: Int?

    /// Whichever one the pointer is over.
    private var hoveredField: Int?

    /// A box on a page to point at, and how much of the pointing is left.
    ///
    /// The one thing this view draws that no tool armed and no click asked for.
    /// Picking a comment in the column has to say *which* mark on the page it
    /// was, and a reviewed document carries a dozen within an inch of each
    /// other. It fades rather than staying: what it rings is already drawn on
    /// the page, so it is an answer to "where", not a selection.
    private var pulsed: (box: CGRect, page: Int)?
    private var pulseLeft: CGFloat = 0
    private var pulseTimer: Timer?

    /// How long the ring lasts, and how often it is redrawn on the way down.
    private static let pulseSeconds: CGFloat = 1.4
    private static let pulseTick = 1.0 / 30.0

    /// Rings a rectangle of a page, in that page's own coordinates.
    func pulse(_ box: CGRect, onPage index: Int) {
        pulseTimer?.invalidate()
        pulsed = (box, index)
        pulseLeft = 1
        needsDisplay = true

        let step = CGFloat(Self.pulseTick) / Self.pulseSeconds
        pulseTimer = Timer.scheduledTimer(
            withTimeInterval: Self.pulseTick, repeats: true
        ) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            pulseLeft -= step
            if pulseLeft <= 0 {
                pulseLeft = 0
                pulsed = nil
                timer.invalidate()
                pulseTimer = nil
            }
            needsDisplay = true
        }
    }

    /// The pen, shape or marker every drag belongs to while it's in hand.
    var tool: PDFTool? {
        didSet {
            guard tool != oldValue else { return }
            stroke = []
            toolChanged()
        }
    }

    var toolColor = NSColor.systemRed
    /// In points on the page.
    var toolWidth: CGFloat = 2
    var redactions: [Int: [CGRect]] = [:]
    /// The line being drawn, in this view's coordinates.
    private var stroke: [NSPoint] = []

    enum PictureEvent {
        case picked(Int?)
        case moved(Int, CGRect)
        case deleted
    }

    /// The pictures on the page in view that can be moved, while it's being
    /// edited.
    var pictures: [PDFImagePlacer.Placement] = []
    var selectedPicture: Int? {
        didSet {
            guard selectedPicture != oldValue else { return }
            pictureDrag = nil
            if selectedPicture != nil || isArmed { watchForEscape() } else { stopWatchingForEscape() }
        }
    }

    /// A press on a picture, by its middle or one of its corners.
    private struct PictureDrag {
        let id: Int
        /// The corner that has to stay where it is, or `nil` for a move.
        let anchor: NSPoint?
        let box: NSRect
        let from: NSPoint
        var to: NSPoint
        var isStretching = false
        var travelled: Bool { hypot(to.x - from.x, to.y - from.y) > PDFRunOverlayView.dragSlop }

        /// Where it would land.
        var target: NSRect {
            guard let anchor else { return box.offsetBy(dx: to.x - from.x, dy: to.y - from.y) }
            var width = to.x - anchor.x, height = to.y - anchor.y
            if !isStretching, box.width > 0, box.height > 0 {
                let scale = max(abs(width) / box.width, abs(height) / box.height)
                width = (width < 0 ? -1 : 1) * box.width * scale
                height = (height < 0 ? -1 : 1) * box.height * scale
            }
            return NSRect(x: anchor.x, y: anchor.y, width: width, height: height).standardized
        }
    }

    private var pictureDrag: PictureDrag?

    /// The mark a click on the page leaves, or nil where a click goes on
    /// meaning whatever it otherwise means.
    ///
    /// The one tool here that is not spent on what it leaves and does not have
    /// to be. A form is filled in with a run of ticks, and the bar under the
    /// page names the armed mark the whole time it is armed — which is the
    /// difference: a tool nothing on screen accounts for has to put itself away
    /// afterwards, or it is waiting invisibly for a click nobody meant for it.
    var markToPlace: PDFMarkWriter.Mark? {
        didSet {
            guard markToPlace != oldValue else { return }
            toolChanged()
        }
    }

    /// The shape of the signature a click on the page would place, or nil where
    /// a click goes on meaning whatever it otherwise means.
    ///
    /// The shape and not the picture, because the only thing the overlay does
    /// with a signature is say where it would land. It is the one tool here
    /// that draws that before the click rather than after: a signature is a
    /// quarter of the page wide and cannot be moved once it is down, so a click
    /// aimed by eye at a line an inch below is a revision to undo.
    var signature: CGSize? {
        didSet {
            guard signature != oldValue else { return }
            toolChanged()
        }
    }

    /// Whether some tool is waiting on what the next drag or click does, which
    /// is the whole of what Escape is being watched for.
    private var isArmed: Bool {
        isPlacingText || isPlacingNote || isCropping || markToPlace != nil || signature != nil
            || isFillingForm || tool != nil
    }

    /// One tool armed or put away. Whatever was half-done under the pointer
    /// belonged to the tool before it and goes with it.
    private func toolChanged() {
        marquee = nil
        hovered = nil
        drag = nil
        aimed = nil
        if isArmed { watchForEscape() } else { stopWatchingForEscape() }
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    /// Called with the page index and a point in that page's own coordinates.
    var onPick: ((Int, CGPoint) -> Void)?
    /// Called with the page index and a box in that page's own coordinates.
    var onFrame: ((Int, CGRect) -> Void)?
    /// Called with the page index, the point a note was placed at in that
    /// page's coordinates, and the same point in this view's — which is where
    /// the window it is typed into has to open.
    var onNote: ((Int, CGPoint, NSRect) -> Void)?
    /// Called with the page index and a crop in that page's own coordinates.
    /// The tool stays armed: what has been drawn is answered elsewhere.
    var onCrop: ((Int, CGRect) -> Void)?
    /// Called with the page index, the mark, and the point it was placed at in
    /// that page's coordinates. The tool stays armed: a form is filled in with
    /// more than one mark.
    var onMark: ((Int, PDFMarkWriter.Mark, CGPoint) -> Void)?
    /// Called with the page index and the point a signature was placed at in
    /// that page's coordinates. The tool stays armed: a document is often
    /// signed in more than one place.
    var onSignature: ((Int, CGPoint) -> Void)?
    /// Called with the object number of the form field that was clicked and
    /// which of its widgets it was — a radio group is one field with a widget
    /// per button, and which button was clicked is the whole of the answer.
    var onFormField: ((Int, Int) -> Void)?
    /// Called when Escape puts a tool away: with nothing being drawn, or with
    /// a crop drawn that nobody answered.
    var onDisarm: (() -> Void)?
    /// Called with a paragraph and the frame a finished drag put it in.
    var onReframe: ((UUID, PDFTextFrame) -> Void)?
    /// Called with the page index, the tool, and the box drawn with it — of no
    /// size, for a click.
    var onTool: ((Int, PDFTool, CGRect) -> Void)?
    /// Called with the page index and a line drawn on it.
    var onStroke: ((Int, [CGPoint]) -> Void)?
    var onPicture: ((PictureEvent) -> Void)?

    private var hovered: UUID?
    private var tracking: NSTrackingArea?
    private var onScroll: (() -> Void)?
    /// The box being dragged out, in this view's coordinates: where the drag
    /// started, and where the pointer has got to.
    private var marquee: (from: NSPoint, to: NSPoint)?
    /// Where the pointer is while a signature is armed, in this view's
    /// coordinates, or nil while it is off the page or nothing is armed.
    private var aimed: NSPoint?
    private var escapeMonitor: Any?

    /// What a press on a paragraph has hold of.
    private enum Grip {
        case body
        case leftEdge
        case rightEdge
    }

    /// A press on a paragraph, which is not a drag until it has travelled.
    private struct Drag {
        let block: PDFTextBlock
        let grip: Grip
        let from: NSPoint
        var to: NSPoint
        var travelled = false
    }

    private var drag: Drag?
    /// The cursor last put up for a region of the page, so crossing between
    /// them costs one call rather than one per mouse-moved event.
    private var pointer: NSCursor?

    /// What a form's boxes are tinted, and what one nobody can fill in is.
    private static let fieldTint = NSColor(srgbRed: 0.42, green: 0.66, blue: 0.94, alpha: 0.28)
    private static let lockedTint = NSColor(white: 0.5, alpha: 0.14)

    /// How far outside the paragraph its frame is drawn: clear of the text,
    /// close enough to read as belonging to it.
    private static let frameInset: CGFloat = 5
    /// How much page around that frame answers to a press on it.
    private static let grabWidth: CGFloat = 9
    /// A side handle, pinned to the middle of the column's edge.
    private static let handleSize: CGFloat = 8
    /// How far a press has to travel before it is a move rather than a click.
    /// Below it the press still opens the paragraph for typing, which is what a
    /// hand that shifts a pixel on the way to clicking has to go on meaning.
    private static let dragSlop: CGFloat = 3
    /// The narrowest a column may be pulled, as a multiple of the text's own
    /// size — the same floor `PDFTextFrame.drawn` gives a box too narrow to set
    /// a word in.
    private static let narrowestColumn: CGFloat = 3

    deinit { if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) } }

    // MARK: Events

    /// While editing is off the overlay is not there at all, so selection,
    /// links, and scrolling behave exactly as they did before.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isActive ? super.hitTest(point) : nil
    }

    // Scrolling and pinching belong to the view underneath even when the
    // overlay is taking clicks.
    override func scrollWheel(with event: NSEvent) { pdfView?.pass(event) }
    override func magnify(with event: NSEvent) { pdfView?.pass(event) }

    override func mouseDown(with event: NSEvent) {
        guard isActive, let pdfView else { return }
        let local = convert(event.locationInWindow, from: nil)

        if isFillingForm {
            // The boxes and nothing else. A click on the page beside one is not
            // an edit to anything, and this mode has no second meaning to give
            // it — where a click on the grey in every other mode at least picks
            // the nearest page.
            guard let hit = widget(at: local) else { return }
            onFormField?(hit.field, hit.widget)
            return
        }

        if tool == .pen {
            guard let box = pageBox(), box.contains(local) else { return }
            stroke = [local]
            needsDisplay = true
            return
        }

        if isPlacingText || isCropping || tool != nil {
            // Only over the page in view. A point in the grey resolves to the
            // nearest page, and a box half off the paper is not a box anyone
            // drew on purpose.
            guard let box = pageBox(), box.contains(local) else { return }
            marquee = (local, local)
            needsDisplay = true
            return
        }

        if isPlacingNote {
            // On the page, for the same reason: a note in the grey belongs to
            // no page and could not be written to one.
            guard let box = pageBox(), box.contains(local),
                  let page = pdfView.document?.page(at: pageIndex)
            else { return }
            onNote?(
                pageIndex,
                pageSpace(local, on: page, in: pdfView),
                NSRect(x: local.x - 1, y: local.y - 1, width: 2, height: 2)
            )
            return
        }

        if signature != nil {
            // On the page, for the same reason a note is: a signature in the
            // grey belongs to no page and could not be written to one.
            guard let box = pageBox(), box.contains(local),
                  let page = pdfView.document?.page(at: pageIndex)
            else { return }
            onSignature?(pageIndex, pageSpace(local, on: page, in: pdfView))
            return
        }

        if let mark = markToPlace {
            // On the page, for the same reason a note is: a mark in the grey
            // belongs to no page and could not be written to one.
            guard let box = pageBox(), box.contains(local),
                  let page = pdfView.document?.page(at: pageIndex)
            else { return }
            onMark?(pageIndex, mark, pageSpace(local, on: page, in: pdfView))
            return
        }

        // The selected paragraph's own frame, which is drawn clear of its text
        // exactly so that grabbing it is not a click on the words.
        if let grip = grip(at: local), let block = selectedBlock {
            drag = Drag(block: block, grip: grip, from: local, to: local)
            return
        }

        // A picked picture's corners come before the words under them.
        if let held = corner(at: local) {
            pictureDrag = held
            return
        }

        // A press on a paragraph is not a pick yet. The same press moves the
        // paragraph if the pointer travels, and only one that stays put opens
        // it for typing — so the pick waits for the mouse to come up.
        if let block = block(at: local) {
            drag = Drag(block: block, grip: .body, from: local, to: local)
            return
        }

        if let (picture, box) = picture(at: local) {
            pictureDrag = PictureDrag(id: picture.id, anchor: nil, box: box, from: local, to: local)
            return
        }
        if selectedPicture != nil { onPicture?(.picked(nil)) }

        pick(at: local, in: pdfView)
    }

    /// Hands over the point on the page, for whatever is under it.
    private func pick(at point: NSPoint, in pdfView: PDFView) {
        let inPDF = convert(point, to: pdfView)
        guard let page = pdfView.page(for: inPDF, nearest: true),
              let index = pdfView.document?.index(for: page)
        else { return }
        onPick?(index, pdfView.convert(inPDF, to: page))
    }

    override func mouseDragged(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if marquee != nil {
            marquee?.to = local
            needsDisplay = true
            return
        }
        if !stroke.isEmpty {
            if let box = pageBox() { stroke.append(Self.held(local, inside: box)) }
            needsDisplay = true
            return
        }
        if pictureDrag != nil {
            pictureDrag?.to = local
            pictureDrag?.isStretching = event.modifierFlags.contains(.shift)
            needsDisplay = true
            return
        }

        guard var moving = drag else { return }
        moving.to = local
        if !moving.travelled, hypot(local.x - moving.from.x, local.y - moving.from.y) > Self.dragSlop {
            moving.travelled = true
            if moving.grip == .body { NSCursor.closedHand.set() }
        }
        drag = moving
        if moving.travelled { needsDisplay = true }
    }

    override func mouseUp(with event: NSEvent) {
        if let drawn = marquee {
            finishMarquee(drawn)
            return
        }
        if !stroke.isEmpty {
            finishStroke()
            return
        }
        if let held = pictureDrag {
            pictureDrag = nil
            needsDisplay = true
            guard held.travelled, let frame = pageRect(held.target) else {
                onPicture?(.picked(held.id))
                return
            }
            onPicture?(.moved(held.id, frame))
            return
        }

        guard let moving = drag, let pdfView else { return }
        drag = nil
        needsDisplay = true
        pointer = nil
        updateCursor(at: convert(event.locationInWindow, from: nil))

        guard moving.travelled else {
            // A press that never went anywhere is a click, and a click on a
            // paragraph is how it is opened.
            pick(at: moving.from, in: pdfView)
            return
        }
        guard let frame = dragged(moving) else { return }
        onReframe?(moving.block.id, frame)
    }

    /// A finished box, handed over in the page's own coordinates.
    ///
    /// Both corners are held to the page, so a drag that runs off the edge
    /// stops at it rather than putting text where the paper isn't. A click with
    /// no drag behind it arrives as a box of no size at all, which is a thing
    /// the frame it becomes knows how to answer.
    private func finishMarquee(_ drawn: (from: NSPoint, to: NSPoint)) {
        guard let pdfView, let box = pageBox(),
              let page = pdfView.document?.page(at: pageIndex)
        else { return }
        marquee = nil
        needsDisplay = true

        let from = pageSpace(Self.held(drawn.from, inside: box), on: page, in: pdfView)
        let to = pageSpace(Self.held(drawn.to, inside: box), on: page, in: pdfView)
        let area = CGRect(
            x: min(from.x, to.x), y: min(from.y, to.y),
            width: abs(to.x - from.x), height: abs(to.y - from.y)
        )

        if let tool {
            onTool?(pageIndex, tool, area)
            return
        }

        guard !isCropping else {
            // A crop of no size is a click, and a click crops nothing — where
            // a box of no size is a perfectly good place to start typing.
            guard area.width > 1, area.height > 1 else { return }
            onCrop?(pageIndex, area)
            return
        }

        isPlacingText = false
        onFrame?(pageIndex, area)
    }

    private func finishStroke() {
        let points = stroke
        stroke = []
        needsDisplay = true
        guard let pdfView, let page = pdfView.document?.page(at: pageIndex), points.count > 1 else { return }
        onStroke?(pageIndex, points.map { pageSpace($0, on: page, in: pdfView) })
    }

    // MARK: Pictures

    /// The corners of the picked picture, and for each the one across from it.
    private func corners(of box: NSRect) -> [(grip: NSRect, anchor: NSPoint)] {
        let size = Self.handleSize
        let points = [
            NSPoint(x: box.minX, y: box.minY), NSPoint(x: box.maxX, y: box.minY),
            NSPoint(x: box.maxX, y: box.maxY), NSPoint(x: box.minX, y: box.maxY),
        ]
        return points.indices.map { index in
            (NSRect(x: points[index].x - size / 2, y: points[index].y - size / 2, width: size, height: size), points[(index + 2) % 4])
        }
    }

    private var pickedBox: NSRect? {
        pictures.first { $0.id == selectedPicture }.flatMap { viewRect($0.frame) }
    }

    private func corner(at point: NSPoint) -> PictureDrag? {
        guard let selectedPicture, let box = pickedBox,
              let hit = corners(of: box).first(where: { $0.grip.insetBy(dx: -4, dy: -4).contains(point) })
        else { return nil }
        return PictureDrag(id: selectedPicture, anchor: hit.anchor, box: box, from: point, to: point)
    }

    /// The one under a point, and the last drawn where there are several, since
    /// that's the one on top.
    private func picture(at point: NSPoint) -> (PDFImagePlacer.Placement, NSRect)? {
        for picture in pictures.reversed() {
            if let box = viewRect(picture.frame), box.contains(point) { return (picture, box) }
        }
        return nil
    }

    /// A rectangle of this view in the page's own coordinates.
    private func pageRect(_ box: NSRect) -> CGRect? {
        guard let pdfView, let page = pdfView.document?.page(at: pageIndex) else { return nil }
        let from = pageSpace(NSPoint(x: box.minX, y: box.minY), on: page, in: pdfView)
        let to = pageSpace(NSPoint(x: box.maxX, y: box.maxY), on: page, in: pdfView)
        return CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y).standardized
    }

    private func drawPictures() {
        for picture in pictures {
            guard var box = viewRect(picture.frame) else { continue }
            let isPicked = picture.id == selectedPicture
            if let held = pictureDrag, held.id == picture.id, held.travelled { box = held.target }
            let edge = NSBezierPath(rect: box)
            NSColor.controlAccentColor.withAlphaComponent(isPicked ? 0.9 : 0.35).setStroke()
            edge.lineWidth = isPicked ? 1.5 : 1
            if !isPicked { edge.setLineDash([4, 3], count: 2, phase: 0) }
            edge.stroke()
            guard isPicked else { continue }
            for corner in corners(of: box) {
                let grip = NSBezierPath(ovalIn: corner.grip)
                NSColor.white.setFill()
                grip.fill()
                NSColor.controlAccentColor.setStroke()
                grip.stroke()
            }
        }
    }

    /// What's marked to go: dark enough to see, and clear enough to see
    /// through until it's gone.
    private func drawTool() {
        for area in redactions[pageIndex] ?? [] {
            guard let box = viewRect(area) else { continue }
            NSColor.black.withAlphaComponent(0.45).setFill()
            box.fill()
            NSColor.systemRed.setStroke()
            let edge = NSBezierPath(rect: box)
            edge.lineWidth = 1.5
            edge.stroke()
        }
        guard stroke.count > 1 else { return }
        let line = NSBezierPath()
        line.move(to: stroke[0])
        for point in stroke.dropFirst() { line.line(to: point) }
        line.lineWidth = toolWidth * (pdfView?.scaleFactor ?? 1)
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        toolColor.setStroke()
        line.stroke()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isActive else { return }
        let local = convert(event.locationInWindow, from: nil)

        if isFillingForm {
            let found = widget(at: local)?.field
            let wanted: NSCursor = found == nil ? .arrow : .pointingHand
            if wanted !== pointer {
                pointer = wanted
                wanted.set()
            }
            guard found != hoveredField else { return }
            hoveredField = found
            needsDisplay = true
            return
        }

        // The one armed tool the pointer is tracked for: what a click leaves is
        // too big to aim at without seeing it, so the box follows the pointer
        // until the click puts it down.
        if signature != nil {
            let over = pageBox()?.contains(local) == true ? local : nil
            guard over != aimed else { return }
            aimed = over
            needsDisplay = true
            return
        }

        guard !isArmed else { return }
        updateCursor(at: local)
        let found = block(at: local)?.id
        guard found != hovered else { return }
        hovered = found
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        if aimed != nil {
            aimed = nil
            needsDisplay = true
        }
        if hoveredField != nil {
            hoveredField = nil
            needsDisplay = true
        }
        guard hovered != nil else { return }
        hovered = nil
        needsDisplay = true
    }

    /// What the pointer says a press would do.
    ///
    /// Cursor rects answer entering the view; the regions inside it are a few
    /// points across and move with the page, so the pointer is set as it
    /// crosses them rather than by rebuilding rects on every scroll.
    private func updateCursor(at point: NSPoint) {
        let wanted: NSCursor = switch grip(at: point) {
        case .leftEdge?, .rightEdge?: .resizeLeftRight
        case .body?: .openHand
        case nil:
            if corner(at: point) != nil { .crosshair }
            else if block(at: point) == nil, picture(at: point) != nil { .openHand }
            else { pageBox()?.contains(point) == true ? .iBeam : .arrow }
        }
        guard wanted !== pointer else { return }
        pointer = wanted
        wanted.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        guard isActive, let page = pageBox() else { return }
        // Only over the page. The grey around it isn't text and shouldn't
        // claim to be.
        // A crosshair is for a tool that puts something down where it is
        // pointed. A form is filled in by clicking what is already there, so
        // the pointer says so instead — an arrow, and a hand over a box.
        let cursor: NSCursor = if isFillingForm { .arrow } else if isArmed { .crosshair } else { .iBeam }
        addCursorRect(page.intersection(bounds), cursor: cursor)
    }

    /// Escape while a tool is armed: it takes back the box being drawn, and
    /// then the tool itself — a crop that has been drawn and not answered goes
    /// with the mode, because leaving crop mode is the whole of taking it back.
    ///
    /// A monitor rather than a first responder, because arming a tool is not a
    /// reason to take the keyboard off the page — and because the field that
    /// opens over a finished box wants Escape for abandoning what is typed in
    /// it, which is why the tool is already gone by the time that field exists.
    private func watchForEscape() {
        stopWatchingForEscape()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // This window's Escape only. A local monitor sees the whole
            // application, and a tool armed here must not be why a find bar in
            // another window has stopped closing.
            guard let self, let window, event.window == window else { return event }
            if selectedPicture != nil, !isArmed, !(window.firstResponder is NSText) {
                switch event.keyCode {
                case 51, 117: onPicture?(.deleted); return nil
                case 53: onPicture?(.picked(nil)); return nil
                default: return event
                }
            }
            guard isArmed, event.charactersIgnoringModifiers == "\u{1b}" else { return event }
            if !stroke.isEmpty {
                stroke = []
                needsDisplay = true
                return nil
            }
            // A form field open for typing wants Escape for abandoning what is
            // in it, the same way the field over a paragraph does — and unlike
            // every other tool here, this mode is still armed while that field
            // exists. The press after it leaves the mode.
            if window.firstResponder is PDFFormFieldEditor { return event }
            guard marquee != nil else {
                onDisarm?()
                return nil
            }
            marquee = nil
            needsDisplay = true
            return nil
        }
    }

    private func stopWatchingForEscape() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    /// PDFKit scrolls inside its own scroll view, and the overlay has to be
    /// told, or the boxes stay where the text used to be.
    func watchScrolling(_ handler: @escaping () -> Void) {
        onScroll = handler
        guard let scroll = enclosedScrollView() else {
            // The view hierarchy isn't built yet on the first pass.
            DispatchQueue.main.async { [weak self] in self?.watchScrolling(handler) }
            return
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )
    }

    @objc private func scrolled() {
        needsDisplay = true
        onScroll?()
    }

    private func enclosedScrollView() -> NSScrollView? {
        var queue: [NSView] = pdfView?.subviews ?? []
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scroll = view as? NSScrollView { return scroll }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    // MARK: Geometry

    private func rect(for block: PDFTextBlock) -> NSRect? { viewRect(block.bounds) }

    /// The paragraphs that are making way for the one being typed into, and by
    /// how much, while they are shown further down than they yet are.
    var displaced: (blocks: Set<UUID>, drop: CGFloat)? {
        didSet {
            guard oldValue?.drop != displaced?.drop || oldValue?.blocks != displaced?.blocks else { return }
            needsDisplay = true
        }
    }

    /// A rectangle of the page in view, in the overlay's own coordinates.
    private func viewRect(_ area: CGRect) -> NSRect? { viewRect(area, onPage: pageIndex) }

    /// The same for any page, since a ring is asked for by a column that names
    /// its own page and may be drawn before the view has finished scrolling to
    /// it — and since the control that opens over a form field has to be placed
    /// over the box the file put it in.
    func viewRect(_ area: CGRect, onPage index: Int) -> NSRect? {
        guard let pdfView, let page = pdfView.document?.page(at: index) else { return nil }
        return convert(pdfView.convert(area, from: page), from: pdfView)
    }

    private var selectedBlock: PDFTextBlock? {
        guard let selectedID else { return nil }
        return blocks.first { $0.id == selectedID }
    }

    /// The selected paragraph's column, in the overlay's coordinates: the box
    /// its frame is drawn around and its handles are pinned to.
    ///
    /// The column rather than the ink, because the right-hand edge of a column
    /// is the edge the text wraps to whether or not a line reaches it, and that
    /// is the edge the handle moves. United with the ink so that a first line
    /// hanging out to the left of the body is still inside its own frame.
    private var selectionColumn: NSRect? {
        guard isActive, !isPlacingText, let block = selectedBlock else { return nil }
        let frame = block.frame
        let column = CGRect(
            x: frame.origin.x, y: block.bounds.minY,
            width: max(frame.width, 1), height: max(block.bounds.height, 1)
        )
        return viewRect(column.union(block.bounds))
    }

    /// The two handles, at the middle of the column's sides.
    ///
    /// Clear of the column rather than straddling it: the field the caret is in
    /// covers the column exactly, so half a handle underneath it would be half
    /// a handle nobody can grab.
    private func handles(of column: NSRect) -> (left: NSRect, right: NSRect) {
        let size = Self.handleSize
        return (
            NSRect(x: column.minX - Self.frameInset - size, y: column.midY - size / 2,
                   width: size, height: size),
            NSRect(x: column.maxX + Self.frameInset, y: column.midY - size / 2,
                   width: size, height: size)
        )
    }

    private func grip(at point: NSPoint) -> Grip? {
        guard let column = selectionColumn else { return nil }
        let handle = handles(of: column)
        if handle.left.insetBy(dx: -3, dy: -3).contains(point) { return .leftEdge }
        if handle.right.insetBy(dx: -3, dy: -3).contains(point) { return .rightEdge }

        let band = Self.frameInset + Self.grabWidth
        guard column.insetBy(dx: -band, dy: -band).contains(point), !column.contains(point) else {
            return nil
        }
        return .body
    }

    /// Whether a point belongs to the selected paragraph's frame rather than to
    /// the page under it.
    ///
    /// Asked by the canvas, which sees every click first while a paragraph is
    /// open and would otherwise spend this one on committing it.
    func isOnSelectionFrame(_ point: NSPoint) -> Bool { grip(at: point) != nil }

    /// The frame a drag has got the paragraph to, in page units, held to the
    /// page it is on.
    ///
    /// Nil when the drag amounts to nothing — a press that wandered and came
    /// back, or an edge pushed further into a side of the page it was already
    /// against — which is the same question `PDFTextFrame` answers for the
    /// commit, asked with the same tolerance.
    private func dragged(_ moving: Drag) -> PDFTextFrame? {
        guard let pdfView, let page = pdfView.document?.page(at: pageIndex) else { return nil }
        let box = page.bounds(for: pdfView.displayBox)
        let from = pageSpace(moving.from, on: page, in: pdfView)
        let to = pageSpace(moving.to, on: page, in: pdfView)

        var frame = moving.block.frame
        let narrowest = max(1, moving.block.renderedSize * Self.narrowestColumn)
        switch moving.grip {
        case .body:
            // The words are what has to stay on the paper, not the column: a
            // centred paragraph is anchored by an edge its lines never reach,
            // and holding that to the page would let the text itself off it.
            let ink = moving.block.bounds
            frame.origin.x += Self.held(
                to.x - from.x, between: box.minX - ink.minX, and: box.maxX - ink.maxX
            )
            frame.origin.y += Self.held(
                to.y - from.y, between: box.minY - ink.minY, and: box.maxY - ink.maxY
            )
        case .leftEdge:
            // The edge is placed rather than the distance held, because the two
            // limits on it cross: a short label against the left margin has no
            // room for the column's own floor to the left of it, and a distance
            // clamped between crossed limits comes back with the column
            // negative — which wraps to nothing, so the handle would silently
            // become a move. The page has the last word, so the ink stays on
            // the paper and the width stays above zero.
            let right = frame.origin.x + frame.width
            frame.origin.x = max(min(frame.origin.x + (to.x - from.x), right - narrowest), box.minX)
            frame.width = max(1, right - frame.origin.x)
        case .rightEdge:
            let edge = min(
                max(frame.origin.x + frame.width + (to.x - from.x), frame.origin.x + narrowest),
                box.maxX
            )
            frame.width = max(1, edge - frame.origin.x)
        }

        return frame.matches(moving.block.frame) ? nil : frame
    }

    /// A distance held between two limits — or left alone where the limits have
    /// crossed, which is what a paragraph wider or taller than its own page
    /// produces.
    private static func held(_ value: CGFloat, between low: CGFloat, and high: CGFloat) -> CGFloat {
        low <= high ? min(max(value, low), high) : value
    }

    /// The current page's own rectangle, in the overlay's coordinates.
    ///
    /// Everything drawn here is clipped to it. The paragraphs belong
    /// to one page, and in a continuous scroll that page is often only half on
    /// screen — so a box for one above or below the fold would otherwise be
    /// painted over the grey between pages, over the page next to it, or over
    /// the controls under the view.
    private func pageBox() -> NSRect? { pageBox(pageIndex) }

    private func pageBox(_ index: Int) -> NSRect? {
        guard let pdfView, let page = pdfView.document?.page(at: index) else { return nil }
        return convert(pdfView.convert(page.bounds(for: pdfView.displayBox), from: page), from: pdfView)
    }

    /// A point in the overlay's coordinates, in the page's own.
    private func pageSpace(_ point: NSPoint, on page: PDFPage, in pdfView: PDFView) -> CGPoint {
        pdfView.convert(convert(point, to: pdfView), to: page)
    }

    private static func held(_ point: NSPoint, inside box: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(point.x, box.minX), box.maxX),
            y: min(max(point.y, box.minY), box.maxY)
        )
    }

    /// The form field's box under a point, and which of that field's widgets it
    /// is.
    ///
    /// The smallest wins, the same rule a click on a paragraph follows: forms
    /// nest boxes inside boxes, and the one aimed at is the one nearest the
    /// pointer's own size. Only the fields anybody can fill in answer — a
    /// signature field and one the author locked are drawn and left alone.
    private func widget(at point: NSPoint) -> (field: Int, widget: Int)? {
        var best: (field: Int, widget: Int, area: CGFloat)?
        for field in formFields where field.isFillable {
            for (index, widget) in field.widgets.enumerated() where widget.page == pageIndex {
                guard let box = viewRect(widget.rect)?.insetBy(dx: -1, dy: -1),
                      box.contains(point)
                else { continue }
                let area = box.width * box.height
                if let current = best, current.area <= area { continue }
                best = (field.number, index, area)
            }
        }
        return best.map { (field: $0.field, widget: $0.widget) }
    }

    private func block(at point: NSPoint) -> PDFTextBlock? {
        // The smallest box wins, so a heading over a background label picks the
        // heading rather than whichever the loop happened to reach first.
        blocks
            .compactMap { block -> (PDFTextBlock, NSRect)? in
                guard let box = rect(for: block)?.insetBy(dx: -2, dy: -2), box.contains(point) else { return nil }
                return (block, box)
            }
            .min { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Ahead of the gate below, and outside it: the column that asks for a
        // ring is open whether or not any tool on the page is armed.
        drawPulse()

        guard isActive, let page = pageBox() else { return }

        // Nothing is drawn off the page, or outside what the window is showing
        // of it. A box clipped at the edge reads as part of the page; one that
        // carries on over the grey or the toolbar reads as a glitch.
        let visible = page.intersection(bounds).insetBy(dx: -2, dy: -2)
        guard !visible.isNull, !visible.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: visible).setClip()

        let editable = NSColor.controlAccentColor.withAlphaComponent(0.35)
        let fill = NSColor.controlAccentColor.withAlphaComponent(0.08)

        for block in blocks {
            // The paragraph being edited is covered by the editor; outlining it
            // too would only fight the caret.
            guard block.id != selectedID else { continue }
            guard var box = rect(for: block), box.width > 0.5 else { continue }
            if let displaced, displaced.blocks.contains(block.id) {
                box = viewRect(block.bounds.offsetBy(dx: 0, dy: -displaced.drop)) ?? box
            }
            guard box.intersects(dirtyRect), box.intersects(visible) else { continue }
            let rounded = NSBezierPath(roundedRect: box.insetBy(dx: -1.5, dy: -1.5), xRadius: 2, yRadius: 2)

            if block.id == hovered {
                NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
                rounded.fill()
                NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
                rounded.lineWidth = 1.5
            } else {
                fill.setFill()
                rounded.fill()
                editable.setStroke()
                rounded.lineWidth = 1
            }
            rounded.stroke()
        }

        drawPictures()
        drawFormFields()
        drawTool()
        drawCrop(over: page)
        drawSignature()
        drawSelectionFrame()
        drawMarquee()
    }

    /// The tint that makes a form's boxes findable, and the ring around the one
    /// under the pointer.
    ///
    /// Pale blue, which is what every reader has tinted form fields with since
    /// Acrobat 4 — a convention worth following exactly, because it is the one
    /// thing on the page that says "this is not printed, it is asking you
    /// something". A field nobody can fill in is tinted grey instead of
    /// offered: locked by the author, or waiting for a digital signature this
    /// engine does not make.
    private func drawFormFields() {
        guard isFillingForm else { return }

        for field in formFields {
            for widget in field.widgets where widget.page == pageIndex {
                guard let box = viewRect(widget.rect), box.intersects(bounds), box.width > 0.5
                else { continue }
                let path = NSBezierPath(roundedRect: box, xRadius: 1, yRadius: 1)

                if highlightsFields {
                    (field.isFillable ? Self.fieldTint : Self.lockedTint).setFill()
                    path.fill()
                }
                guard field.isFillable,
                      field.number == focusedField || field.number == hoveredField
                else { continue }
                NSColor.controlAccentColor.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
        }
    }

    /// The ring around the annotation a comment was picked for.
    private func drawPulse() {
        guard let pulsed, pulseLeft > 0,
              let box = viewRect(pulsed.box, onPage: pulsed.page),
              let page = pageBox(pulsed.page)
        else { return }

        let visible = page.intersection(bounds)
        guard !visible.isNull, !visible.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: visible).setClip()

        // Outside the annotation rather than over it, so what is being pointed
        // at stays readable while it is pointed at.
        let ring = NSBezierPath(
            roundedRect: box.insetBy(dx: -4, dy: -4), xRadius: 4, yRadius: 4
        )
        NSColor.controlAccentColor.withAlphaComponent(0.15 * pulseLeft).setFill()
        ring.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.9 * pulseLeft).setStroke()
        ring.lineWidth = 2
        ring.stroke()
    }

    /// Where the armed signature would land if the pointer clicked now.
    ///
    /// An outline rather than the signature itself. The picture is on disk in
    /// Application Support and the placement is settled by its shape alone, so
    /// what matters — how much of the page it takes, and what it would cover —
    /// is exactly what a rectangle says.
    private func drawSignature() {
        guard let signature, let aimed, let pdfView,
              let page = pdfView.document?.page(at: pageIndex),
              let landing = viewRect(PDFSignature.frame(
                  for: signature,
                  at: pageSpace(aimed, on: page, in: pdfView),
                  on: page.bounds(for: pdfView.displayBox)
              ))
        else { return }

        let outline = NSBezierPath(roundedRect: landing, xRadius: 3, yRadius: 3)
        NSColor.controlAccentColor.withAlphaComponent(0.1).setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.lineWidth = 1
        outline.setLineDash([4, 3], count: 2, phase: 0)
        outline.stroke()
    }

    /// The crop that has been drawn, with the rest of the page dimmed behind
    /// it.
    ///
    /// Dimmed rather than outlined, because the question a crop answers is what
    /// is *left*: a rectangle over a page only shows what is being kept if what
    /// is going is visibly going.
    private func drawCrop(over page: NSRect) {
        guard isCropping, marquee == nil, let cropBox, let box = viewRect(cropBox) else { return }

        let shade = NSBezierPath(rect: page)
        shade.append(NSBezierPath(rect: box))
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.3).setFill()
        shade.fill()

        let edge = NSBezierPath(rect: box)
        NSColor.controlAccentColor.setStroke()
        edge.lineWidth = 1
        edge.stroke()
    }

    /// The selected paragraph's own frame — the border a press moves it by and
    /// the handles at its sides that set the column's width — or, while a drag
    /// is under way, where that drag would leave it.
    ///
    /// The frame is drawn clear of the text rather than on it, because the text
    /// is covered by the field the caret is in and a border across that would be
    /// a line through the words being typed.
    private func drawSelectionFrame() {
        if let moving = drag, moving.travelled {
            drawPending(moving)
            return
        }
        guard let column = selectionColumn else { return }

        let border = NSBezierPath(
            roundedRect: column.insetBy(dx: -Self.frameInset, dy: -Self.frameInset),
            xRadius: 3, yRadius: 3
        )
        NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
        border.lineWidth = 1
        border.stroke()

        let handle = handles(of: column)
        NSColor.controlAccentColor.setFill()
        for grip in [handle.left, handle.right] {
            NSBezierPath(roundedRect: grip, xRadius: 2, yRadius: 2).fill()
        }
    }

    /// Where the paragraph would land if the drag ended here.
    ///
    /// The paragraph's own box moved and widened by however much the drag has
    /// changed its frame — not where the words will actually break, which takes
    /// a rewrap to know and is what the commit is for. Dashed, like the box the
    /// Add Text tool draws, because it is a proposal rather than something on
    /// the page.
    private func drawPending(_ moving: Drag) {
        guard let frame = dragged(moving) else { return }
        let was = moving.block.frame
        let ink = moving.block.bounds
        guard let box = viewRect(CGRect(
            x: ink.minX + frame.origin.x - was.origin.x,
            y: ink.minY + frame.origin.y - was.origin.y,
            width: max(1, ink.width + frame.width - was.width),
            height: ink.height
        )) else { return }

        let path = NSBezierPath(roundedRect: box.insetBy(dx: -2, dy: -2), xRadius: 2, yRadius: 2)
        NSColor.controlAccentColor.withAlphaComponent(0.1).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
    }

    /// The box as it is being dragged out.
    ///
    /// Dashed, and drawn over the paragraph outlines rather than among them,
    /// because it is not on the page yet: nothing is written until something
    /// has been typed into it.
    private func drawMarquee() {
        guard let marquee else { return }
        let box = NSRect(
            x: min(marquee.from.x, marquee.to.x),
            y: min(marquee.from.y, marquee.to.y),
            width: abs(marquee.to.x - marquee.from.x),
            height: abs(marquee.to.y - marquee.from.y)
        )
        let path = NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2)
        NSColor.controlAccentColor.withAlphaComponent(0.1).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
    }
}

// MARK: - The sidebars

/// The document's pages, in the order the file has them: somewhere to work
/// rather than only somewhere to look.
///
/// A click goes to a page, a drag carries one somewhere else in the document,
/// the buttons that appear under the pointer turn it, and the menu on the right
/// button has all of that with deleting and adding besides. None of it is a
/// setting for the view: each is a change to the file, written the way a
/// retyped paragraph is — appended, reopened before it is believed, undoable,
/// and unsaved until saved.
///
/// PDFKit has a column of its own. It draws itself and follows the view for
/// nothing, but scrolling is the whole of what it does: its one gesture that
/// isn't scrolling reorders pages inside PDFKit's copy of the document, which
/// is not the file and cannot be written back into it. Drawing the pages here
/// costs a cache and buys every gesture in the list.
private struct PDFPageSidebar: View {
    @ObservedObject var session: PDFEditSession
    let chrome: PDFChromeState

    @StateObject private var thumbnails = PDFThumbnailCache()

    /// The page number is drawn under the thumbnail, so this is the picture
    /// alone. A portrait page fits it exactly; anything else is fitted inside
    /// it, so every row is the same height whatever shape its page is.
    private static let thumbnail = NSSize(width: 96, height: 128)

    /// Which row is highlighted, and what a click on another one means.
    ///
    /// Only the setter navigates. The page in view also changes by being
    /// scrolled to, and that arrives here through the session as a new value
    /// for the getter — sending it back out through `go(toPage:)` would fight
    /// the scroll that reported it.
    private var current: Binding<Int?> {
        Binding(
            get: { session.pageIndex },
            set: { if let index = $0, index != session.pageIndex { chrome.go(toPage: index) } }
        )
    }

    private var actions: PDFPageActions {
        PDFPageActions(session: session, chrome: chrome)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroller in
                List(selection: current) {
                    ForEach(Array(0 ..< session.document.pageCount), id: \.self) { index in
                        PDFPageRow(
                            index: index,
                            document: session.document,
                            cache: thumbnails,
                            size: Self.thumbnail,
                            isCurrent: index == session.pageIndex,
                            actions: actions,
                            canEdit: session.canEdit,
                            canDelete: session.document.pageCount > 1
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        .listRowSeparator(.hidden)
                        .moveDisabled(!session.canEdit)
                    }
                    .onMove(perform: move)
                }
                .listStyle(.plain)
                .onChange(of: session.pageIndex) { _, index in
                    // The page can be reached by scrolling the document as
                    // easily as by clicking here, and a highlight below the
                    // fold says nothing about where the reader is.
                    scroller.scrollTo(index, anchor: .center)
                }
            }

            Divider()
            footer
        }
    }

    /// Somewhere to put a page the document doesn't have yet.
    ///
    /// It lands after the page in view, which is what the Page menu's own item
    /// means by "after" and what a click in this column has just decided.
    private var footer: some View {
        Button {
            actions.insertBlank(after: session.pageIndex)
        } label: {
            Label("Blank Page", systemImage: "plus")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .disabled(!session.canEdit)
        .help(session.blockedReason ?? "Add an empty page after the one in view")
    }

    /// A dropped page, stated the way the engine states it rather than the way
    /// the list does.
    ///
    /// SwiftUI names the gap the page was let go over, counted with the page
    /// still in its old place; the engine takes the index the page is to end up
    /// at, which is one lower whenever it has been carried down the document
    /// past where it started.
    private func move(from source: IndexSet, to destination: Int) {
        guard let from = source.first else { return }
        actions.reorder(from: from, to: destination > from ? destination - 1 : destination)
    }
}

/// What this column can do to a page, with whatever is being typed written out
/// first.
///
/// A page operation replaces the document wholesale, and a field open over a
/// paragraph of it would be left holding a block of a file that no longer
/// exists — so each of these commits what is open before it touches anything,
/// exactly as going to another page already does, and for the same reason.
@MainActor
private struct PDFPageActions {
    let session: PDFEditSession
    let chrome: PDFChromeState

    func rotate(_ index: Int, by degrees: Int) {
        perform { session.rotatePage(at: index, by: degrees) }
    }

    func duplicate(_ index: Int) {
        perform { session.duplicatePage(at: index) }
    }

    func insertBlank(after index: Int) {
        perform { session.insertBlankPage(after: index) }
    }

    func delete(_ index: Int) {
        perform { session.deletePage(at: index) }
    }

    func reorder(from: Int, to index: Int) {
        perform { session.reorder(from: from, to: index) }
    }

    func crop(_ index: Int, to rect: CGRect, setting boxes: [PDFPageOperations.Box] = [.crop]) {
        perform { session.cropPage(at: index, to: rect, setting: boxes) }
    }

    func cropEveryPage(to rect: CGRect, setting boxes: [PDFPageOperations.Box] = [.crop]) {
        perform { session.cropPages(to: rect, setting: boxes) }
    }

    private func perform(_ operation: () -> Void) {
        chrome.commitOpenEdit()
        operation()
    }
}

/// One page in the column: the page as it is drawn, its number, and what can be
/// done to it.
private struct PDFPageRow: View {
    let index: Int
    let document: PDFDocument
    @ObservedObject var cache: PDFThumbnailCache
    let size: NSSize
    let isCurrent: Bool
    let actions: PDFPageActions
    let canEdit: Bool
    let canDelete: Bool

    @State private var hovering = false

    /// The shape of a page nothing has been drawn for yet — US Letter, near
    /// enough A4 that the row doesn't jump when the real one arrives.
    private static let paperRatio: CGFloat = 8.5 / 11

    var body: some View {
        VStack(spacing: 3) {
            page
            Text("\(index + 1)")
                .font(.system(size: 10))
                .monospacedDigit()
                .fontWeight(isCurrent ? .semibold : .regular)
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { menu }
    }

    private var page: some View {
        Group {
            if let image = cache.image(forPage: index, of: document) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .overlay(outline)
            } else {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .aspectRatio(Self.paperRatio, contentMode: .fit)
                    .overlay(outline)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottom) {
            if hovering, canEdit { turnButtons }
        }
        // Drawn after the view is on screen rather than during the pass that
        // puts it there, since a page is rendered rather than looked up and a
        // column of them would be a column of stalls.
        .task(id: Subject(document: ObjectIdentifier(document), index: index)) {
            cache.render(page: index, of: document, size: size)
        }
    }

    private var outline: some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .strokeBorder(
                isCurrent ? Color.accentColor : Color.primary.opacity(0.18),
                lineWidth: isCurrent ? 2 : 1
            )
    }

    /// The two that are worth reaching for without opening anything.
    ///
    /// Turning a page is what a scan usually needs and what needs doing twice
    /// as often as it needs doing once, so both directions are here. Deleting
    /// is not: a button that appears under the pointer is one the pointer can
    /// arrive on, and taking a page out of a document deserves the deliberate
    /// act the menu asks for.
    private var turnButtons: some View {
        HStack(spacing: 1) {
            turnButton("rotate.left", "Turn this page anticlockwise") { actions.rotate(index, by: -90) }
            turnButton("rotate.right", "Turn this page clockwise") { actions.rotate(index, by: 90) }
        }
        .padding(2)
        .background(.regularMaterial, in: Capsule())
        .padding(.bottom, 4)
    }

    private func turnButton(
        _ symbol: String, _ help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .frame(width: 20, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private var menu: some View {
        Group {
            Button("Rotate Left") { actions.rotate(index, by: -90) }
            Button("Rotate Right") { actions.rotate(index, by: 90) }
            Divider()
            Button("Duplicate Page") { actions.duplicate(index) }
            Button("Insert Blank Page After") { actions.insertBlank(after: index) }
            Divider()
            Button("Delete Page", role: .destructive) { actions.delete(index) }
                // A PDF has to have a page, and an item that would only ever
                // report that is better shown as unavailable.
                .disabled(!canDelete)
        }
        .disabled(!canEdit)
    }

    /// What the picture in this row is of.
    ///
    /// The index alone won't do: every commit hands back a whole new
    /// `PDFDocument`, and page three of the file as it was is not page three of
    /// the file as it is.
    private struct Subject: Equatable {
        let document: ObjectIdentifier
        let index: Int
    }
}

/// The pages as drawn, kept so that scrolling the column doesn't redraw them.
///
/// Everything here is keyed to the document the pictures came out of. A commit
/// replaces that document, and a `PDFPage` held over from the one it replaced
/// draws a page this file may no longer have anywhere — so the pictures are
/// dropped with it rather than reused, and every render reaches for the page
/// through the document it was asked about.
@MainActor
private final class PDFThumbnailCache: ObservableObject {
    @Published private var images: [Int: NSImage] = [:]
    private var source: PDFDocument?

    /// Enough for a tall column and the scrolling either side of it. Past that
    /// the pages furthest from the one being looked at go: a picture costs more
    /// to keep than to draw again.
    private static let limit = 96

    /// A thumbnail is asked for in points and comes back with one pixel per
    /// point, which on the display this runs on is half the pixels it will be
    /// drawn with. So it is rendered at twice the size and then told to call
    /// itself the size it is shown at.
    private static let density: CGFloat = 2

    /// What has been drawn for a page of this document, if anything.
    ///
    /// Reading is all this does. It is asked during a view update, where
    /// nothing may change what anyone is drawing from.
    func image(forPage index: Int, of document: PDFDocument) -> NSImage? {
        source === document ? images[index] : nil
    }

    func render(page index: Int, of document: PDFDocument, size: NSSize) {
        if source !== document {
            source = document
            images = [:]
        }
        guard images[index] == nil, let page = document.page(at: index) else { return }

        let image = page.thumbnail(
            of: NSSize(width: size.width * Self.density, height: size.height * Self.density),
            for: .cropBox
        )
        image.size = NSSize(
            width: image.size.width / Self.density,
            height: image.size.height / Self.density
        )
        images[index] = image

        guard images.count > Self.limit else { return }
        for page in images.keys
            .sorted(by: { abs($0 - index) > abs($1 - index) })
            .prefix(images.count - Self.limit) {
            images[page] = nil
        }
    }
}

/// The document's own bookmarks, indented the way the file nests them.
///
/// Read-only, and deliberately: a bookmark is a name and a destination written
/// into the file's outline, so moving or renaming one means rewriting that
/// outline — a different thing entirely from finding your way around with it.
private struct PDFBookmarkList: View {
    let chrome: PDFChromeState
    let document: PDFDocument

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(bookmarks) { bookmark in
                    row(bookmark)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func row(_ bookmark: PDFBookmark) -> some View {
        Button {
            if let destination = bookmark.destination { chrome.go(to: destination) }
        } label: {
            Text(bookmark.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Deeper than a few levels the indent would leave no room for
                // the title it is indenting.
                .padding(.leading, CGFloat(min(bookmark.depth, 5)) * 12 + 8)
                .padding(.trailing, 8)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.callout)
        .help(bookmark.title)
        .disabled(bookmark.destination == nil)
    }

    /// The whole outline, flattened.
    ///
    /// `PDFOutline` loads its children on demand, so this reads the file as it
    /// walks — worth doing once for the column rather than once per row.
    private var bookmarks: [PDFBookmark] {
        guard let root = document.outlineRoot else { return [] }
        var rows: [PDFBookmark] = []
        append(root, depth: 0, to: &rows)
        return rows
    }

    private func append(_ outline: PDFOutline, depth: Int, to rows: inout [PDFBookmark]) {
        for index in 0 ..< outline.numberOfChildren {
            guard let child = outline.child(at: index) else { continue }
            rows.append(
                PDFBookmark(
                    id: rows.count,
                    title: child.label ?? "",
                    depth: depth,
                    // Most outlines name a destination outright; the rest carry
                    // a go-to action that says the same thing.
                    destination: child.destination ?? (child.action as? PDFActionGoTo)?.destination
                )
            )
            append(child, depth: depth + 1, to: &rows)
        }
    }
}

/// One row of the bookmarks list.
private struct PDFBookmark: Identifiable {
    let id: Int
    let title: String
    let depth: Int
    let destination: PDFDestination?
}

// MARK: - Document properties

/// What the file says about itself, and what it is.
///
/// The four rows above the line are the `/Info` entries that describe the
/// document, and they are the only ones anyone should be able to write.
/// Everything below it is read from the file and stays read: a page count is
/// not a setting, and `/Producer` naming the program these bytes came out of
/// stops being true the moment it is typed over.
///
/// A PDF the engine can't write into is still worth inspecting, so the fields
/// are there either way — disabled, with the reason above them, rather than
/// missing with nothing to say why.
private struct PDFDocumentProperties: View {
    @ObservedObject var session: PDFEditSession

    /// Opens the sheet that says where the file's bytes went. A size is a fact
    /// about the document like the ones above it, and this is where somebody
    /// who has just read that it is 40 MB is standing.
    let audit: () -> Void

    /// The fields as typed, seeded when the popover opens and written back on
    /// Apply. Bound straight to the file they would append a revision to it on
    /// every keystroke.
    @State private var draft = PDFMetadata()

    private static let width: CGFloat = 340

    /// What the file says as of now, which the draft is only a copy of: an undo
    /// while this is open moves the file out from under it.
    private var current: PDFMetadata { session.metadata }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Document Properties")
                .font(.headline)

            if let reason = session.blockedReason {
                note("\(reason) Its properties can be read, not changed.")
            }

            // One grid rather than two, so the labels either side of the line
            // stand in the same column.
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                fields
                Divider().gridCellUnsizedAxes(.horizontal)
                facts
            }
            .font(.callout)

            note("Saving leaves the dates as the file recorded them; it doesn’t restamp them.")

            HStack(spacing: 8) {
                // Offered whatever the fields are doing, and on documents
                // nothing here can be written into: weighing a file changes
                // none of it.
                Button("Audit Space Usage…", action: audit)
                Spacer()
                Button("Revert") { draft = current }
                    .disabled(!session.canEdit || draft == current)
                Button("Apply") { session.commitMetadata(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!session.canEdit || draft == current)
            }
            // The bar's borderless style comes in here with the rest of the
            // environment, and two words of grey text are not a dialog's
            // buttons.
            .buttonStyle(.automatic)
        }
        .padding(14)
        .frame(width: Self.width)
        .onAppear { draft = current }
    }

    @ViewBuilder
    private var fields: some View {
        field("Title", text: $draft.title)
        field("Author", text: $draft.author)
        field("Subject", text: $draft.subject)
        field("Keywords", text: $draft.keywords)
    }

    @ViewBuilder
    private var facts: some View {
        fact("Pages", "\(session.document.pageCount)")
        fact("Size", size)
        fact("PDF Version", version)
        fact("Encryption", session.document.isEncrypted ? "Encrypted" : "None")
        fact("Creator", current.creator)
        fact("Producer", current.producer)
        fact("Created", written(current.created))
        fact("Modified", written(current.modified))
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .disabled(!session.canEdit)
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            // A file that says nothing is shown saying nothing, rather than as
            // a blank row that reads like something failed.
            Text(value.isEmpty ? "—" : value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The document as it stands, which after an unsaved edit is not the size
    /// on disk — it is the size the file would be saved at.
    private var size: String {
        ByteCountFormatter.string(fromByteCount: Int64(session.data.count), countStyle: .file)
    }

    private var version: String {
        "\(session.document.majorVersion).\(session.document.minorVersion)"
    }

    /// A date written the way the reader's own settings write one, or — where
    /// the file spelled something no reading of the format recovers — exactly
    /// what it spelled.
    private func written(_ stamp: PDFMetadata.Stamp?) -> String {
        guard let stamp else { return "" }
        guard let date = stamp.date else { return stamp.text }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
