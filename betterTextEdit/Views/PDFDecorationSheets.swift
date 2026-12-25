import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The two sheets a document is stamped from: running heads, and the mark
/// across the middle.
///
/// Two sheets and one decoration. A page carries a single decoration stream so
/// that a single `/PieceInfo` entry can name it and a single act can take it
/// off, which means the header, the footer and the watermark are one thing in
/// the file however many places they are typed in. So both sheets edit a copy
/// of the whole of it and both write the whole of it: opening the watermark
/// sheet and applying does not lose the header, because the header went along
/// with it.
///
/// Each sheet works on a copy rather than on the settings themselves, the way
/// the page-boxes sheet does. That is what lets Cancel mean cancel — and the
/// copy is written back on Apply, so the next opening starts where the last one
/// left off.
///
/// Nothing here writes to the document. The engine does the whole of it in one
/// revision, and everything on this side is the shape of the question.

// MARK: - Running heads

/// The header and footer, three slots each.
struct PDFRunningHeadSheet: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState
    @Environment(\.dismiss) private var dismiss

    @State private var draft = PDFDecorationWriter.Decoration()

    private static let width: CGFloat = 520

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Header & Footer")
                .font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Header")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    slots($draft.header)
                }
                GridRow {
                    Text("Footer")
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    slots($draft.footer)
                }
            }
            .font(.callout)

            PDFDecorationNote(
                "<<page>> becomes the page’s own number and <<pages>> how many there are, "
                    + "so “<<page>> of <<pages>>” reads “3 of 12” on page three of twelve."
            )

            Divider()

            HStack(spacing: 10) {
                PDFDecorationFace(choice: $draft.font)
                Divider().frame(height: 16)
                Text("Size")
                    .foregroundStyle(.secondary)
                PDFDecorationNumber(value: $draft.size, width: 50)
                ColorPicker("", selection: colour($draft.color), supportsOpacity: false)
                    .labelsHidden()
                Divider().frame(height: 16)
                Text("Margin")
                    .foregroundStyle(.secondary)
                PDFDecorationNumber(value: $draft.margin, width: 54)
                Text("pt")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)

            PDFDecorationScope(session: session, chrome: chrome)

            PDFDecorationNote(
                "A page carries one stamp: whatever is here goes on together with the watermark, "
                    + "and “Remove Headers, Footers & Watermarks” takes all of it off again."
            )

            PDFDecorationButtons(
                session: session, chrome: chrome, draft: draft,
                canApply: !draft.isEmpty && draft.font != nil
            ) { dismiss() }
        }
        .padding(18)
        .frame(width: Self.width)
        .onAppear { draft = seeded(chrome.decoration) }
    }

    private func slots(_ band: Binding<PDFDecorationWriter.Band>) -> some View {
        HStack(spacing: 6) {
            field("Left", band.left)
            field("Centre", band.centred)
            field("Right", band.right)
        }
    }

    private func field(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Watermarks

/// The mark across the middle of the page: a word, or a picture.
struct PDFWatermarkSheet: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState
    @Environment(\.dismiss) private var dismiss

    /// What the mark is. Held apart from the mark itself so that switching to
    /// None and back does not lose the angle and the opacity that were set.
    private enum Kind: String, CaseIterable, Identifiable {
        case none
        case text
        case picture

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: "None"
            case .text: "Text"
            case .picture: "Picture"
            }
        }
    }

    @State private var draft = PDFDecorationWriter.Decoration()
    @State private var kind = Kind.text
    @State private var watermark = PDFDecorationWriter.Watermark(content: .text("DRAFT"))
    /// What was picked off disk, kept for its name — the bytes are already in
    /// the watermark and the file may be moved out from under us before Apply.
    @State private var picture: URL?
    @State private var failure: String?

    private static let width: CGFloat = 520

    /// The decoration as the fields have it, which is the draft with whatever
    /// the mark currently is put back into it.
    private var composed: PDFDecorationWriter.Decoration {
        var out = draft
        out.watermark = kind == .none ? nil : watermark
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Watermark")
                .font(.headline)

            Picker("", selection: $kind) {
                ForEach(Kind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch kind {
            case .none:
                PDFDecorationNote("No watermark. Applying takes off the one the page carries.")
            case .text:
                wording
            case .picture:
                choosing
            }

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if kind != .none {
                Divider()
                dials
            }

            PDFDecorationScope(session: session, chrome: chrome)

            PDFDecorationNote(
                "A watermark is drawn over the page, not under it. What is added to a page is "
                    + "painted last, and a page's stamp is one stream so that one entry in the "
                    + "file can name it and one act can take it off — putting this underneath "
                    + "would mean a second stream painted first, which the header on the same "
                    + "page would have to go under as well. Opacity is what keeps it out of the "
                    + "way of the words instead."
            )

            PDFDecorationButtons(
                session: session, chrome: chrome, draft: composed,
                canApply: canApply
            ) { dismiss() }
        }
        .padding(18)
        .frame(width: Self.width)
        .onAppear { open() }
    }

    /// Applying "None" is only worth offering where it would change something,
    /// which is where a header is going on with it.
    private var canApply: Bool {
        !composed.isEmpty && composed.font != nil
    }

    private var wording: some View {
        HStack(spacing: 10) {
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
            Text("Size")
                .foregroundStyle(.secondary)
            PDFDecorationNumber(value: $watermark.size, width: 54)
            ColorPicker("", selection: colour($watermark.color), supportsOpacity: false)
                .labelsHidden()
        }
        .font(.callout)
    }

    private var choosing: some View {
        HStack(spacing: 10) {
            Button("Choose Picture…") { choose() }
            Text(picture?.lastPathComponent ?? "Nothing picked")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text("Size")
                .foregroundStyle(.secondary)
            Slider(value: $watermark.scale, in: 0.1 ... 1)
                .frame(width: 110)
            Text(percent(watermark.scale))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
        .font(.callout)
    }

    private var dials: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Angle")
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.trailing)
                Slider(value: $watermark.angle, in: -90 ... 90, step: 1)
                Text("\(Int(watermark.angle))°")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }
            GridRow {
                Text("Opacity")
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.trailing)
                Slider(value: $watermark.opacity, in: 0.05 ... 1)
                Text(percent(watermark.opacity))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }
        }
        .font(.callout)
    }

    private var text: Binding<String> {
        Binding(
            get: {
                if case let .text(said) = watermark.content { return said }
                return ""
            },
            set: { watermark.content = .text($0) }
        )
    }

    private func percent(_ value: CGFloat) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private func open() {
        draft = seeded(chrome.decoration)
        guard let carried = chrome.decoration.watermark else { return }
        watermark = carried
        kind = if case .image = carried.content { .picture } else { .text }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Watermark"
        panel.message = "Choose a picture to stamp across the page."
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.image]

        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Read here rather than at Apply: a picture picked and then moved is a
        // failure nobody could act on by the time the sheet has gone.
        guard let bytes = try? Data(contentsOf: url) else {
            failure = "That picture couldn’t be read."
            return
        }
        failure = nil
        picture = url
        watermark.content = .image(bytes)
    }
}

// MARK: - Pieces both sheets carry

/// Which pages the stamp goes on.
///
/// Held on the chrome rather than in either sheet, because it is a statement
/// about the document rather than about the header or the watermark, and
/// answering it twice would be answering it twice.
private struct PDFDecorationScope: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState

    var body: some View {
        HStack(spacing: 8) {
            Text("Pages")
                .foregroundStyle(.secondary)
            Picker("", selection: $chrome.decorationScope) {
                ForEach(PDFDecorationWriter.Pages.Kind.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            if chrome.decorationScope == .range {
                number($chrome.decorationFirst)
                Text("to")
                    .foregroundStyle(.secondary)
                number($chrome.decorationLast)
            }

            Spacer(minLength: 0)
            Text(counted)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .onAppear {
            // The range starts as the whole document, which is the only
            // sensible thing for it to say before anybody has narrowed it.
            if chrome.decorationLast < 1 {
                chrome.decorationLast = max(session.document.pageCount, 1)
            }
        }
    }

    private var counted: String {
        let pages = chrome.decorationPages.indices(of: session.document.pageCount).count
        return pages == 1 ? "1 page" : "\(pages) pages"
    }

    private func number(_ value: Binding<Int>) -> some View {
        TextField("", value: value, format: .number)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 46)
    }
}

/// The face the whole decoration is set in — one for the document, since one
/// font program is embedded and named from every stamped page.
private struct PDFDecorationFace: View {
    @Binding var choice: PDFFontEmbedder.Choice?

    private var families: [String] {
        Array(Set(PDFFontEmbedder.availableFonts().map(\.familyName))).sorted()
    }

    private var styles: [PDFFontEmbedder.Choice] {
        PDFFontEmbedder.availableFonts().filter { $0.familyName == choice?.familyName }
    }

    var body: some View {
        Picker("", selection: family) {
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .frame(width: 150)

        Picker("", selection: style) {
            ForEach(styles) { Text($0.displayName).tag($0.displayName) }
        }
        .labelsHidden()
        .frame(width: 120)
        .disabled(styles.count < 2)
    }

    private var family: Binding<String> {
        Binding(
            get: { choice?.familyName ?? "" },
            set: { picked in
                // The regular member first, so picking a family does not land on
                // whichever weight happens to sort first.
                let members = PDFFontEmbedder.availableFonts().filter { $0.familyName == picked }
                choice = members.first { !$0.isBold && !$0.isItalic } ?? members.first ?? choice
            }
        )
    }

    private var style: Binding<String> {
        Binding(
            get: { choice?.displayName ?? "" },
            set: { picked in
                choice = styles.first { $0.displayName == picked } ?? choice
            }
        )
    }
}

/// Save as Preset, Cancel, Remove and Apply, which both sheets end with.
private struct PDFDecorationButtons: View {
    @ObservedObject var session: PDFEditSession
    let chrome: PDFChromeState
    let draft: PDFDecorationWriter.Decoration
    let canApply: Bool
    let dismiss: () -> Void

    /// What a preset is being called, while it is being asked for.
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        HStack(spacing: 8) {
            // Kept rather than applied: the same fields, saved under a name so
            // that "Batch Process Folder" can put them on a folder of documents
            // that are not open. What is saved is what is here — the header,
            // the footer, the watermark and the page range together — because
            // that is what a page carries and what one act takes off.
            Button("Save as Preset…") {
                name = ""
                isNaming = true
            }
            .disabled(!canApply)
            .help("Keep this header, footer and watermark for Batch Process Folder")
            .alert("Save as Preset", isPresented: $isNaming) {
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("Saving under a name that is already used replaces that preset.")
            }

            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Remove") {
                dismiss()
                chrome.commitOpenEdit()
                session.removeDecorations()
            }
            .disabled(!session.hasDecorations)
            .help("Take every header, footer and watermark this app put on this document off again")
            Button("Apply") {
                let pages = chrome.decorationPages.indices(of: session.document.pageCount)
                chrome.decoration = draft
                dismiss()
                chrome.commitOpenEdit()
                session.decorate(draft, on: pages)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canApply)
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        PDFDecorationPresets.save(PDFDecorationPreset(
            name: trimmed, decoration: draft, pages: chrome.decorationPages
        ))
    }
}

/// The small grey print, which both sheets carry a good deal of: what a
/// decoration is and is not is worth saying where it is being asked for.
private struct PDFDecorationNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A point size or a margin, typed.
private struct PDFDecorationNumber: View {
    @Binding var value: CGFloat
    let width: CGFloat

    var body: some View {
        // Through a `Double`, which is the only floating-point type a number
        // format is stated over.
        TextField(
            "",
            value: Binding(get: { Double(value) }, set: { value = CGFloat($0) }),
            format: .number.precision(.fractionLength(0 ... 1))
        )
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: width)
    }
}

// MARK: - Odds and ends

/// A decoration with a face in it whatever it arrived with.
///
/// Nothing can be set in no font, and a sheet that opened with the picker blank
/// would be a sheet whose Apply is unavailable for a reason nobody can see.
/// Helvetica because every Mac has it and because it is what a running head has
/// looked like for fifty years.
private func seeded(
    _ decoration: PDFDecorationWriter.Decoration
) -> PDFDecorationWriter.Decoration {
    guard decoration.font == nil else { return decoration }
    var out = decoration
    out.font = PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
        ?? PDFFontEmbedder.availableFonts().first
    return out
}

/// A PDF colour as the colour well speaks it, and back.
private func colour(_ value: Binding<PDFColor>) -> Binding<Color> {
    Binding(
        get: {
            Color(
                red: value.wrappedValue.red,
                green: value.wrappedValue.green,
                blue: value.wrappedValue.blue
            )
        },
        set: { picked in
            let resolved = NSColor(picked).usingColorSpace(.sRGB)
            value.wrappedValue = PDFColor(
                red: resolved?.redComponent ?? 0,
                green: resolved?.greenComponent ?? 0,
                blue: resolved?.blueComponent ?? 0
            )
        }
    )
}
