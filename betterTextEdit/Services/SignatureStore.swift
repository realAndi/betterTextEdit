import AppKit
import Foundation

/// The signatures kept for reuse, as pictures on this Mac and nowhere else.
///
/// A signature is a picture of a name, so it is kept as one: a transparent PNG
/// per signature in `~/Library/Application Support/betterTextEdit/Signatures`,
/// with a small index beside them saying what each is called and when it was
/// made. A folder of readable files rather than a blob in `UserDefaults`, for
/// the same reason imported themes are one — a signature is a thing somebody
/// may want to look at, copy to another Mac, or throw away in the Finder.
///
/// Nothing here sends anything anywhere, and there is nothing to configure
/// about that. A signature is the most personal thing this app will ever hold,
/// and the only defensible design is one with no network in it at all.
///
/// Everything is rendered at twice the size it was captured at. A signature is
/// placed on a page at a size the page decides, usually larger than the canvas
/// it was drawn on, and a drawing kept at its own pixels would be placed as
/// those pixels enlarged.
@MainActor
final class SignatureStore: ObservableObject {
    static let shared = SignatureStore()

    /// One signature, as the index records it.
    struct Signature: Identifiable, Codable, Equatable {
        let id: UUID
        /// What it is called in the sheet. Taken from what was captured — the
        /// name typed, the file imported, the user drawing it — because a
        /// separate field asking somebody to name their own signature is a
        /// field nobody fills in.
        var label: String
        let created: Date
        /// The stored picture's size in pixels.
        ///
        /// Only its proportions are used when the signature is placed: the
        /// width comes from the page it lands on. What this settles is the
        /// shape, and a signature drawn into a rectangle of another shape is
        /// somebody else's handwriting.
        let width: Double
        let height: Double

        var size: CGSize { CGSize(width: width, height: height) }
    }

    enum SignatureError: LocalizedError {
        case nothingCaptured
        case unreadable
        case notWritten(any Error)

        var errorDescription: String? {
            switch self {
            case .nothingCaptured: "There’s nothing in that signature to keep."
            case .unreadable: "That picture couldn’t be read."
            case .notWritten: "That signature couldn’t be saved."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .nothingCaptured: "Draw, type, or choose a picture first."
            case .unreadable: "It may be damaged, or in a format macOS doesn’t read."
            case let .notWritten(error): error.localizedDescription
            }
        }
    }

    /// Everything saved, newest first — which is the order they are offered in,
    /// because the one just made is the one about to be used.
    @Published private(set) var signatures: [Signature] = []

    /// How much larger than life a signature is rendered.
    static let scale: CGFloat = 2

    /// The longest side an imported picture is kept at.
    ///
    /// A signature is placed a couple of inches wide, so a photograph off a
    /// phone is thousands of pixels nobody will ever see — and every one of
    /// them would be decoded to raw samples and deflated into the PDF, since a
    /// picture with transparency cannot go in as itself. Generous enough to
    /// print from, small enough that the file stays a file.
    private static let importLimit: CGFloat = 1200

    private init() { signatures = Self.read() }

    // MARK: - On disk

    /// `~/Library/Application Support/betterTextEdit/Signatures`.
    var directory: URL { Self.folder }

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("betterTextEdit", isDirectory: true)
            .appendingPathComponent("Signatures", isDirectory: true)
    }()

    func url(of signature: Signature) -> URL {
        Self.folder.appendingPathComponent(signature.id.uuidString + ".png")
    }

    /// The stored PNG, or nil where the file has gone from under the index —
    /// which a folder anybody can open in the Finder has to expect.
    func image(of signature: Signature) -> Data? {
        try? Data(contentsOf: url(of: signature))
    }

    /// Shows the folder, creating it first so there is always something to
    /// show.
    func reveal() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([Self.folder])
    }

    // MARK: - Keeping one

    /// A signature written by hand, in the canvas's own points.
    @discardableResult
    func save(drawing strokes: [[CGPoint]], label: String) throws -> Signature {
        let box = PDFSignature.bounds(of: strokes)
        guard !box.isNull, box.width > 0, box.height > 0 else { throw SignatureError.nothingCaptured }

        guard let rep = Self.render(size: box.size, { _ in
            // Drawn where the ink is rather than where the canvas was, so a
            // name signed in the corner of the box is stored as the name and
            // not as the box.
            let ink = NSBezierPath()
            for stroke in strokes { ink.append(Self.path(through: stroke, offsetBy: box.origin)) }
            ink.lineWidth = PDFSignature.pen
            ink.lineCapStyle = .round
            ink.lineJoinStyle = .round
            NSColor.black.setStroke()
            ink.stroke()
        }) else { throw SignatureError.nothingCaptured }

        return try keep(rep, label: label)
    }

    /// A signature typed in a script face.
    ///
    /// Laid out in a box with room around it and then trimmed back to the ink,
    /// because a script face's swashes and descenders reach outside the box its
    /// own metrics claim, and a signature clipped at the tail of its last
    /// letter looks like a rendering fault rather than like handwriting.
    @discardableResult
    func save(typed name: String, in font: NSFont, label: String) throws -> Signature {
        let text = NSAttributedString(
            string: name,
            attributes: [.font: font, .foregroundColor: NSColor.black]
        )
        let measured = text.size()
        guard measured.width > 0, measured.height > 0 else { throw SignatureError.nothingCaptured }

        let margin = font.pointSize * 0.5
        let canvas = CGSize(
            width: measured.width + margin * 2, height: measured.height + margin * 2
        )
        guard let rep = Self.render(size: canvas, { _ in
            text.draw(with: NSRect(origin: CGPoint(x: margin, y: margin), size: measured),
                      options: [.usesLineFragmentOrigin])
        }), let trimmed = Self.trimmed(rep) else { throw SignatureError.nothingCaptured }

        return try keep(trimmed, label: label)
    }

    /// A signature imported from a picture.
    ///
    /// `lifting` takes the paper away — see `PDFSignature.opacity(ofLightness:)`
    /// for why a photograph needs that and a cut-out PNG does not.
    @discardableResult
    func save(importing url: URL, lifting: Bool, label: String) throws -> Signature {
        guard let data = try? Data(contentsOf: url), let image = NSImage(data: data),
              let source = Self.bitmap(of: image)
        else { throw SignatureError.unreadable }

        let lifted = lifting ? Self.lifted(source) : source
        guard let trimmed = Self.trimmed(lifted) else { throw SignatureError.nothingCaptured }
        return try keep(trimmed, label: label)
    }

    /// Writes one picture and its row in the index.
    private func keep(_ rep: NSBitmapImageRep, label: String) throws -> Signature {
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw SignatureError.nothingCaptured
        }

        let signature = Signature(
            id: UUID(),
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            created: Date(),
            width: Double(rep.pixelsWide),
            height: Double(rep.pixelsHigh)
        )

        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try png.write(to: url(of: signature), options: .atomic)
        } catch {
            throw SignatureError.notWritten(error)
        }

        signatures.insert(signature, at: 0)
        write()
        return signature
    }

    // MARK: - Throwing one away

    /// Takes a signature out of the folder as well as out of the list. A row
    /// removed from the index with the picture left behind is a signature
    /// somebody believes they deleted.
    func remove(_ signature: Signature) {
        try? FileManager.default.removeItem(at: url(of: signature))
        guard signatures.contains(where: { $0.id == signature.id }) else { return }
        signatures.removeAll { $0.id == signature.id }
        write()
    }

    // MARK: - The index

    private static var indexURL: URL { folder.appendingPathComponent("index.json") }

    private static func read() -> [Signature] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([Signature].self, from: data) else { return [] }
        return stored.sorted { $0.created > $1.created }
    }

    private func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(signatures) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? data.write(to: Self.indexURL, options: .atomic)
    }

    // MARK: - Rendering

    /// A bitmap of `size` points at `scale`, with `body` drawn into it.
    ///
    /// Transparent to begin with and never cleared to anything: what is not
    /// drawn stays nothing, which is the whole of why a signature can sit on a
    /// line without covering it.
    private static func render(size: CGSize, _ body: (NSGraphicsContext) -> Void) -> NSBitmapImageRep? {
        let width = Int((size.width * scale).rounded(.up))
        let height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let rep = NSBitmapImageRep(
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
              ),
              let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }

        rep.size = NSSize(width: size.width, height: size.height)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        context.cgContext.scaleBy(x: scale, y: scale)
        body(context)
        context.flushGraphics()
        return rep
    }

    /// A stroke as AppKit draws it, moved so the ink's own corner is the
    /// origin.
    private static func path(through points: [CGPoint], offsetBy origin: CGPoint) -> NSBezierPath {
        let path = NSBezierPath()
        for segment in PDFSignature.path(through: points) {
            switch segment {
            case let .move(point):
                path.move(to: shifted(point, by: origin))
            case let .line(point):
                path.line(to: shifted(point, by: origin))
            case let .curve(first, second, end):
                path.curve(
                    to: shifted(end, by: origin),
                    controlPoint1: shifted(first, by: origin),
                    controlPoint2: shifted(second, by: origin)
                )
            case .close:
                path.close()
            }
        }
        return path
    }

    private static func shifted(_ point: CGPoint, by origin: CGPoint) -> CGPoint {
        CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    /// A picture as a bitmap this can read the samples of, held to
    /// `importLimit` on its longest side.
    private static func bitmap(of image: NSImage) -> NSBitmapImageRep? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }

        // Its own pixels where it has fewer than the limit: an imported PNG
        // that is already a cut-out signature should come out of here byte for
        // byte the way it went in.
        let longest = max(size.width, size.height)
        let scaled = longest > importLimit
            ? CGSize(width: size.width * importLimit / longest, height: size.height * importLimit / longest)
            : size

        let width = Int(scaled.width.rounded())
        let height = Int(scaled.height.rounded())
        guard width > 0, height > 0,
              let rep = NSBitmapImageRep(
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
              ),
              let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }

        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(
            in: NSRect(x: 0, y: 0, width: width, height: height),
            from: .zero, operation: .copy, fraction: 1
        )
        context.flushGraphics()
        return rep
    }

    /// The same picture with its paper taken away: dark samples kept, light
    /// ones made transparent.
    ///
    /// The samples come out of the bitmap premultiplied, so each one is divided
    /// back out before its lightness is read and multiplied in again after —
    /// otherwise a sample that was already half transparent reads as half as
    /// dark as it is, and a picture that had been cut out once would be cut out
    /// twice.
    private static func lifted(_ rep: NSBitmapImageRep) -> NSBitmapImageRep {
        guard rep.samplesPerPixel == 4, rep.bitsPerSample == 8, !rep.isPlanar,
              let bytes = rep.bitmapData
        else { return rep }

        let row = rep.bytesPerRow
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide {
                let offset = y * row + x * 4
                let alpha = CGFloat(bytes[offset + 3]) / 255
                guard alpha > 0 else { continue }

                let red = CGFloat(bytes[offset]) / 255 / alpha
                let green = CGFloat(bytes[offset + 1]) / 255 / alpha
                let blue = CGFloat(bytes[offset + 2]) / 255 / alpha
                // Rec. 709, which is the luma the samples are already in.
                let lightness = 0.2126 * red + 0.7152 * green + 0.0722 * blue
                let kept = alpha * PDFSignature.opacity(ofLightness: lightness)

                bytes[offset] = UInt8(min(red * kept, 1) * 255)
                bytes[offset + 1] = UInt8(min(green * kept, 1) * 255)
                bytes[offset + 2] = UInt8(min(blue * kept, 1) * 255)
                bytes[offset + 3] = UInt8(kept * 255)
            }
        }
        return rep
    }

    /// The same picture with every fully transparent row and column at its
    /// edges taken off.
    ///
    /// What makes a signature sit where it is put: the stored picture is the
    /// ink and nothing else, so the rectangle it is placed in is the rectangle
    /// the name occupies. Nil where there is no ink at all.
    private static func trimmed(_ rep: NSBitmapImageRep) -> NSBitmapImageRep? {
        guard rep.samplesPerPixel == 4, rep.bitsPerSample == 8, !rep.isPlanar,
              let bytes = rep.bitmapData, let image = rep.cgImage
        else { return rep }

        let row = rep.bytesPerRow
        var left = rep.pixelsWide, right = -1, top = rep.pixelsHigh, bottom = -1
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide where bytes[y * row + x * 4 + 3] != 0 {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        guard right >= left, bottom >= top else { return nil }

        let ink = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        guard ink.width < CGFloat(rep.pixelsWide) || ink.height < CGFloat(rep.pixelsHigh) else {
            return rep
        }
        guard let cropped = image.cropping(to: ink) else { return rep }
        return NSBitmapImageRep(cgImage: cropped)
    }
}
