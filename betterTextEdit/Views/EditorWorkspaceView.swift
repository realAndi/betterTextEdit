import SwiftUI
import UniformTypeIdentifiers

struct EditorWorkspaceView: View {
    @EnvironmentObject private var model: AppModel
    let translucent: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.hasWorkspace {
                TabStrip()
            }

            if model.isSettingsSelected {
                SettingsView()
            } else if let document = model.selectedDocument {
                DocumentEditor(document: document, translucent: translucent)
                    .id(document.id)
            } else {
                // `ContentUnavailableView` reports its ideal size rather than
                // taking the proposal, so a placeholder that isn't told to fill
                // collapses the whole column — tab strip and status bar with
                // it — into a band in the middle of the window.
                ContentUnavailableView("No File Selected", systemImage: "doc.text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Tell the theme store what's on screen, so a file-type preset naming a
        // theme can swap the *window's* colours and not just the editor's.
        //
        // Driven from the selection rather than from the editor's own lifetime,
        // so switching to a PDF, an image, or Settings clears it — otherwise a
        // preset's theme would linger over a tab it says nothing about.
        .onAppear { syncActiveLanguage() }
        .onChange(of: model.selectedID) { _, _ in syncActiveLanguage() }
        .onChange(of: model.selectedDocument?.language) { _, _ in syncActiveLanguage() }
    }

    private func syncActiveLanguage() {
        let document = model.selectedDocument
        ThemeStore.shared.activeLanguage = document?.kind == .plain ? document?.language : nil
    }
}

// MARK: - Tabs

/// The tab strip floats over the canvas rather than sitting in a bar of its
/// own: the selected tab rides on a piece of Liquid Glass that slides between
/// tabs as the selection moves, and the new-tab button is a glass button. The
/// `GlassEffectContainer` is what lets those two shapes see each other — when
/// they come within `Chrome.glassSpacing` they merge instead of overlapping.
private struct TabStrip: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var themes = ThemeStore.shared
    @Namespace private var glass
    /// How wide the tabs' scroll view is, so the empty stretch after the last
    /// tab can be made to fill it — see `emptyStrip`.
    @State private var viewport: CGFloat = 0
    /// The tab being dragged, if any. Held here rather than in the tab because
    /// a reorder is a conversation between two of them.
    @State private var dragging: EditorDocument.ID?
    /// Where each tab currently sits, in the strip's own coordinate space.
    ///
    /// A drag has to answer "which tab am I over?", and only the strip can see
    /// all of them — so each tab reports its own frame as it lays out.
    @State private var tabFrames: [EditorDocument.ID: CGRect] = [:]

    /// The space tab frames and drag locations are both measured in, so that
    /// the two can be compared at all.
    static let space = "tabStrip"

    var body: some View {
        GlassEffectContainer(spacing: Chrome.glassSpacing) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(model.documents) { document in
                            TabItem(
                                document: document,
                                selected: model.selectedID == document.id,
                                namespace: glass,
                                dragging: $dragging,
                                frames: $tabFrames,
                                reorder: { model.moveDocument($0, toPositionOf: $1) },
                                select: { model.selectedID = document.id },
                                close: { model.close(document) }
                            )
                        }

                        // Settings sits at the end of the strip, after the
                        // documents, the way a tool tab does in VS Code.
                        if model.isShowingSettings {
                            SettingsTabItem(
                                selected: model.isSettingsSelected,
                                namespace: glass,
                                select: { model.selectedID = AppModel.settingsTabID },
                                close: { model.closeSettings() }
                            )
                        }

                        emptyStrip
                    }
                    .padding(4)
                    // At least as wide as the viewport, so `emptyStrip` has
                    // something to fill when there are only a few tabs. It's a
                    // *minimum*, so a strip that overflows still scrolls.
                    .frame(minWidth: viewport, alignment: .leading)
                    .coordinateSpace(.named(Self.space))
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }

                // No hard frame on the label: the glass style supplies its own
                // padding, so forcing a size on top of it just inflates the
                // button past the height of the tabs beside it. A small control
                // in a circle lands at the right size on its own.
                Button {
                    model.newDocument()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .help("New tab")
                // `.help` is a hint, not a name: without this the button is
                // read out as an unnamed "button".
                .accessibilityLabel("New tab")
            }
            .padding(.horizontal, 4)
        }
        .animation(.smooth(duration: 0.25), value: model.selectedID)
        // Tabs slide to their new places rather than jumping, which is most of
        // what makes a reorder legible while it's happening.
        .animation(.smooth(duration: 0.2), value: model.documents.map(\.id))
        .padding(.horizontal, Chrome.inset)
        .padding(.vertical, 7)
        // The tabs float on glass, but the band they float *on* needs to be
        // legible as a band — otherwise the strip reads as a pill loose in the
        // middle of the document. Same recess as the file browser, closed with
        // the same hairline the status bar uses at the other end, so the editor
        // canvas sits between two matching edges.
        .frame(maxWidth: .infinity)
        .background(themes.current.recess)
        // The strip's own margins — the inset either side and the air above and
        // below the tabs. These sit outside the scroll view, so a catcher back
        // here is the one thing under the pointer there.
        .background { MiddleClickCatcher(action: newTab) }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(themes.current.edge)
                .frame(height: 1)
        }
    }

    /// The stretch of empty strip after the last tab.
    ///
    /// It has to live *inside* the scroll view rather than behind it. The scroll
    /// view's own document view answers the hit test everywhere in its bounds,
    /// so anything placed behind it never hears a click that lands out here —
    /// and out here is most of the strip most of the time.
    ///
    /// Lowest layout priority, so it yields all of its width to the tabs the
    /// moment they need it and the strip goes back to scrolling normally.
    ///
    /// The height is pinned rather than given a minimum. An `NSView` has no
    /// intrinsic size, so SwiftUI reads it as flexible on both axes and hands it
    /// every point on offer — which, in a strip whose parent proposes the rest
    /// of the window, means the tab bar grows to fill the editor.
    private var emptyStrip: some View {
        MiddleClickCatcher(action: newTab)
            .frame(maxWidth: .infinity)
            .frame(height: Self.tabHeight)
            .layoutPriority(-1)
    }

    /// The height of a tab, which the empty stretch beside them matches so it
    /// can't be what decides how tall the strip is.
    private static let tabHeight: CGFloat = 26

    private func newTab() {
        model.newDocument()
    }
}

private struct TabItem: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var document: EditorDocument
    let selected: Bool
    let namespace: Namespace.ID
    @Binding var dragging: EditorDocument.ID?
    @Binding var frames: [EditorDocument.ID: CGRect]
    let reorder: (EditorDocument.ID, EditorDocument.ID) -> Void
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: document.language.symbol)
                .foregroundStyle(selected ? document.language.tint : Color.secondary)
                .imageScale(.small)

            Text(document.displayName)
                .lineLimit(1)
                // Middle rather than tail: what tells two files apart is
                // usually the end of the name, not the beginning.
                .truncationMode(.middle)

            // The macOS convention: a dot means unsaved changes, and pointing at
            // it turns it into the close button.
            if document.isModified, !hovering {
                Image(systemName: "circle.fill")
                    .font(.system(size: 6))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
            } else {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close \(document.displayName)")
            }
        }
        .font(.callout)
        .foregroundStyle(selected ? .primary : .secondary)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        // One long filename used to take the whole strip and push every other
        // tab out of the scroll view. A floor as well as a ceiling, so a tab
        // called "a.txt" is still a reasonable target.
        .frame(minWidth: 90, maxWidth: Self.maximumWidth)
        .frame(height: 26)
        .modifier(TabBackground(selected: selected, hovering: hovering, id: document.id, namespace: namespace))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(document.displayName)
        .accessibilityValue(document.isModified ? "Edited" : "")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        // Middle-click closes the tab, as it does in every browser. The
        // overlay hears only the middle button — see `MiddleClickCatcher` —
        // so the tap gesture above and the close button beside it are
        // unaffected.
        .overlay { MiddleClickCatcher(action: close) }
        .onHover { hovering = $0 }
        // The whole path, name included: the label above is capped and
        // truncated, so the tooltip is where the full name has to be.
        .help(tooltip)
        .accessibilityAction(named: "Select") { select() }
        // Reordering is a plain `DragGesture`, not `onDrag`.
        //
        // `onDrag` hands the tab to the system's drag-and-drop machinery, and on
        // a view that also has an `onTapGesture` — which every tab needs, to be
        // selectable — the tap wins arbitration and the drag never starts at
        // all. A `DragGesture` with a movement threshold coexists with a tap
        // properly: no movement selects, movement drags.
        //
        // It's the better fit anyway. Nothing here has to leave the window, so
        // there's no reason to serialise a tab onto a pasteboard and match it
        // back by id at the other end — the gesture already knows which tab it
        // began on.
        .zIndex(dragging == document.id ? 1 : 0)
        .scaleEffect(dragging == document.id ? 1.05 : 1)
        // Lifted off the strip while it's in flight, so it reads as picked up
        // rather than merely slightly larger.
        .shadow(color: .black.opacity(dragging == document.id ? 0.2 : 0), radius: 5, y: 2)
        .animation(.smooth(duration: 0.15), value: dragging)
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named(TabStrip.space))
        } action: {
            frames[document.id] = $0
        }
        .gesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(TabStrip.space))
                .onChanged { value in
                    dragging = document.id
                    reorder(towards: value.location.x)
                }
                // Unlike a drop, this always arrives — a cancelled drag ends
                // here too, which is what makes it safe to draw the lifted tab
                // from `dragging` without it getting stuck that way.
                .onEnded { _ in dragging = nil }
        )
    }

    /// The full path, for the tooltip — or a plain statement of the case for a
    /// document that has never been written anywhere.
    private var tooltip: String {
        (document.url ?? document.sourceURL)?.path(percentEncoded: false)
            ?? "\(document.displayName) — not saved yet"
    }

    /// About as wide as Safari lets a tab get. Past this a single long
    /// filename takes the whole strip and scrolls every other tab out of view.
    private static let maximumWidth: CGFloat = 220

    /// Hands the dragged tab over to whichever one the pointer is inside — or,
    /// when it is inside none of them, to the one it has run past.
    ///
    /// The gaps between tabs and the empty stretch after the last one belong to
    /// nobody, and a drag that wandered into them used to stop reordering until
    /// it found its way back inside a tab. Falling back to the nearest edge
    /// only when nothing contains the pointer keeps the settled behaviour
    /// exactly as it was — a tab the pointer is inside always wins — while
    /// closing the dead zones either side.
    ///
    /// Compared on x alone, so wandering above or below the strip mid-drag
    /// doesn't stop the reorder tracking either.
    ///
    /// This runs on every movement, but it can't thrash: once a move lands, the
    /// dragged tab is itself the one under the pointer, so the next call finds
    /// its own id and does nothing until a real boundary is crossed.
    private func reorder(towards x: CGFloat) {
        let inside = frames.first { $0.value.minX <= x && x <= $0.value.maxX }?.key
        guard let target = inside ?? outermost(towards: x), target != document.id else { return }
        reorder(document.id, target)
    }

    /// The tab the pointer has run off the end of, if it has run off an end.
    /// A gap between two tabs is left alone: the next movement of a few points
    /// lands inside one of them.
    private func outermost(towards x: CGFloat) -> EditorDocument.ID? {
        guard let leading = frames.min(by: { $0.value.minX < $1.value.minX }),
              let trailing = frames.max(by: { $0.value.maxX < $1.value.maxX })
        else { return nil }
        if x < leading.value.minX { return leading.key }
        if x > trailing.value.maxX { return trailing.key }
        return nil
    }
}

/// The Settings tab. The same shape as a document's, minus the parts only a
/// document has — there's no unsaved dot, and no path to put in the tooltip.
private struct SettingsTabItem: View {
    let selected: Bool
    let namespace: Namespace.ID
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "gearshape")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .imageScale(.small)

            Text("Settings")
                .lineLimit(1)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close Settings")
        }
        .font(.callout)
        .foregroundStyle(selected ? .primary : .secondary)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 26)
        .modifier(
            TabBackground(
                selected: selected,
                hovering: hovering,
                id: AppModel.settingsTabID,
                namespace: namespace
            )
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityAction(named: "Select") { select() }
        // Closes on a middle-click like a document tab does, so the strip
        // behaves the same way end to end.
        .overlay { MiddleClickCatcher(action: close) }
        .onHover { hovering = $0 }
    }
}

/// Only the selected tab gets glass. Putting it on all of them would stack
/// glass on glass — which Apple's guidance warns against, and which in practice
/// just reads as a muddy strip.
private struct TabBackground: ViewModifier {
    let selected: Bool
    let hovering: Bool
    let id: EditorDocument.ID
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if selected {
            content
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 8, style: .continuous))
                .glassEffectID(id, in: namespace)
        } else {
            content.background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.06 : 0))
            )
        }
    }
}

// MARK: - Editor

private struct DocumentEditor: View {
    @ObservedObject var document: EditorDocument
    @ObservedObject private var themes = ThemeStore.shared
    @ObservedObject private var presets = PresetStore.shared
    let translucent: Bool
    @AppStorage(SettingsKey.wordWrap) private var wordWrap = false
    @AppStorage(SettingsKey.fontSize) private var fontSize = EditorMetrics.defaultFontSize
    @AppStorage(SettingsKey.fontName) private var fontName = EditorFonts.systemMonospaced
    @AppStorage(SettingsKey.showLineNumbers) private var showLineNumbers = true
    @AppStorage(SettingsKey.highlightCurrentLine) private var highlightCurrentLine = true
    @AppStorage(SettingsKey.lineSpacing) private var lineSpacing = EditorMetrics.defaultLineSpacing
    @AppStorage(SettingsKey.pdfZoom) private var pdfZoom = 0.0
    @AppStorage(SettingsKey.previewJavaScript) private var previewJavaScript = true
    @AppStorage(SettingsKey.imageZoom) private var imageZoom = 0.0

    var body: some View {
        VStack(spacing: 0) {
            if document.isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Opening \(document.displayName)…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = document.errorMessage {
                ContentUnavailableView {
                    Label("The File Couldn’t Be Opened", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if document.diskState != .current {
                    DiskChangeBar(document: document)
                }
                // The fill lives here rather than on each branch below, so
                // every one of them inherits it — including the two empty
                // placeholders, which used to shrink to their ideal size and
                // drag the status bar up into the middle of the window with
                // them. The loading and error branches above say the same
                // thing for themselves.
                editorContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            statusBar
        }
    }

    @ViewBuilder
    private var editorContent: some View {
        switch document.kind {
        case .rich:
            VStack(spacing: 0) {
                FormatBar(controller: document.formatting)
                RichTextEditor(document: document)
            }

        case .pdf:
            if let session = document.pdfSession {
                PDFViewer(session: session, zoom: $pdfZoom)
                    .overlay(alignment: .top) { RecognitionBanner(recognition: document.recognition) }
            } else {
                ContentUnavailableView("Empty PDF", systemImage: "doc")
            }

        case .image:
            if let image = document.image {
                ImageViewer(document: image, zoom: $imageZoom)
                    .overlay(alignment: .top) { RecognitionBanner(recognition: document.recognition) }
            } else {
                ContentUnavailableView("Empty Image", systemImage: "photo")
            }

        case .plain:
            plainContent
        }
    }

    @ViewBuilder
    private var plainContent: some View {
        plainPanes
            .task(id: MarkdownSource(text: document.text, isMarkdown: document.previewKind == .markdown)) {
                guard document.previewKind == .markdown else { return }
                await document.markdown.update(with: document.text)
            }
    }

    /// What the parse depends on: the text, and whether it's Markdown at all.
    private struct MarkdownSource: Equatable {
        let text: String
        let isMarkdown: Bool
    }

    @ViewBuilder
    private var plainPanes: some View {
        if document.supportsPreview {
            switch document.previewMode {
            case .source:
                codeEditor
            case .split:
                HSplitView {
                    codeEditor.frame(minWidth: 280)
                    preview.frame(minWidth: 280)
                }
            case .preview:
                preview
            }
        } else {
            codeEditor
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch document.previewKind {
        case .html:
            HTMLPreview(
                html: document.text,
                directory: document.resourceDirectory,
                documentName: document.displayName,
                allowsJavaScript: previewJavaScript
            )
        case .svg:
            SVGPreview(svg: document.text)
        case .markdown, .none:
            MarkdownPreview(
                session: document.markdown,
                directory: document.resourceDirectory,
                toggleTask: { line in
                    guard let text = MarkdownDocument.togglingTask(onLine: line, in: document.text) else { return }
                    document.text = text
                }
            )
        }
    }

    /// The settings in force for *this* document: the globals, with any
    /// file-type preset for its language laid over the top.
    private var settings: EffectiveEditorSettings {
        EffectiveEditorSettings(
            preset: presets.preset(for: document.language),
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            wordWrap: wordWrap
        )
    }

    private var codeEditor: some View {
        CodeEditor(
            text: $document.text,
            language: document.language,
            fontSize: settings.fontSize,
            fontName: settings.fontName,
            wordWrap: settings.wordWrap,
            translucent: translucent,
            theme: themes.current,
            showsLineNumbers: showLineNumbers,
            lineSpacing: settings.lineSpacing,
            highlightsCurrentLine: highlightCurrentLine,
            place: document.place,
            cursorPosition: { line, column in
                document.cursorLine = line
                document.cursorColumn = column
            },
            scrolledToLine: document.previewKind == .markdown && document.previewMode == .split
                ? { document.markdown.sourceScrolled.send($0) }
                : nil
        )
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(document.language.tint)
                .frame(width: 6, height: 6)

            if document.kind == .plain {
                languagePicker
            } else {
                Text(originLabel)
            }

            if let note = document.imageNote {
                Text("·")
                Label(note, systemImage: "photo.badge.exclamationmark")
                    .help("macOS can’t write pictures into a Word file. Saving creates a copy "
                        + "without them, so the original keeps its images.")
            } else if document.kind == .image, let image = document.image {
                Text("·")
                Text(image.summary)
            } else if document.needsSaveAs, document.kind != .plain {
                Text("·")
                // A PDF with nowhere to save back to is either one this
                // engine won't write into or one that has never been on disk,
                // and "Read only" is only true of the first.
                Text(document.kind == .pdf
                    ? (document.isUnsaved ? "Not saved yet" : "Read only")
                    : "Saves as a Word copy")
            }

            if document.kind == .rich, !document.unsupportedFeatures.isEmpty {
                Text("·")
                Label("Some content can’t be edited", systemImage: "exclamationmark.triangle")
                    .help("This Word document has \(document.unsupportedFeatures.joined(separator: ", ")), which "
                        + "betterTextEdit can’t keep. You’ll be asked before saving over the original.")
            }

            Spacer()

            if document.kind == .pdf {
                if let pdf = document.pdf {
                    Text("\(pdf.pageCount) \(pdf.pageCount == 1 ? "page" : "pages")")
                        .monospacedDigit()
                }
            } else if document.kind == .image {
                if let image = document.image, image.isAnimated {
                    Text("\(image.frames.count) frames").monospacedDigit()
                }
            } else {
                if document.previewKind == .markdown {
                    MarkdownStatus(document: document, session: document.markdown)
                    Text("·")
                }
                if document.kind == .plain {
                    textFormatMenu
                    Text("·")
                }
                Text("Line \(document.cursorLine), Column \(document.cursorColumn)")
                    .monospacedDigit()
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 24)
        // The bottom half of the same idea as the tab band: matching recess,
        // matching hairline, so the editor canvas reads as the thing held
        // between them rather than as everything that isn't a control.
        .background(themes.current.recess)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(themes.current.edge)
                .frame(height: 1)
        }
    }

    /// The file's encoding and line endings, and a way to change either — the
    /// way BBEdit and VS Code put them in the status bar. Picking one changes
    /// how the next save writes the file; reopening reads it again from disk,
    /// for a file whose encoding was guessed wrong.
    private var textFormatMenu: some View {
        Menu {
            Section("Save With Encoding") {
                ForEach(TextFileFormat.Encoding.allCases) { encoding in
                    item(named: encoding.name, selected: document.textFormat.encoding == encoding) {
                        document.textFormat.encoding = encoding
                        if !encoding.isUnicode { document.textFormat.byteOrderMark = false }
                    }
                }
            }
            if document.textFormat.encoding == .utf8 {
                Toggle("Byte Order Mark", isOn: $document.textFormat.byteOrderMark)
            }
            Section("Line Endings") {
                ForEach(TextFileFormat.LineEnding.allCases) { ending in
                    item(named: ending.name, selected: document.textFormat.lineEnding == ending) {
                        document.textFormat.lineEnding = ending
                    }
                }
            }
            if document.sourceURL != nil {
                Menu("Reopen With Encoding") {
                    ForEach(TextFileFormat.Encoding.allCases) { encoding in
                        Button(encoding.name) { AppModel.shared.reopen(document, encoding: encoding) }
                    }
                }
            }
        } label: {
            Text("\(document.textFormat.label) · \(document.textFormat.lineEnding.label)")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("How this file is encoded on disk, and its line endings")
    }

    /// What the editor thinks this text is, and a way to say otherwise.
    ///
    /// Detection is a guess, and a guess the user can't correct is an
    /// annoyance — so the label that reports it is also the control that
    /// overrides it, the way Xcode and BBEdit put the language in the status
    /// bar. "Automatic" hands it back.
    private var languagePicker: some View {
        Menu {
            item(named: automaticTitle, selected: document.chosenLanguage == nil) {
                document.setLanguage(nil)
            }
            Divider()
            ForEach(FileLanguage.selectable) { language in
                item(named: language.rawValue, selected: document.chosenLanguage == language) {
                    document.setLanguage(language)
                }
            }
        } label: {
            Text(originLabel)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("The language this file is highlighted and previewed as")
    }

    private var automaticTitle: String {
        document.languageWasDetected
            ? "Automatic (\(document.language.rawValue))"
            : "Automatic"
    }

    private func item(named title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    /// For an imported document, the format it came from is more useful than
    /// the generic kind — "Word document" beats "Formatted Text".
    private var originLabel: String {
        if document.kind != .plain, let format = document.importedFormat {
            return format.displayName
        }
        return document.language.rawValue
    }
}

// MARK: - Markdown

/// The headings, to jump between, and how many words there are.
///
/// A menu in the status bar rather than a panel down the side: it takes no room
/// until it's wanted, and a document's outline is mostly wanted for a second.
private struct MarkdownStatus: View {
    let document: EditorDocument
    @ObservedObject var session: MarkdownSession

    var body: some View {
        if !session.parsed.headings.isEmpty {
            Menu("Outline") {
                ForEach(session.parsed.headings) { heading in
                    Button(String(repeating: "    ", count: heading.level - topLevel) + heading.title) {
                        NotificationCenter.default.post(name: .editorGoToLine, object: heading.line)
                        // With no source showing, there's only the preview to move.
                        session.sourceScrolled.send(heading.line)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Jump to a heading")
            Text("·")
        }
        Text("\(session.parsed.wordCount) \(session.parsed.wordCount == 1 ? "word" : "words")")
            .monospacedDigit()
    }

    private var topLevel: Int {
        session.parsed.headings.map(\.level).min() ?? 1
    }
}

// MARK: - Changes on disk

/// Says that the file is no longer the one that was opened, and what can be
/// done about it. Only shown when there's a decision to make: text with no
/// changes here just catches up on its own.
private struct DiskChangeBar: View {
    @ObservedObject var document: EditorDocument

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            switch document.diskState {
            case .missing:
                Text("This file has been moved or deleted. Saving will put it back.")
                Spacer()
            case .changed, .current:
                Text("Another app has changed this file.")
                Spacer()
                Button("Keep This Version") { document.keepOverDisk() }
                Button(document.isModified ? "Discard Mine and Reload" : "Reload") {
                    AppModel.shared.reloadFromDisk(document)
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.yellow.opacity(0.14))
        .overlay(alignment: .bottom) { Divider() }
    }
}
