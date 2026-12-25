import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// The pages waiting to become a PDF, and what has been done to each of them.
///
/// Everything expensive happens once, when a page arrives: the picture is
/// decoded, the sheet in it is looked for, and the correction is rendered. What
/// the sheet shows afterwards is two ready-made pictures per page, because the
/// alternative — rendering an eight-megapixel scan through Core Image every
/// time SwiftUI redraws a row — is a sheet that stutters while you tick boxes.
///
/// The corners are found here rather than in `ScanCleanup` for the same reason
/// the recognized text is found outside `PDFOCRWriter`: it is a model on disk
/// answering a question about a photograph, and everything downstream of it is
/// arithmetic that can be held to an answer exactly.
@MainActor
final class ScanImportModel: ObservableObject, Identifiable {
    /// One captured page, as it came and as it will go in.
    struct Page: Identifiable {
        let id = UUID()
        /// The picture as it arrived, kept so that "before" is the real before
        /// rather than a re-derivation of it.
        var captured: CIImage
        var corrected: CIImage
        /// Where the sheet was found, or nil where no sheet was.
        var quad: ScanCleanup.Quad?
        var isIncluded = true
        var before: NSImage?
        var after: NSImage?

        /// What was actually done to it, for a caption that doesn't claim more
        /// than happened.
        var treatment: String {
            guard let quad, quad.isWorthCorrecting else { return "Cleaned up" }
            return "Straightened and cleaned up"
        }
    }

    let id = UUID()
    @Published private(set) var pages: [Page] = []
    /// Whether the sheet is showing the photographs rather than the pages made
    /// from them.
    @Published var showsOriginals = false
    @Published private(set) var isWorking = false
    @Published var failure: String?
    /// Whether the scanner sheet is up. Held here rather than in the view so
    /// that the menu item that opens straight onto a scanner can ask for it.
    @Published var isScanning = false

    /// Batches still being decoded, rather than whether one is.
    ///
    /// Pages arrive from two places at once — a scanner hands them over one at
    /// a time while the panel behind takes drops — so a flag the first batch to
    /// finish cleared would light Create PDF while the second was still
    /// decoding, over a document missing half its pages.
    private var working = 0
    /// Pictures that could not be read, across every batch. Counted rather than
    /// spoken about a batch at a time, because a second batch's message
    /// replacing the first's is a page silently lost.
    private var unread = 0

    /// Shared, because a Core Image context carries the whole compiled filter
    /// pipeline and a device with it: one per page would cost more than the
    /// corrections do.
    let context = CIContext()

    /// How big the pictures the sheet shows are. A page card is a couple of
    /// hundred points across on the widest screen, so this is generous at twice
    /// the pixels — and a hundredth of what a scan actually holds.
    private static let previewSide: CGFloat = 640

    init(scanning: Bool = false) {
        isScanning = scanning
    }

    var included: [Page] { pages.filter(\.isIncluded) }
    var canAssemble: Bool { !included.isEmpty && !isWorking }

    // MARK: - Taking pages in

    func add(_ images: [Data]) {
        guard !images.isEmpty else { return }
        working += 1
        isWorking = true
        let context = context
        Task {
            var made: [Page] = []
            for image in images {
                guard let page = await Self.prepared(image, using: context) else { continue }
                made.append(page)
            }
            pages.append(contentsOf: made)
            working -= 1
            isWorking = working > 0
            unread += images.count - made.count
            if unread > 0 {
                failure = unread == 1
                    ? "One picture couldn’t be read."
                    : "\(unread) pictures couldn’t be read."
            }
        }
    }

    func add(_ urls: [URL]) {
        add(urls.compactMap { try? Data(contentsOf: $0) })
    }

    func remove(_ page: Page) {
        pages.removeAll { $0.id == page.id }
    }

    func setIncluded(_ included: Bool, of page: Page) {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return }
        pages[index].isIncluded = included
    }

    // MARK: - The work itself

    /// Off the main thread, and not as an optimisation: finding the sheet in a
    /// photograph is a Vision request, which is synchronous and takes long
    /// enough per page that running it where the window is drawn would freeze
    /// the sheet for the length of the stack of paper.
    private static func prepared(_ image: Data, using context: CIContext) async -> Page? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: prepare(image, using: context))
            }
        }
    }

    private static func prepare(_ image: Data, using context: CIContext) -> Page? {
        // The note a camera leaves about which way up the picture goes is spent
        // here, once. Everything after this — the corners, the corrections, the
        // page the picture is drawn on — is about a picture the right way up.
        guard let captured = CIImage(data: image, options: [.applyOrientationProperty: true]),
              ScanCleanup.measurable(captured.extent)
        else { return nil }

        let quad = ScanDocumentDetector.quad(in: captured)
        let corrected = ScanCleanup.processed(captured, quad: quad, using: context)
        return Page(
            captured: captured,
            corrected: corrected,
            quad: quad,
            before: preview(captured, using: context),
            after: preview(corrected, using: context)
        )
    }

    private static func preview(_ image: CIImage, using context: CIContext) -> NSImage? {
        let extent = image.extent
        guard ScanCleanup.measurable(extent) else { return nil }
        let scale = min(1, previewSide / max(extent.width, extent.height))
        let shrunk = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let made = context.createCGImage(shrunk, from: shrunk.extent) else { return nil }
        return NSImage(cgImage: made, size: NSSize(width: made.width, height: made.height))
    }

    // MARK: - Out as a document

    /// The pages that were kept, as a PDF.
    ///
    /// The pictures that go in are the corrected ones whatever the sheet is
    /// showing: the before-and-after toggle is a way of checking the work, not
    /// a choice between two documents.
    func assemble() throws -> Data {
        let images = included.compactMap { ScanCleanup.jpeg($0.corrected, using: context) }
        guard images.count == included.count else { throw ScanError.unrenderable }
        return try PDFScanAssembly.document(from: images)
    }

    enum ScanError: LocalizedError {
        case unrenderable

        var errorDescription: String? {
            switch self {
            case .unrenderable: "One of those pages couldn’t be turned into a picture."
            }
        }
    }
}

// MARK: - Finding the sheet

/// Looks for the four corners of a sheet of paper in a photograph.
///
/// The one part of straightening a scan that is not arithmetic. It hands back
/// the quad and nothing else, so that `ScanCleanup` — and every test of it —
/// deals in four points rather than in whatever the system's segmentation model
/// makes of a picture this year.
enum ScanDocumentDetector {
    /// A failed detection is no quad rather than an error: a photograph the
    /// model would not look at, or a screenshot with no sheet in it at all, is
    /// a page to clean up and leave the shape it is.
    static func quad(in image: CIImage) -> ScanCleanup.Quad? {
        let request = VNDetectDocumentSegmentationRequest()
        do {
            try VNImageRequestHandler(ciImage: image, options: [:]).perform([request])
        } catch {
            return nil
        }
        guard let found = request.results?.first else { return nil }
        return ScanCleanup.Quad(
            topLeft: found.topLeft,
            topRight: found.topRight,
            bottomLeft: found.bottomLeft,
            bottomRight: found.bottomRight
        )
    }
}

// MARK: - The sheet

/// Where a stack of captured pages is looked over before it becomes a document.
///
/// Nothing is assembled until the button is pressed, and every page can be
/// dropped on the way — because the one thing worse than a scanner that needs
/// two passes is a PDF with the crooked first attempt still page one.
///
/// The before-and-after toggle is the whole justification for the sheet
/// existing. Automatic corrections are right most of the time and wrong
/// silently, so the picture that went in stays one click away for as long as
/// the pages are here.
struct ScanImportSheet: View {
    @ObservedObject var model: ScanImportModel
    let onCreate: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let cardWidth: CGFloat = 168

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("New PDF from Scans")
                    .font(.headline)
                Spacer()
                if model.isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(count)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Add Images…") { addImages() }
                Button("Import from Scanner…") { model.isScanning = true }
                Spacer()
                Toggle("Show originals", isOn: $model.showsOriginals)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.pages.isEmpty)
            }

            Divider()

            content
                .frame(minHeight: 320)

            if let failure = model.failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(alignment: .top, spacing: 8) {
                Text("Pages are straightened and their paper brought back to white. "
                    + "The words on them aren’t read until you ask.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create PDF") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canAssemble)
            }
        }
        .padding(16)
        .frame(width: 640)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            load(providers)
            return true
        }
        .sheet(isPresented: $model.isScanning) {
            ScannerSheet { scanned in
                model.add(scanned)
            }
        }
    }

    private var count: String {
        switch model.pages.count {
        case 0: "No pages yet"
        case 1: "1 page"
        default: "\(model.included.count) of \(model.pages.count) pages"
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.pages.isEmpty {
            ScanWell(model: model, browse: addImages)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: Self.cardWidth), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(model.pages) { page in
                        card(for: page)
                    }
                    ScanWell(model: model, browse: addImages)
                        .frame(height: Self.cardWidth * 1.4)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func card(for page: ScanImportModel.Page) -> some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image = model.showsOriginals ? page.before : page.after {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Color(nsColor: .textBackgroundColor)
                    }
                }
                .frame(height: Self.cardWidth * 1.2)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(.separator)
                }
                .opacity(page.isIncluded ? 1 : 0.35)

                Button {
                    model.remove(page)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .secondary)
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Take this page out")
            }

            Toggle(isOn: Binding(
                get: { page.isIncluded },
                set: { model.setIncluded($0, of: page) }
            )) {
                Text(model.showsOriginals ? "As taken" : page.treatment)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .toggleStyle(.checkbox)
        }
    }

    // MARK: - Doing things

    private func addImages() {
        let panel = NSOpenPanel()
        panel.title = "Add Images"
        panel.message = "Choose the pictures to make a PDF from."
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        model.add(panel.urls)
    }

    /// Files dragged onto the sheet, read the way the window itself reads a
    /// drag: a promise for a URL comes back as either the URL or its bytes,
    /// depending on where it was dragged from.
    private func load(_ providers: [NSItemProvider]) {
        for provider in providers where provider.hasItemConformingToTypeIdentifier("public.file-url") {
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                let url: URL? = if let data = item as? Data {
                    URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    item as? URL
                }
                guard let url, UTType(filenameExtension: url.pathExtension)?
                    .conforms(to: .image) == true
                else { return }
                Task { @MainActor in model.add([url]) }
            }
        }
    }

    private func create() {
        do {
            let data = try model.assemble()
            dismiss()
            onCreate(data)
        } catch {
            model.failure = (error as? LocalizedError)?.errorDescription
                ?? "Those pages couldn’t be made into a PDF."
        }
    }
}

// MARK: - Where a picture lands

/// The panel a picture is dropped, pasted, or photographed into.
///
/// Continuity Camera is not an API that gets called: it arrives through the
/// responder chain. A view that says it can take an image back — by answering
/// `validRequestor(forSendType:returnType:)` and reading the pasteboard when
/// asked — is offered "Import from iPhone or iPad" by the system, which puts
/// the camera on the phone and hands the photograph over here. So the same
/// well answers three ways of getting a picture in, and two of them are the
/// same code path: the pasteboard.
struct ScanWell: NSViewRepresentable {
    @ObservedObject var model: ScanImportModel
    /// What the well's own menu offers when there is no phone to offer.
    let browse: () -> Void

    func makeNSView(context: Context) -> ScanWellView {
        let view = ScanWellView()
        wire(view)
        return view
    }

    func updateNSView(_ view: ScanWellView, context: Context) {
        wire(view)
    }

    private func wire(_ view: ScanWellView) {
        view.onImages = { images in
            Task { @MainActor in model.add(images) }
        }
        view.onBrowse = browse
    }
}

final class ScanWellView: NSView, NSServicesMenuRequestor {
    var onImages: ([Data]) -> Void = { _ in }
    var onBrowse: () -> Void = {}

    /// The pasteboard types a picture can arrive as, which is also the list the
    /// system checks before offering the camera on a nearby phone.
    private static let imageTypes: [NSPasteboard.PasteboardType] =
        NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL] + Self.imageTypes)
        // Says the app can take an image back from a service — the whole of
        // what makes the system offer Continuity Camera, and harmless to
        // repeat.
        NSApp.registerServicesMenuSendTypes([], returnTypes: Self.imageTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var acceptsFirstResponder: Bool { true }

    /// First responder from the moment it appears.
    ///
    /// Both of the ways a picture arrives without being dragged reach a view
    /// through the responder chain — ⌘V, and the system asking who can take an
    /// image back before it offers the camera on a nearby phone — and that
    /// chain runs from the first responder outwards. A well nobody has clicked
    /// in yet is not on it, which would make the whole arrangement depend on
    /// having clicked somewhere first.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        window?.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // A click is as good as a right-click here: the well's only menu is the
        // one the system fills in, and nothing about a dashed rectangle
        // suggests holding Control.
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// The menu the system fills in.
    ///
    /// AppKit inserts "Import from iPhone or iPad" into a contextual menu whose
    /// responder can take an image back, and inserts nothing when there is no
    /// phone nearby — so the menu carries one item of its own rather than
    /// coming up empty on a Mac that is on its own.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = NSMenuItem(title: "Add Images…", action: #selector(browse), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func browse() {
        onBrowse()
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let inset = bounds.insetBy(dx: 6, dy: 6)
        let path = NSBezierPath(roundedRect: inset, xRadius: 8, yRadius: 8)
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.lineWidth = 1
        NSColor.separatorColor.setStroke()
        path.stroke()

        let text = "Drag pictures here, or paste one.\nClick for a photo from a nearby iPhone."
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.preferredFont(forTextStyle: .caption1),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ]
        let size = (text as NSString).boundingRect(
            with: NSSize(width: inset.width - 16, height: inset.height),
            options: [.usesLineFragmentOrigin],
            attributes: attributes
        )
        (text as NSString).draw(
            in: NSRect(
                x: inset.minX + 8, y: inset.midY - size.height / 2,
                width: inset.width - 16, height: size.height
            ),
            withAttributes: attributes
        )
    }

    // MARK: - Pictures arriving

    /// What Continuity Camera calls once the photograph has been taken, and
    /// what ⌘V goes through as well.
    func readSelection(from pasteboard: NSPasteboard) -> Bool {
        let images = Self.images(on: pasteboard)
        guard !images.isEmpty else { return false }
        onImages(images)
        return true
    }

    @objc func paste(_ sender: Any?) {
        _ = readSelection(from: .general)
    }

    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?,
        returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        // Nothing goes out — there is no selection here to hand a service — so
        // only the return type is answered for.
        if sendType == nil || sendType?.rawValue.isEmpty == true,
           let returnType, NSImage.imageTypes.contains(returnType.rawValue) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.images(on: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let images = Self.images(on: sender.draggingPasteboard)
        guard !images.isEmpty else { return false }
        onImages(images)
        return true
    }

    /// Every picture on a pasteboard, as the bytes a file would have held.
    ///
    /// Files first: a photograph handed over as a URL keeps whatever coding it
    /// was written in, and a JPEG that arrives as a JPEG goes into the PDF
    /// without being decoded and deflated. Only when there is no file is the
    /// picture taken as raw pasteboard data, which is what Continuity Camera
    /// and a copied screenshot both provide.
    private static func images(on pasteboard: NSPasteboard) -> [Data] {
        var out: [Data] = []
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingContentsConformToTypes: NSImage.imageTypes]
        ) as? [URL] ?? []
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            out.append(data)
        }
        guard out.isEmpty else { return out }

        for type in imageTypes {
            guard let data = pasteboard.data(forType: type) else { continue }
            out.append(data)
            break
        }
        return out
    }
}
