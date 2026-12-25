import SwiftUI

@main
struct BetterTextEditApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    init() {
        // No window restoration. Every window shows the one shared `AppModel`,
        // whose tabs aren't saved between launches, so a restored window can
        // only be a duplicate of the same tabs — and each launch after a crash
        // or a forced quit brought back one more copy. SwiftUI's
        // `restorationBehavior(.disabled)` doesn't stop AppKit restoring state
        // it saved earlier, and the app delegate's restoration hook is never
        // consulted for SwiftUI's windows; this is read before either runs.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 720, minHeight: 480)
                .onAppear {
                    appDelegate.connect(to: model)
                }
                .onOpenURL { url in
                    model.open(url)
                }
                // A file opened from Finder while the app is running is an
                // "external event", and unless a window says it can take one,
                // SwiftUI makes a new window for it — another view of the same
                // tabs, one more for every file opened. This window takes them
                // all, so the file arrives as a tab instead.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1180, height: 760)
        // One model drives every window, and its tabs aren't saved between
        // launches — so a restored window could only ever be a second view of
        // the same tabs. Relaunching after a crash used to stack up copies.
        .restorationBehavior(.disabled)
        .commands {
            EditorCommands(model: model)
            PDFCommands(model: model)
        }

        // No `Settings` scene. Settings opens as a tab in the window instead —
        // see `AppModel.showSettings()` — so it sits beside what it's changing
        // rather than floating in a panel over the top of it. That means
        // supplying the ⌘, menu item ourselves; see `EditorCommands`.
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pendingURLs: [URL] = []
    private weak var model: AppModel?
    private var tabCycleMonitor: Any?
    private var hasOfferedUntitledDocument = false
    private var hasRestoredDrafts = false

    @MainActor
    func applicationDidFinishLaunching(_: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Before anything reads a setting: bring forward any that have changed
        // meaning since they were written.
        SettingsMigration.run()
        // Honour the saved theme and Light/Dark choice before any window is
        // drawn, so nothing flashes in the wrong colours on the way in.
        ThemeStore.shared.applyAppearance()
        installTabCycling()
        // Only now that the app is up — see `UpdaterService.start()` for why
        // this can't happen while the singleton is being built.
        UpdaterService.shared.start()
    }

    /// ⌃Tab and ⌃⇧Tab cycle tabs. A menu item can't carry Tab as its shortcut,
    /// so this watches for it directly — and only for that exact chord, so
    /// ordinary tabbing in the editor is untouched.
    private func installTabCycling() {
        tabCycleMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let tabKeyCode: UInt16 = 48
            guard event.keyCode == tabKeyCode,
                  event.modifierFlags.contains(.control),
                  !event.modifierFlags.contains(.command),
                  !event.modifierFlags.contains(.option),
                  let model = self?.model
            else { return event }

            // Local monitors are called on the main thread, as part of event
            // dispatch — the compiler just can't see that from the signature.
            let backwards = event.modifierFlags.contains(.shift)
            MainActor.assumeIsolated {
                if backwards {
                    model.selectPreviousDocument()
                } else {
                    model.selectNextDocument()
                }
            }
            return nil
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        guard let model else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            model.open(url)
        }
    }

    @MainActor
    func connect(to model: AppModel) {
        self.model = model
        if !hasRestoredDrafts {
            hasRestoredDrafts = true
            model.restoreDrafts()
        }
        for url in pendingURLs {
            model.open(url)
        }
        pendingURLs.removeAll()
        offerUntitledDocument(model)
    }

    /// Launch straight into a blank document, the way TextEdit and Notepad do.
    ///
    /// `applicationOpenUntitledFile` would be the tidy hook, but SwiftUI creates
    /// the window itself, so AppKit never asks. Instead this waits a beat for any
    /// file the app was launched *with* to arrive, and only opens a blank
    /// document if nothing did.
    @MainActor
    private func offerUntitledDocument(_ model: AppModel) {
        guard !hasOfferedUntitledDocument else { return }
        hasOfferedUntitledDocument = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if model.documents.isEmpty {
                model.newDocument()
            }
            // Whatever happened — a file opened, or the blank starter was just
            // created — the launch is over, so the welcome screen may show from
            // here on.
            model.markLaunchSettled()
        }
    }

    /// Clicking the Dock icon with everything closed gets a blank page too.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        Task { @MainActor in
            if AppModel.shared.documents.isEmpty { AppModel.shared.newDocument() }
        }
        return true
    }

    /// Quitting with unsaved work runs the review every Mac app runs: Review
    /// Changes walks the dirty documents one at a time, Discard Changes gives
    /// them all up, Cancel calls the whole thing off.
    ///
    /// `.terminateNow` / `.terminateCancel` rather than `.terminateLater`,
    /// because `NSAlert.runModal()` has already finished asking by the time
    /// this returns — there is nothing left to wait for, and a reply posted
    /// later is a reply that can be forgotten to post.
    @MainActor
    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.hasUnsavedDocuments else { return .terminateNow }
        guard model.reviewUnsavedChanges(before: .quitting) else { return .terminateCancel }
        // Anything still unsaved was let go on purpose, so it shouldn't be back
        // at the next launch.
        DraftStore.standard.finish(.removeAll)
        return .terminateNow
    }
}

struct EditorCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject private var themes = ThemeStore.shared
    @ObservedObject private var recents = RecentDocuments.shared
    @ObservedObject private var updater = UpdaterService.shared
    @AppStorage(SettingsKey.wordWrap) private var wordWrap = false
    @AppStorage(SettingsKey.fontSize) private var fontSize = EditorMetrics.defaultFontSize
    @AppStorage(SettingsKey.sidebarVisible) private var sidebarVisible = false

    // Every one of these reads `model.selection` rather than
    // `model.selectedDocument`: `kind`, `language` and the rest are published
    // by the document, and a `Commands` struct observing only the model never
    // hears them. `AppModel` watches the selected document and republishes the
    // answers, so picking Markdown by hand lights up View ▸ Preview there and
    // then instead of whenever something unrelated next touches the model.

    private var hasPreview: Bool {
        model.selection.supportsPreview
    }

    private var isRich: Bool {
        model.selection.kind == .rich
    }

    /// Markdown with its source on screen to edit.
    private var isMarkdown: Bool {
        guard let document = model.selectedDocument else { return false }
        return document.previewKind == .markdown && document.previewMode != .preview
    }

    /// Bold means bold whichever kind of document is open: formatting in one
    /// that has it, and asterisks in one that's spelled with them.
    private func format(_ command: MarkdownCommand, rich: (RichTextController) -> Void = { _ in }) {
        if let formatting {
            rich(formatting)
        } else {
            NotificationCenter.default.post(name: .editorMarkdownCommand, object: command)
        }
    }

    private var isPDF: Bool {
        model.selection.kind == .pdf
    }

    private var isSVG: Bool {
        model.selection.isSVG
    }

    private var isImage: Bool {
        model.selectedDocument?.kind == .image
    }

    private var canSave: Bool {
        model.selection.canBeSaved
    }

    /// True for the tabs where ⌘+ and ⌘- mean zoom rather than type size — a
    /// page and a picture, both of which are shown at a scale rather than set
    /// in a font.
    private var zooms: Bool {
        model.selection.kind == .pdf || model.selection.kind == .image
    }

    private var formatting: RichTextController? {
        guard let document = model.selectedDocument, document.kind == .rich else { return nil }
        return document.formatting
    }

    var body: some Commands {
        // Straight under "About betterTextEdit", which is where every Mac app
        // puts it and so the first place anyone looks.
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }

        // The app menu's Settings item, which normally comes free with a
        // `Settings` scene. There isn't one — Settings is a tab — so the menu
        // item and its ⌘, are supplied here instead.
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { model.showSettings() }
                .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(replacing: .newItem) {
            // The same blank document under both of the chords people arrive
            // with: ⌘N from every text editor, ⌘T from every tabbed app. A menu
            // item carries exactly one shortcut, so the second chord needs a
            // second item — and both names are true here, since a new file in
            // this app *is* a new tab.
            Button("New File") { model.newDocument() }
                .keyboardShortcut("n", modifiers: .command)
            Button("New Tab") { model.newDocument() }
                .keyboardShortcut("t", modifiers: .command)
            Button("Open…") { model.showOpenPanel() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Open Folder…") { model.chooseSidebarFolder() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            recentMenu

            Divider()

            // Three ways into the same review sheet, because they are three
            // ways of getting paper into a Mac and not three features: a folder
            // of pictures, a scanner, and a phone held over the page.
            Button("Combine Files into PDF…") { model.combineFiles() }
            Button("New PDF from Images…") { model.newPDFFromImages() }
            Button("Import from Scanner…") { model.newPDFFromScanner() }
            Button("Capture Pages…") { model.newPDFFromCapture() }

            Divider()

            // Nothing to do with the open document, and deliberately not on
            // the PDF toolbar for that reason: what it works on is a folder,
            // and the one thing it must never be mistaken for is an edit to
            // what is on screen.
            Button("Batch Process Folder…") { model.batchProcessFolder() }

            Divider()

            // Closes the tab first; the window only goes once the tabs are gone.
            Button("Close") { model.closeSelectedOrWindow() }
                .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save") { model.saveSelected() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!canSave)
            Button("Save As…") { model.saveSelectedAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!canSave)
        }

        CommandGroup(replacing: .printItem) {
            Button("Print…") { model.printSelected() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(model.selectedDocument == nil || model.selectedDocument?.isLoading == true)
        }

        CommandGroup(after: .textEditing) {
            Button("Find…") {
                NotificationCenter.default.post(name: .editorShowFind, object: nil)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(model.selectedDocument == nil)
        }

        // The View menu.
        CommandGroup(after: .toolbar) {
            Button(sidebarVisible ? "Hide File Browser" : "Show File Browser") {
                sidebarVisible.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Divider()

            // ⌥⌘ rather than plain ⌘, which now belongs to the tabs.
            Button("Source") { model.selectedDocument?.previewMode = .source }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(!hasPreview)
            Button("Split") { model.selectedDocument?.previewMode = .split }
                .keyboardShortcut("2", modifiers: [.command, .option])
                .disabled(!hasPreview)
            Button("Preview") { model.selectedDocument?.previewMode = .preview }
                .keyboardShortcut("3", modifiers: [.command, .option])
                .disabled(!hasPreview)

            Divider()

            Toggle("Wrap Lines", isOn: $wordWrap)

            Divider()

            themeMenu

            Divider()

            zoomItems

            Divider()
        }

        CommandMenu("Format") {
            // ⇧⌘T rather than the ⌘T TextEdit uses: this panel only ever
            // applies to a rich-text document, and the plain chord is worth
            // more as New Tab, which works whatever is open. Not ⌥⌘T either —
            // that's the View menu's Show Toolbar, and the first matching item
            // in menu order is the one that fires, so Show Fonts would never
            // see it. ⇧⌘T also puts it beside Show Colours on ⇧⌘C.
            Button("Show Fonts") { formatting?.showFontPanel() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!isRich)
            Button("Show Colours") { formatting?.showColorPanel() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!isRich)

            Divider()

            Button("Bold") { format(.bold) { $0.toggleBold() } }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!isRich && !isMarkdown)
            Button("Italic") { format(.italic) { $0.toggleItalic() } }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!isRich && !isMarkdown)
            Button("Underline") { formatting?.toggleUnderline() }
                .keyboardShortcut("u", modifiers: .command)
                .disabled(!isRich)
            Button("Strikethrough") { format(.strikethrough) }
                .disabled(!isMarkdown)
            Button("Code") { format(.code) }
                .disabled(!isMarkdown)
            Button("Link") { format(.link) }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(!isMarkdown)

            Divider()

            Button("Bigger") { formatting?.nudgeSize(by: 1) }
                .disabled(!isRich)
            Button("Smaller") { formatting?.nudgeSize(by: -1) }
                .disabled(!isRich)

            Divider()

            Button("Align Left") { formatting?.setAlignment(.left) }
                .keyboardShortcut("{", modifiers: .command)
                .disabled(!isRich)
            Button("Centre") { formatting?.setAlignment(.center) }
                .keyboardShortcut("|", modifiers: .command)
                .disabled(!isRich)
            Button("Align Right") { formatting?.setAlignment(.right) }
                .keyboardShortcut("}", modifiers: .command)
                .disabled(!isRich)
            Button("Justify") { formatting?.setAlignment(.justified) }
                .disabled(!isRich)

            Divider()

            Button("Format JSON") { model.formatSelectedJSON() }
                .keyboardShortcut("f", modifiers: [.command, .option, .shift])
                .disabled(model.selection.language != .json)
        }

        // The Window menu, where macOS keeps tab navigation.
        CommandGroup(after: .windowList) {
            Divider()

            Button("Show Next Tab") { model.selectNextDocument() }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(model.tabIDs.count < 2)
            Button("Show Previous Tab") { model.selectPreviousDocument() }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(model.tabIDs.count < 2)

            if !model.documents.isEmpty {
                Divider()
                // ⌘1…⌘9 jump straight to a tab, listed by name the way Safari
                // lists its windows.
                ForEach(Array(model.documents.prefix(9).enumerated()), id: \.element.id) { index, document in
                    Button(document.displayName) { model.selectDocument(at: index) }
                        .keyboardShortcut(
                            KeyEquivalent(Character("\(index + 1)")),
                            modifiers: .command
                        )
                }
            }
        }

        CommandMenu("Convert") {
            Button("Extract Text from PDF") { model.extractTextFromPDF() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!isPDF)
            // The same reading, written straight out to a file rather than into
            // a tab: what a word processor is being handed is the outline, and
            // Rich Text is the format that carries one everywhere.
            Button("Export as RTF…") { model.exportPDFAsRTF() }
                .disabled(!isPDF)
            Button("Export Pages as Images…") { model.exportPDFPagesAsImages() }
                .disabled(!isPDF)
            Button("Export All Images…") { model.exportAllPDFImages() }
                .disabled(!isPDF)
            Button("Convert to Markdown") { model.convertToMarkdown() }
                .disabled(!isRich && !isPDF)
            Button("Copy Markdown as Rich Text") { model.copyMarkdownAsRichText() }
                .disabled(model.selectedDocument?.previewKind != .markdown)
            Button("Recognise Text in Image") { model.recognizeTextInImage() }
                .disabled(!isImage)

            Divider()

            Button("Export SVG as PNG…") { model.exportSVGAsPNG() }
                .disabled(!isSVG)
        }
    }

    /// ⌘+, ⌘- and ⌘0, aimed at whatever the selected tab actually shows.
    ///
    /// A page and a picture are shown at a scale, so the three zoom; text is
    /// set in a font, so they change its size. Both the names and the targets
    /// follow the selection, because a menu item that says Bigger and quietly
    /// resizes a font the visible document doesn't use is worse than one that
    /// is simply missing.
    ///
    /// The zooming half goes out as a notification rather than writing the
    /// stored zoom itself: stepping up out of "fit" has to carry on from the
    /// size the page is *being shown at*, and only the viewer knows that. ⌘0
    /// fits rather than going to 100% — for a document you are reading, the
    /// page in the window is the useful place to get back to, and it is what
    /// Acrobat's ⌘0 does. 100% stays a click away on the bar underneath, which
    /// is where ⌘9 would have gone had the Window menu not already spent it on
    /// the ninth tab.
    @ViewBuilder
    private var zoomItems: some View {
        if zooms {
            Button("Zoom In") { NotificationCenter.default.post(name: .editorZoomIn, object: nil) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Zoom Out") { NotificationCenter.default.post(name: .editorZoomOut, object: nil) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Zoom to Fit") { NotificationCenter.default.post(name: .editorZoomToFit, object: nil) }
                .keyboardShortcut("0", modifiers: .command)
        } else {
            Button("Bigger") { fontSize = EditorMetrics.bigger(than: fontSize) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Smaller") { fontSize = EditorMetrics.smaller(than: fontSize) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { fontSize = EditorMetrics.defaultFontSize }
                .keyboardShortcut("0", modifiers: .command)
        }
    }

    /// The files opened lately, straight under Open… where every Mac app keeps
    /// them.
    ///
    /// The whole submenu goes dim when the list is empty rather than opening
    /// onto a lone Clear Menu with nothing to clear.
    private var recentMenu: some View {
        let entries = recents.entries
        return Menu("Open Recent") {
            ForEach(entries) { entry in
                Button(entry.name) { model.openRecent(entry.url) }
                    .help(entry.location)
            }

            if !entries.isEmpty {
                Divider()
                Button("Clear Menu") { recents.clear() }
            }
        }
        .disabled(entries.isEmpty)
    }

    /// Switching theme without a trip to Settings. Grouped the way the gallery
    /// groups them, so the two read the same way.
    private var themeMenu: some View {
        Menu("Theme") {
            themeItem(BuiltInThemes.system)

            Section("Dark") {
                ForEach(BuiltInThemes.dark) { themeItem($0) }
            }

            Section("Light") {
                ForEach(BuiltInThemes.light) { themeItem($0) }
            }

            if !themes.imported.isEmpty {
                Section("Imported") {
                    ForEach(themes.imported) { themeItem($0) }
                }
            }
        }
    }

    private func themeItem(_ theme: EditorTheme) -> some View {
        Button {
            themes.selectedID = theme.id
        } label: {
            // A checkmark rather than a state toggle: this is a one-of-many
            // choice, and that's how macOS spells one in a menu.
            if themes.selectedID == theme.id {
                Label(theme.name, systemImage: "checkmark")
            } else {
                Text(theme.name)
            }
        }
    }
}

extension Notification.Name {
    static let editorShowFind = Notification.Name("betterTextEdit.editorShowFind")
    /// Carries a `MarkdownCommand`.
    static let editorMarkdownCommand = Notification.Name("betterTextEdit.editorMarkdownCommand")
    /// Carries the one-based line to go to.
    static let editorGoToLine = Notification.Name("betterTextEdit.editorGoToLine")

    // The View menu's zoom items, for the viewers that answer them. A menu item
    // has no view to aim at, so — exactly as ⌘F does — every viewer is told and
    // the one on screen acts.
    static let editorZoomIn = Notification.Name("betterTextEdit.editorZoomIn")
    static let editorZoomOut = Notification.Name("betterTextEdit.editorZoomOut")
    static let editorZoomToFit = Notification.Name("betterTextEdit.editorZoomToFit")
}

/// Formatting the Format menu can apply to Markdown source.
enum MarkdownCommand {
    case bold, italic, strikethrough, code, link
}
