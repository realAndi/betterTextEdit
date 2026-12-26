import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The sheet a signature is made in and picked from.
///
/// Three ways in, because the three are not alternatives to each other but
/// answers to what somebody has to hand: a trackpad, a keyboard, or a picture
/// of their own signature already on disk. Whichever it was, what comes out is
/// the same thing — a transparent PNG in Application Support — so a signature
/// is made once and used from then on, which is the whole point of keeping
/// them.
struct PDFSignatureSheet: View {
    @ObservedObject var chrome: PDFChromeState
    @ObservedObject private var store = SignatureStore.shared
    @Environment(\.dismiss) private var dismiss

    /// How a signature is being made. `imported` rather than `import`, which
    /// is a keyword.
    private enum Way: String, CaseIterable, Identifiable {
        case drawn
        case typed
        case imported

        var id: String { rawValue }

        var title: String {
            switch self {
            case .drawn: "Draw"
            case .typed: "Type"
            case .imported: "Import"
            }
        }
    }

    @State private var way: Way = .drawn
    @State private var strokes: [[CGPoint]] = []
    @State private var name = ""
    @State private var picture: URL?
    /// Whether an imported picture's background is taken away. On for a
    /// photograph, which is what most imports are; off the moment the picture
    /// turns out to have transparency already.
    @State private var lifting = true
    @State private var failure: String?

    /// The face a typed signature is set in, settled once: the list is probed
    /// against what is installed, and nothing here asks for a face by name and
    /// hopes.
    private static let hand = PDFSignature.hand { family in
        NSFontManager.shared.availableFontFamilies.contains(family)
            || NSFont(name: family, size: 12) != nil
    }

    private static let width: CGFloat = 460
    private static let canvasHeight: CGFloat = 150
    private static let cardHeight: CGFloat = 54

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Signature")
                .font(.headline)

            Picker("", selection: $way) {
                ForEach(Way.allCases) { way in
                    Text(way.title).tag(way)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            capture
                .frame(height: Self.canvasHeight)

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Clear") { clear() }
                    .disabled(!hasCapture)
                Spacer()
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!hasCapture)
            }

            if !store.signatures.isEmpty {
                Divider()
                Text("Saved")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                saved
            }

            Divider()

            HStack(alignment: .top, spacing: 8) {
                Text("Signatures are kept on this Mac and drawn onto the page as a picture, "
                    + "the way a pen would be. They aren’t a cryptographic signature.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: Self.width)
    }

    // MARK: - Making one

    @ViewBuilder
    private var capture: some View {
        switch way {
        case .drawn:
            SignatureCanvas(strokes: $strokes)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                .help("Sign here with the trackpad or the mouse")

        case .typed:
            VStack(spacing: 10) {
                TextField("Your name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .font(.body)

                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .white))
                    Text(name)
                        .font(Font(Self.font(ofSize: 40) as CTFont))
                        .foregroundStyle(Color(nsColor: .black))
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                        .padding(.horizontal, 12)
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))

                Text(Self.faceDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .imported:
            VStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .white))
                    if let picture, let image = NSImage(contentsOf: picture) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding(6)
                    } else {
                        Text("Choose a picture of your signature.")
                            .font(.callout)
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))

                HStack(spacing: 10) {
                    Button("Choose Picture…") { choose() }
                    Toggle("Drop the paper behind it", isOn: $lifting)
                        .help("Keeps the ink and makes everything lighter than it transparent, "
                            + "so the signature doesn’t sit on a white rectangle")
                        .disabled(picture == nil)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// Whether there is something to save.
    private var hasCapture: Bool {
        switch way {
        case .drawn: !strokes.isEmpty
        case .typed: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .imported: picture != nil
        }
    }

    private func clear() {
        failure = nil
        switch way {
        case .drawn: strokes = []
        case .typed: name = ""
        case .imported: picture = nil
        }
    }

    private func save() {
        failure = nil
        do {
            let saved: SignatureStore.Signature
            switch way {
            case .drawn:
                // Nobody signs their own name into a field that already knows
                // it, so the drawn one is labelled with who was signed in.
                saved = try store.save(drawing: strokes, label: NSFullUserName())
            case .typed:
                let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                saved = try store.save(typed: typed, in: Self.font(ofSize: 64), label: typed)
            case .imported:
                guard let picture else { return }
                saved = try store.save(
                    importing: picture,
                    lifting: lifting,
                    label: picture.deletingPathExtension().lastPathComponent
                )
            }
            clear()
            // Saving is how a signature is made, and a signature is made in
            // order to be used — so the sheet closes onto the page with it
            // armed rather than leaving it to be picked out of the row below.
            use(saved)
        } catch {
            failure = message(for: error)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose Signature"
        panel.message = "Choose a picture of your signature."
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.image]

        guard panel.runModal() == .OK, let url = panel.url else { return }
        picture = url
        failure = nil
        // A picture that already has transparency has been cut out once
        // already, and doing it again eats the pale half of every stroke.
        lifting = !Self.hasTransparency(url)
    }

    // MARK: - Using one

    private var saved: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(store.signatures) { signature in
                    SignatureCard(
                        signature: signature,
                        height: Self.cardHeight,
                        use: { use(signature) },
                        remove: { store.remove(signature) }
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: Self.cardHeight + 26)
    }

    /// Arms a signature for the next click on the page, and gets out of the
    /// way. Where it lands is answered on the page itself, which is the only
    /// place the question means anything.
    private func use(_ signature: SignatureStore.Signature) {
        chrome.signatureToPlace = signature
        dismiss()
    }

    // MARK: - The face

    /// The script face a typed signature is set in, at a given size.
    private static func font(ofSize size: CGFloat) -> NSFont {
        switch hand {
        case let .named(family):
            NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
                ?? NSFont(name: family, size: size)
                ?? italicSerif(ofSize: size)
        case .italicSerif:
            italicSerif(ofSize: size)
        }
    }

    /// A serif italic, which is a hand the machine actually has rather than one
    /// it is pretending to.
    private static func italicSerif(ofSize size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size)
        if let descriptor = base.fontDescriptor.withDesign(.serif)?
            .withSymbolicTraits(.italic),
            let font = NSFont(descriptor: descriptor, size: size) {
            return font
        }
        return NSFont(name: "Times-Italic", size: size) ?? base
    }

    private static var faceDescription: String {
        switch hand {
        case let .named(family): "Set in \(family)."
        case .italicSerif: "No script face is installed on this Mac, so this is set in an italic serif."
        }
    }

    /// Whether a picture carries an alpha channel with anything transparent in
    /// it — asked of the file rather than of a decoded copy, so a photograph of
    /// several megapixels is not decoded to answer it.
    private static func hasTransparency(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyHasAlpha] as? Bool ?? false
    }

    private func message(for error: any Error) -> String {
        guard let described = error as? any LocalizedError,
              let description = described.errorDescription
        else { return error.localizedDescription }
        guard let suggestion = described.recoverySuggestion else { return description }
        return description + " " + suggestion
    }
}

/// One saved signature, on the paper it was drawn on.
///
/// White behind it whatever the app's appearance is: the ink is black and
/// transparent around it, which on a dark sheet would be a black signature on
/// a black card.
private struct SignatureCard: View {
    let signature: SignatureStore.Signature
    let height: CGFloat
    let use: () -> Void
    let remove: () -> Void

    @State private var hovering = false

    private var width: CGFloat {
        guard signature.height > 0 else { return height * 2 }
        return min(max(height * signature.width / signature.height, height), height * 4)
    }

    var body: some View {
        VStack(spacing: 3) {
            Button(action: use) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .white))
                    if let image = NSImage(contentsOf: SignatureStore.shared.url(of: signature)) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding(4)
                    }
                }
                .frame(width: width, height: height)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(hovering ? Color.accentColor : Color(nsColor: .quaternaryLabelColor))
                )
            }
            .buttonStyle(.plain)
            .help("Place this signature on the page")

            HStack(spacing: 3) {
                Text(signature.label.isEmpty ? "Signature" : signature.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if hovering {
                    Button(action: remove) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Delete this signature from this Mac")
                }
            }
            .frame(maxWidth: width)
        }
        .onHover { hovering = $0 }
    }
}

/// The canvas a signature is drawn on.
///
/// A view of its own rather than a gesture over a SwiftUI shape, because what
/// is being captured is the path a hand took: every position the pointer
/// reports, in order, at the rate it reports them. A drag gesture hands over
/// the same positions a frame at a time, which is a signature sampled at 60 Hz
/// and rounded off at every corner.
private struct SignatureCanvas: NSViewRepresentable {
    @Binding var strokes: [[CGPoint]]

    func makeNSView(context: Context) -> SignatureCanvasView {
        let view = SignatureCanvasView()
        view.onChange = { strokes = $0 }
        return view
    }

    func updateNSView(_ view: SignatureCanvasView, context: Context) {
        view.onChange = { strokes = $0 }
        // Only ever to take strokes away — Clear, or a save that emptied it.
        // Assigning what the view itself just reported would redraw it on every
        // point of every stroke.
        guard view.strokes != strokes else { return }
        view.strokes = strokes
        view.needsDisplay = true
    }
}

/// Black ink on paper, and the run of points it was made from.
private final class SignatureCanvasView: NSView {
    /// Every finished stroke, in this view's own coordinates.
    var strokes: [[CGPoint]] = []
    var onChange: (([[CGPoint]]) -> Void)?

    /// The stroke under the pen, which is not in `strokes` until the pen lifts.
    private var current: [CGPoint] = []

    /// How far up the paper the rule to sign above sits.
    private static let baseline: CGFloat = 0.28

    override var isFlipped: Bool { false }

    override var acceptsFirstResponder: Bool { false }

    // MARK: The pen

    override func mouseDown(with event: NSEvent) {
        current = [convert(event.locationInWindow, from: nil)]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let last = current.last else { return }
        let point = convert(event.locationInWindow, from: nil)
        // Thinned as it is captured rather than afterwards, so what is drawn on
        // screen is exactly the path that gets stored.
        guard hypot(point.x - last.x, point.y - last.y) >= PDFSignature.step else { return }
        current.append(point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !current.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        if point != current[current.count - 1] { current.append(point) }
        strokes.append(current)
        current = []
        needsDisplay = true
        onChange?(strokes)
    }

    // MARK: The paper

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()

        let rule = NSBezierPath()
        let y = bounds.height * Self.baseline
        rule.move(to: NSPoint(x: 16, y: y))
        rule.line(to: NSPoint(x: bounds.width - 16, y: y))
        rule.lineWidth = 1
        NSColor.black.withAlphaComponent(0.18).setStroke()
        rule.stroke()

        if strokes.isEmpty, current.isEmpty {
            let hint = "Sign above the line" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.black.withAlphaComponent(0.3),
            ]
            let size = hint.size(withAttributes: attributes)
            hint.draw(
                at: NSPoint(x: (bounds.width - size.width) / 2, y: y - size.height - 8),
                withAttributes: attributes
            )
        }

        NSColor.black.setStroke()
        for stroke in strokes + [current] where !stroke.isEmpty {
            let path = NSBezierPath()
            for segment in PDFSignature.path(through: stroke) {
                switch segment {
                case let .move(point): path.move(to: point)
                case let .line(point): path.line(to: point)
                case let .curve(first, second, end):
                    path.curve(to: end, controlPoint1: first, controlPoint2: second)
                case .close: path.close()
                }
            }
            path.lineWidth = PDFSignature.pen
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
    }
}
