import AppKit
import PDFKit
import SwiftUI

/// The state behind editing one paragraph in place: the text as it's being
/// typed, the font it will be set in, its size and colour.
///
/// It sits between three things that all have to agree — the field the caret is
/// in, the format bar in the strip below the page, and the commit that writes
/// the file — so all three read and write the same object rather than passing
/// copies around and drifting out of sync.
@MainActor
final class PDFInlineEditState: ObservableObject {
    @Published var text = ""
    /// Reuse the font already in the file. On whenever that font can set what
    /// has been typed, because then the edit leaves no trace at all.
    @Published var useOriginalFont = true
    /// The resource key of another font the file already carries, when one has
    /// been picked in place of embedding an installed face — `F1`, the way the
    /// page's own operators name it. Nil for an installed face, and `family`
    /// and `style` go on naming one either way, so there is still something to
    /// embed when the picked resource turns out not to cover what was finally
    /// typed.
    @Published var documentFontResource: String?
    @Published var family = ""
    @Published var style = ""
    @Published var size: CGFloat = 12
    /// The ink everything added to a page starts in — text typed into a box,
    /// and the marks a form is filled in with, which share this well because
    /// they are the same person adding to the same sheet. Near-black rather
    /// than black, for the reason `PDFMarkWriter.ink` gives.
    @Published var color = Color(
        red: PDFMarkWriter.ink.red, green: PDFMarkWriter.ink.green, blue: PDFMarkWriter.ink.blue
    )
    /// Which edge the lines are set against. Part of the frame rather than of
    /// the text, so it is written by the same commit a move is: re-aligning a
    /// paragraph is re-laying it out in the column it already has.
    @Published var alignment = PDFTextBlock.Alignment.left

    /// How many lines the text currently occupies, and how many the paragraph
    /// had to begin with. The difference is what the page has to make room for,
    /// and it is worth saying out loud before the edit is committed.
    @Published var lineCount = 1
    @Published var originalLineCount = 1

    /// The paragraph being edited, and the file's own colour for it, so "did
    /// the colour change" has something to compare against.
    private(set) var block: PDFTextBlock?
    private(set) var originalColor = PDFColor.black

    /// Whether what is being typed is going into a box drawn on the page rather
    /// than over a paragraph that was already on it.
    ///
    /// Published, because the strip below the page shows the format bar for
    /// whatever is open, and a box is open with nothing on the page selected.
    @Published private(set) var isPlacing = false

    /// What the field on the page does when the bar asks for it.
    ///
    /// The bar is in the strip under the page and the field is up on the line,
    /// so neither can hold the other. They meet here instead.
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRestyle: (() -> Void)?

    func begin(_ block: PDFTextBlock, suggestion: PDFFontEmbedder.Choice?) {
        self.block = block
        isPlacing = false
        originalColor = block.color
        text = block.text
        // The size as it appears, not as the file declares it — see
        // `PDFTextBlock.sizeRatio` for why those differ so often.
        size = block.renderedSize
        color = Color(red: block.color.red, green: block.color.green, blue: block.color.blue)
        alignment = block.alignment
        useOriginalFont = true
        documentFontResource = nil
        family = suggestion?.familyName ?? ""
        style = suggestion?.displayName ?? ""
        lineCount = block.lines.count
        originalLineCount = block.lines.count
    }

    /// Starts on text the page does not have yet.
    ///
    /// Nothing is inherited, because there is nothing underneath to inherit
    /// from: the face, the size, and the colour are the ones handed in, and the
    /// original-font toggle has no original to offer.
    func beginPlacing(size: CGFloat, color: PDFColor, suggestion: PDFFontEmbedder.Choice?) {
        block = nil
        isPlacing = true
        originalColor = color
        text = ""
        self.size = size
        self.color = Color(red: color.red, green: color.green, blue: color.blue)
        alignment = .left
        useOriginalFont = false
        documentFontResource = nil
        family = suggestion?.familyName ?? ""
        style = suggestion?.displayName ?? ""
        lineCount = 1
        originalLineCount = 1
    }

    /// Lines gained past where the paragraph used to end. They land below it,
    /// over whatever the page already had there. Nothing for a box being typed
    /// into: there is no paragraph behind it for the text to outgrow.
    var overflow: Int { block == nil ? 0 : max(0, lineCount - originalLineCount) }

    func detach() {
        onCommit = nil
        onCancel = nil
        onRestyle = nil
        // The box goes with the field. Nothing on the page stands for it until
        // something has been typed into it and written.
        isPlacing = false
    }

    func commit() { onCommit?() }
    func cancel() { onCancel?() }
    func restyle() { onRestyle?() }

    var asPDFColor: PDFColor {
        let resolved = NSColor(color).usingColorSpace(.sRGB)
        return PDFColor(
            red: resolved?.redComponent ?? 0,
            green: resolved?.greenComponent ?? 0,
            blue: resolved?.blueComponent ?? 0
        )
    }
}

// MARK: - The editor the caret sits in

/// A borderless text view laid out over the paragraph being edited.
///
/// It is styled to match the text underneath — same size, same colour, the same
/// leading between its lines, an opaque background in the page's own colour that
/// hides the original while the replacement is typed over it. It is also set to
/// exactly the column's width, so the text wraps on screen where it will wrap in
/// the file. That is the whole of the "live preview": what you see is where the
/// text will be, at the size it will be, broken where it will break.
///
/// The wrap on screen is measured with the system's copy of the font, and the
/// wrap in the file with the widths the file itself states. They agree closely
/// and not exactly, so a line that ends very near the margin can move a word
/// between the two. The committed file is the authority; the preview is a
/// preview.
///
/// Return commits and Option-Return puts in a line break — the way round that
/// keeps a one-line fix costing one keystroke, which is most edits. Escape
/// abandons. Losing focus deliberately does *not* commit: reaching for the
/// format bar takes focus, and a colour change must not be mistaken for
/// finishing.
///
/// Delete means in here what it means in every other text field: it takes out
/// what is selected, and nothing more. ⌘A then Delete is how anyone clears a
/// field before retyping it, so it cannot also be how a paragraph is taken off
/// the page — the two are one keystroke apart and only one of them is
/// recoverable by carrying on typing. Emptying the field and committing does
/// remove the paragraph, since a paragraph retyped to nothing is a deletion
/// rather than a paragraph set in no font; the menu below is the way to remove
/// one without clearing it first.
final class PDFInlineTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onChange: (() -> Void)?

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        // Measured in the same units the block is placed in, so nothing has to
        // be corrected for padding that isn't in the file.
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false

        super.init(frame: .zero, textContainer: container)
        textContainerInset = .zero
        drawsBackground = true
        isRichText = false
        isEditable = true
        isSelectable = true
        allowsUndo = true
        isVerticallyResizable = false
        isHorizontallyResizable = false
        focusRingType = .none
        // A PDF's text is already set; a second guess at quotes and dashes on
        // top of it would change characters the user did not type.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func insertNewline(_ sender: Any?) { onCommit?() }

    /// What Option-Return arrives as. It is the one that actually breaks the
    /// line, since plain Return has been spent on committing.
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        super.insertNewline(sender)
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// The field's own menu, with the one item on it that acts on the page
    /// rather than on the text — and the one gesture in here that removes a
    /// paragraph outright, which is a thing worth having to mean.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, selectedParagraph != nil else { return menu }
        let item = NSMenuItem(
            title: "Delete Paragraph", action: #selector(deleteParagraph(_:)), keyEquivalent: ""
        )
        item.target = self
        menu.addItem(.separator())
        menu.addItem(item)
        return menu
    }

    @objc private func deleteParagraph(_ sender: Any?) {
        guard let (session, block) = selectedParagraph else { return }
        session.delete(block)
    }

    /// The paragraph this field is laid over, and the session that can take it
    /// away.
    ///
    /// Asked for rather than handed over, because there is nothing here to
    /// hand: the canvas opens a field the moment a paragraph is picked and
    /// tears it down when none is, so the page's selection is always this
    /// field's own paragraph.
    private var selectedParagraph: (session: PDFEditSession, block: PDFTextBlock)? {
        guard let session = (superview as? PDFEditingCanvas)?.session,
              let block = session.selection
        else { return nil }
        return (session, block)
    }

    override func didChangeText() {
        super.didChangeText()
        onChange?()
    }

    /// How many lines the text is currently laid out over — the number the
    /// paragraph would be written as, counted from the layout rather than from
    /// the newlines in the string, so a wrap counts the same as a break.
    var displayedLineCount: Int {
        guard let layout = layoutManager, let container = textContainer else { return 1 }
        layout.ensureLayout(for: container)

        var count = 0
        var index = 0
        var line = NSRange()
        while index < layout.numberOfGlyphs {
            layout.lineFragmentRect(forGlyphAt: index, effectiveRange: &line)
            index = NSMaxRange(line)
            count += 1
        }
        return max(1, count)
    }

    /// The height the text actually occupies, so the view can be made exactly
    /// as tall as what is in it and never blanket the lines below.
    var usedHeight: CGFloat {
        guard let layout = layoutManager, let container = textContainer else { return 0 }
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).height
    }

    /// How far below the top of the view the first baseline sits. The view is
    /// positioned by that baseline rather than by its top edge, because the
    /// baseline is the thing that has to line up with the page.
    var firstBaselineOffset: CGFloat {
        guard let layout = layoutManager, let container = textContainer,
              layout.numberOfGlyphs > 0
        else { return font?.ascender ?? 0 }
        layout.ensureLayout(for: container)
        let fragment = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        return fragment.origin.y + layout.location(forGlyphAt: 0).y
    }
}

// MARK: - The format bar

/// The controls for the line being edited: its font, size, and colour.
///
/// It sits in a strip directly under the page, in the place the "click a line"
/// hint occupies the rest of the time, so the strip is one fixed height and the
/// page never shifts under the pointer when a line is picked.
///
/// It used to float over the line itself, which read better and worked worse:
/// a bar wide enough for a font picker covers the two or three lines around the
/// one being edited, and those are exactly the lines you reach for next. The
/// click landed on the bar, the edit was dropped, and the document appeared to
/// stop accepting edits after the first one.
///
/// The font picker only unfolds when it has to — when the file's own font can't
/// set what was typed — because most edits reuse that font and never need to
/// choose.
struct PDFFormatBar: View {
    @ObservedObject var state: PDFInlineEditState
    let session: PDFEditSession

    private var families: [String] {
        Array(Set(PDFFontEmbedder.availableFonts().map(\.familyName))).sorted()
    }

    private var styles: [PDFFontEmbedder.Choice] {
        PDFFontEmbedder.availableFonts().filter { $0.familyName == state.family }
    }

    /// The document's own fonts that can set what has been typed, offered
    /// above the installed ones. Picking one puts nothing new in the file: the
    /// page already names the resource, and the text goes in through the same
    /// reuse the original-font toggle uses.
    private var documentFonts: [PDFFontInfo] {
        guard let block = state.block else { return [] }
        return session.reusableFonts(for: state.text, in: block)
    }

    /// A row of the picker in the picker's own terms. The two lists in it mean
    /// different things — a `/Font` the page already carries, and an installed
    /// family to embed — so the tag has to say which, and a resource key
    /// written the way the page writes it is a name no font family has.
    private static func tag(forResource key: String) -> String { "/\(key)" }

    /// One selection over both lists.
    ///
    /// A document font that no longer covers what has been typed is no longer
    /// among them, and the selection falls back to the installed face — which
    /// is what the commit falls back to as well, since it asks the same
    /// question again of the text it is finally handed.
    private func familySelection(picked: PDFFontInfo?, among reusable: [PDFFontInfo]) -> Binding<String> {
        Binding(
            get: { picked.map { Self.tag(forResource: $0.resourceName) } ?? state.family },
            set: { tag in
                guard tag.hasPrefix("/") else {
                    state.documentFontResource = nil
                    state.family = tag
                    return
                }
                let key = String(tag.dropFirst())
                state.documentFontResource = key
                // The installed face that most resembles it, left standing
                // behind the pick. A resource that stops covering the text has
                // to leave something embeddable in its place, and the closest
                // match to the face just chosen is a nearer thing to fall back
                // to than the one the paragraph started in.
                guard let font = reusable.first(where: { $0.resourceName == key }),
                      let match = PDFFontEmbedder.closestMatch(
                          to: font, among: PDFFontEmbedder.availableFonts()
                      )
                else { return }
                state.family = match.familyName
                state.style = match.displayName
            }
        )
    }

    /// Whether the font already in the file can set what has been typed.
    private var originalWorks: Bool {
        guard let block = state.block else { return false }
        return session.originalFontCanSet(state.text, in: block)
    }

    /// Show the font picker when the original font won't do the job, or when the
    /// user has deliberately turned reuse off to pick another.
    private var showsFontPicker: Bool {
        !originalWorks || !state.useOriginalFont
    }

    /// The size field speaks in points; the model keeps it as a `CGFloat`, and
    /// `.number` only formats `Double`.
    private var sizeInPoints: Binding<Double> {
        Binding(get: { Double(state.size) }, set: { state.size = CGFloat($0) })
    }

    var body: some View {
        HStack(spacing: 10) {
            // The style controls scroll rather than overflow, so a narrow
            // window loses none of them off the edge and Done stays put.
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    styleControls
                }
                .padding(.trailing, 8)
                .frame(maxHeight: .infinity)
            }
            .scrollIndicators(.never)

            Divider().frame(height: 16)

            Button("Cancel") { state.cancel() }
                .keyboardShortcut(.cancelAction)
            Button("Done") { state.commit() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: state.size) { _, _ in state.restyle() }
        .onChange(of: state.color) { _, _ in state.restyle() }
        .onChange(of: state.style) { _, _ in state.restyle() }
        .onChange(of: state.family) { _, _ in state.restyle() }
        .onChange(of: state.documentFontResource) { _, _ in state.restyle() }
        .onChange(of: state.useOriginalFont) { _, _ in state.restyle() }
        .onChange(of: state.alignment) { _, _ in state.restyle() }
    }

    /// Which edge the paragraph is set against.
    ///
    /// Three, because three is what a page can say. Justified text is flush on
    /// both edges, which is done by stretching the spaces on every line but the
    /// last — `PDFTextBlock.Alignment` has no case for it, nothing reads one off
    /// a page, and offering a fourth button that quietly set the text flush left
    /// would be worse than not offering it.
    ///
    /// It writes nothing on its own. The pick is part of the frame the commit
    /// hands over, so re-aligning goes into the file by the same path a drag
    /// does — and, like a drag, it shows on the page under the caret first.
    private var alignmentControl: some View {
        Picker("", selection: $state.alignment) {
            Image(systemName: "text.alignleft").tag(PDFTextBlock.Alignment.left)
            Image(systemName: "text.aligncenter").tag(PDFTextBlock.Alignment.centred)
            Image(systemName: "text.alignright").tag(PDFTextBlock.Alignment.right)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Set the lines against the left, the centre, or the right of the column")
    }

    @ViewBuilder
    private var styleControls: some View {
        // Text being added to the page has no font of its own to reuse and none
        // it is failing to reuse, so it is offered neither the toggle nor the
        // warning — only the picker below, which it always needs.
        if state.isPlacing {
            EmptyView()
        } else if originalWorks {
            Toggle("Original font", isOn: $state.useOriginalFont)
                .toggleStyle(.checkbox)
                .fixedSize()
                .help("Reuse the font already in the file, so the edit leaves no trace")
        } else {
            Label("New font needed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize()
                .help("The embedded font holds only the characters this page already used, "
                    + "so a replacement is needed for what you typed.")
        }

        if showsFontPicker {
            let reusable = documentFonts
            let picked = state.documentFontResource.flatMap { key in
                reusable.first { $0.resourceName == key }
            }
            Picker("", selection: familySelection(picked: picked, among: reusable)) {
                if !reusable.isEmpty {
                    Section("In this document") {
                        ForEach(reusable, id: \.resourceName) { font in
                            Text(font.displayName).tag(Self.tag(forResource: font.resourceName))
                        }
                    }
                }
                ForEach(families, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 150)

            // A `/Font` resource is one face. There is no family behind it to
            // pick a weight or a slant out of.
            if picked == nil {
                Picker("", selection: $state.style) {
                    ForEach(styles) { Text($0.displayName).tag($0.displayName) }
                }
                .labelsHidden()
                .frame(width: 130)
            }
        }

        Divider().frame(height: 16)

        Image(systemName: "textformat.size")
            .foregroundStyle(.secondary)
        TextField("", value: sizeInPoints, format: .number.precision(.fractionLength(0 ... 1)))
            .textFieldStyle(.roundedBorder)
            .frame(width: 48)

        ColorPicker("", selection: $state.color, supportsOpacity: false)
            .labelsHidden()

        Divider().frame(height: 16)

        alignmentControl

        if state.block?.hasKerning == true {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .help("This paragraph's letters were spaced by hand. Rewriting a line lays them "
                    + "out from the font's own metrics instead, so they shift slightly.")
        }

        if state.overflow > 0 {
            Divider().frame(height: 16)
            Label(
                state.overflow == 1 ? "1 line longer" : "\(state.overflow) lines longer",
                systemImage: "arrow.down.to.line"
            )
            .foregroundStyle(.orange)
            .fixedSize()
            .help("The paragraph has grown past where it used to end. The extra lines are "
                + "placed below it, over whatever the page already had there.")
        } else if state.originalLineCount - state.lineCount > 0 {
            Divider().frame(height: 16)
            let fewer = state.originalLineCount - state.lineCount
            Label(fewer == 1 ? "1 line shorter" : "\(fewer) lines shorter", systemImage: "arrow.up.to.line")
                .foregroundStyle(.secondary)
                .fixedSize()
                .help("The paragraph has grown shorter. The space it used to fill is left blank.")
        }
    }
}

// MARK: - Sampling the page's own colour

enum PDFPageColor {
    /// The background colour behind a stretch of the page, so the editor that
    /// covers it matches the paper rather than blanking it white.
    ///
    /// Most pages are white and this returns white; the ones that aren't — a
    /// tinted form, a coloured sidebar — are why it's worth measuring. The
    /// commonest colour in a strip around the line is the background, since the
    /// text is by definition the minority of the ink there.
    static func background(around bounds: CGRect, textSize: CGFloat, page: PDFPage) -> NSColor {
        let margin = max(2, textSize * 0.4)
        let box = bounds.insetBy(dx: -margin, dy: -margin)
        let width = min(400, max(4, Int(box.width)))
        let height = min(200, max(4, Int(box.height)))

        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return .white }

        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
        page.draw(with: .mediaBox, to: context)

        guard let data = context.data else { return .white }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)

        // Quantised to 5 bits a channel, so near-identical paper tones count as
        // one colour rather than scattering across thousands of near-whites.
        var counts: [UInt16: Int] = [:]
        var best: UInt16 = 0xFFFF
        var bestCount = 0
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let r = pixels[index] >> 3, g = pixels[index + 1] >> 3, b = pixels[index + 2] >> 3
            let key = UInt16(r) << 10 | UInt16(g) << 5 | UInt16(b)
            let count = (counts[key] ?? 0) + 1
            counts[key] = count
            if count > bestCount { bestCount = count; best = key }
        }

        let r = CGFloat((best >> 10) & 0x1F) / 31
        let g = CGFloat((best >> 5) & 0x1F) / 31
        let b = CGFloat(best & 0x1F) / 31
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
