import CoreGraphics
import Foundation

/// The pictures on a page, and moving, resizing, replacing and deleting them.
///
/// A picture is drawn by one operator, into whatever square the page's matrix
/// makes of the unit one at that moment. So putting it somewhere else is a
/// matter of slipping one more matrix in front of that operator, and taking it
/// back out after — nothing else on the page is touched, and nothing about the
/// picture is either.
enum PDFImagePlacer {
    /// One picture, once: a picture drawn twice is two of these.
    struct Placement: Identifiable, Equatable {
        /// Its place among the pictures the page draws, counted in order.
        let id: Int
        /// The box around it on the page, which for one set at an angle is
        /// larger than it is.
        let frame: CGRect
        fileprivate let container: PDFContentContainer
        fileprivate let range: Range<Int>
        fileprivate let transform: CGAffineTransform
    }

    enum PlacementError: LocalizedError {
        case gone
        var errorDescription: String? { "That picture isn’t on the page any more." }
    }

    // MARK: - Finding

    static func placements(onPage page: PDFValue, in file: PDFFile) -> [Placement] {
        var found: [Placement] = []
        var open = Set<Int>()

        func walk(
            _ bytes: [UInt8], _ container: PDFContentContainer, _ resources: [String: PDFValue],
            _ start: CGAffineTransform, _ clip: CGRect?, _ depth: Int
        ) {
            guard depth < 8 else { return }
            let objects = file.resolve(resources["XObject"]).dictionaryValue ?? [:]
            var ctm = start
            var stack: [CGAffineTransform] = []
            for operation in PDFContentStream.parse(bytes) {
                switch operation.name {
                case "q": stack.append(ctm)
                case "Q": ctm = stack.popLast() ?? ctm
                case "cm":
                    let n = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
                    if n.count >= 6 {
                        ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(ctm)
                    }
                case PDFContentStream.inlineImage: note(operation.range)
                case "Do":
                    guard let entry = objects[operation.operands.last?.nameValue ?? ""], let stream = file.resolve(entry).streamValue
                    else { continue }
                    switch stream.dictionary["Subtype"]?.nameValue {
                    case "Image": note(operation.range)
                    case "Form":
                        guard let number = entry.referenceValue?.number, open.insert(number).inserted, let body = file.decode(stream)
                        else { continue }
                        defer { open.remove(number) }
                        let n = file.resolve(stream.dictionary["Matrix"]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
                        let inner = n.count >= 6
                            ? CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(ctm) : ctm
                        let box = PDFFormReader.rect(stream.dictionary["BBox"], in: file).applying(inner)
                        walk(
                            [UInt8](body), .form(number), file.resolve(stream.dictionary["Resources"]).dictionaryValue ?? resources,
                            inner, clip.map { $0.intersection(box) } ?? box, depth + 1
                        )
                    default: break
                    }
                default: break
                }
            }

            func note(_ range: Range<Int>) {
                let frame = CGRect(x: 0, y: 0, width: 1, height: 1).applying(ctm)
                // A hairline is a rule somebody drew with a picture, and one
                // outside its form isn't showing.
                guard frame.width > 2, frame.height > 2, abs(ctm.a * ctm.d - ctm.b * ctm.c) > 1e-6,
                      clip.map({ $0.intersects(frame) }) ?? true
                else { return }
                found.append(Placement(id: found.count, frame: frame, container: container, range: range, transform: ctm))
            }
        }

        walk(
            [UInt8](file.contentBytes(forPage: page) ?? Data()), .page,
            file.inherited("Resources", forPage: page).dictionaryValue ?? [:], .identity, nil, 0
        )
        return found
    }

    // MARK: - Changing

    /// Puts a picture into another box, stretching it if the box is another
    /// shape.
    static func move(_ placement: Placement, to frame: CGRect, onPage page: PDFValue, in file: PDFFile) throws -> Data {
        let old = placement.frame, new = frame.standardized
        guard new.width > 0.5, new.height > 0.5 else { throw PDFIncrementalWriter.WriteError.nothingToWrite }
        guard abs(old.minX - new.minX) > 0.01 || abs(old.minY - new.minY) > 0.01
            || abs(old.width - new.width) > 0.01 || abs(old.height - new.height) > 0.01
        else { throw PDFIncrementalWriter.WriteError.nothingToWrite }

        // On the page, from the old box to the new one…
        let scale = CGAffineTransform(scaleX: new.width / old.width, y: new.height / old.height)
        let shift = CGAffineTransform(translationX: -old.minX, y: -old.minY).concatenating(scale)
            .concatenating(CGAffineTransform(translationX: new.minX, y: new.minY))
        // …and the same thing said from inside the matrix it's drawn under.
        let matrix = placement.transform.concatenating(shift).concatenating(placement.transform.inverted())

        var writer = PDFIncrementalWriter(file: file)
        try splice(placement, onPage: page, in: file, into: &writer) { bytes in
            Data("q \(numbers(matrix)) cm ".utf8) + bytes + Data(" Q".utf8)
        }
        return try writer.build()
    }

    static func remove(_ placement: Placement, fromPage page: PDFValue, in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        try splice(placement, onPage: page, in: file, into: &writer) { _ in Data() }
        return try writer.build()
    }

    /// Puts another picture where this one is: as large as fits its box, in the
    /// middle of it.
    static func replace(_ placement: Placement, with image: Data, onPage page: PDFValue, in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        let embedded = try PDFImageWriter.embed(image, into: &writer)
        let old = placement.frame
        let scale = min(old.width / max(embedded.size.width, 1), old.height / max(embedded.size.height, 1))
        let size = CGSize(width: embedded.size.width * scale, height: embedded.size.height * scale)
        let frame = CGRect(x: old.midX - size.width / 2, y: old.midY - size.height / 2, width: size.width, height: size.height)
        try splice(placement, onPage: page, in: file, into: &writer) { _ in Data() }
        try PDFImageWriter.place(embedded, at: frame, onPage: page, in: file, into: &writer)
        return try writer.build()
    }

    /// Changes the bytes of the one operator that draws a picture.
    private static func splice(
        _ placement: Placement, onPage page: PDFValue, in file: PDFFile, into writer: inout PDFIncrementalWriter,
        _ change: (Data) -> Data
    ) throws {
        func changed(_ bytes: Data) throws -> Data {
            guard placement.range.upperBound <= bytes.count else { throw PlacementError.gone }
            return bytes[0 ..< placement.range.lowerBound] + change(bytes[placement.range]) + bytes[placement.range.upperBound...]
        }

        switch placement.container {
        case .page:
            guard let number = page.referenceValue?.number, var entries = writer.current(page).dictionaryValue,
                  let bytes = file.contentBytes(forPage: page)
            else { throw PlacementError.gone }
            entries["Contents"] = writer.add(.stream(PDFObjectWriter.stream(try changed(bytes))))
            writer.set(number, to: .dictionary(entries))
        case let .form(number):
            guard let form = file.object(number).streamValue, let bytes = file.decode(form) else { throw PlacementError.gone }
            var entries = form.dictionary
            for key in ["Filter", "DecodeParms", "Length"] { entries.removeValue(forKey: key) }
            writer.set(number, to: .stream(PDFObjectWriter.stream(try changed(bytes), extra: entries)))
        }
    }

    private static func numbers(_ matrix: CGAffineTransform) -> String {
        [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty].map(PDFObjectWriter.number).joined(separator: " ")
    }
}
