import CoreGraphics
import Foundation

/// Making a PDF small enough to send.
///
/// Nearly all of a large PDF is pictures, and nearly all of those have far more
/// detail than the size they're printed at can show. So each is measured
/// against the largest it's ever drawn, brought down to the detail asked for,
/// and stored as a JPEG — if that comes out smaller, and not otherwise. The
/// rest is housekeeping that costs nothing to look at: streams nobody
/// compressed, copies of the same thing, thumbnails a reader makes for itself,
/// and everything an old version left behind.
///
/// Text, fonts and drawing are never touched. A page looks the same at any
/// setting, except for its photographs.
enum PDFCompressor {
    enum Quality: String, CaseIterable, Identifiable, Sendable {
        case best, balanced, smallest

        var id: String { rawValue }

        /// Dots to the inch. A screen shows about 110 to 220, and print rarely
        /// needs more than 300.
        var resolution: CGFloat {
            switch self {
            case .best: 220
            case .balanced: 150
            case .smallest: 96
            }
        }

        var jpegQuality: CGFloat {
            switch self {
            case .best: 0.8
            case .balanced: 0.62
            case .smallest: 0.4
            }
        }
    }

    struct Result: Sendable {
        let data: Data
        let before: Int
        let after: Int
        let picturesReduced: Int
    }

    /// `original` is the file's size as it stands. What comes back is never
    /// larger: if there was nothing to gain, it's the same file.
    static func compress(_ file: PDFFile, to quality: Quality) throws -> Result {
        var writer = PDFIncrementalWriter(file: file)
        let sizes = drawnSizes(in: file)
        var reduced = 0
        var seen: [Data: Int] = [:]
        var duplicates: [Int: Int] = [:]

        for number in 1 ... max(file.maximumObjectNumber, 1) {
            guard let stream = file.object(number).streamValue else { continue }
            var current = stream
            if stream.dictionary["Subtype"]?.nameValue == "Image", let size = sizes[number] {
                if let smaller = picture(.reference(number: number, generation: 0), in: file, drawnAt: size, quality: quality) {
                    current = smaller
                    reduced += 1
                }
            } else if let packed = packed(stream, in: file) {
                current = packed
            }

            // The same stream twice, dictionary and all, only needs to be there
            // once: a logo on every page is often a logo per page.
            let fingerprint = PDFObjectWriter.data(for: .stream(current))
            if current.raw.count > 64, let first = seen[fingerprint] {
                duplicates[number] = first
            } else {
                if current.raw.count > 64 { seen[fingerprint] = number }
                if current != stream { writer.set(number, to: .stream(current)) }
            }
        }

        for page in file.pageReferences {
            guard let number = page.referenceValue?.number, var entries = writer.current(page).dictionaryValue,
                  entries.removeValue(forKey: "Thumb") != nil
            else { continue }
            writer.set(number, to: .dictionary(entries))
        }
        if !duplicates.isEmpty { merge(duplicates, in: file, into: &writer) }

        let revised = writer.hasChanges ? try PDFFile(revision: writer.build(), of: file) : file
        let data = try PDFDocumentRewriter.rewrite(revised, packing: true)
        guard data.count < file.bytes.count else {
            return Result(data: Data(file.bytes), before: file.bytes.count, after: file.bytes.count, picturesReduced: 0)
        }
        return Result(data: data, before: file.bytes.count, after: data.count, picturesReduced: reduced)
    }

    // MARK: - Pictures

    private static func picture(_ entry: PDFValue, in file: PDFFile, drawnAt size: CGSize, quality: Quality) -> PDFStream? {
        guard let picture = PDFPicture(entry, in: file), let stream = file.resolve(entry).streamValue,
              // A stencil is a bit to a pixel already, and fax-coded pages are
              // smaller than any JPEG of them.
              !picture.isStencil, !picture.codings.contains(where: { ["CCITTFaxDecode", "CCF", "JBIG2Decode"].contains($0) }),
              // Converting inks to light and back would change the colours
              // somebody mixed for a press.
              let components = picture.components, components == 1 || components == 3,
              file.resolve(stream.dictionary["BitsPerComponent"]).intValue ?? 8 >= 8 || picture.codings.contains("JPXDecode"),
              // A colour that means “see through” wouldn't survive a JPEG.
              file.resolve(stream.dictionary["Mask"]).arrayValue == nil,
              stream.raw.count > 4096
        else { return nil }

        let wanted = CGSize(width: size.width / 72 * quality.resolution, height: size.height / 72 * quality.resolution)
        let scale = max(wanted.width / CGFloat(picture.width), wanted.height / CGFloat(picture.height))
        // Only worth resampling for a real saving, and never upwards.
        let factor = scale < 0.85 ? scale : 1
        let isPhotograph = picture.codings.contains { ["DCTDecode", "DCT", "JPXDecode"].contains($0) }
        // Already a JPEG at a sensible size: another round only wears it down.
        guard factor < 1 || !isPhotograph || quality == .smallest else { return nil }

        let width = max(Int((CGFloat(picture.width) * factor).rounded()), 1)
        let height = max(Int((CGFloat(picture.height) * factor).rounded()), 1)
        guard let context = picture.drawn(width: width, height: height),
              var smaller = PDFPicture.stream(of: context, quality: quality.jpegQuality)
        else { return nil }
        // A screenshot or a chart is flat colour, which packs better exactly
        // than it does as a photograph — and doesn't come out smudged.
        if !isPhotograph, let exact = PDFPicture.stream(of: context, quality: nil), exact.raw.count <= smaller.raw.count { smaller = exact }
        guard smaller.raw.count < stream.raw.count * 9 / 10 else { return nil }

        for key in ["SMask", "Mask", "Intent", "Interpolate", "OC"] { smaller.dictionary[key] = stream.dictionary[key] }
        return smaller
    }

    /// The largest each picture is drawn anywhere in the document, in points.
    ///
    /// One that isn't found being drawn — it may be in a pattern, or an
    /// annotation — isn't in here, and is left as it is.
    static func drawnSizes(in file: PDFFile) -> [Int: CGSize] {
        var sizes: [Int: CGSize] = [:]
        var open = Set<Int>()

        func walk(_ bytes: [UInt8], _ resources: [String: PDFValue], _ start: CGAffineTransform, _ depth: Int) {
            guard depth < 8 else { return }
            let objects = file.resolve(resources["XObject"]).dictionaryValue ?? [:]
            guard !objects.isEmpty else { return }
            var ctm = start
            var stack: [CGAffineTransform] = []
            for operation in PDFContentStream.parse(bytes) {
                switch operation.name {
                case "q": stack.append(ctm)
                case "Q": ctm = stack.popLast() ?? ctm
                case "cm":
                    let n = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
                    guard n.count >= 6 else { continue }
                    ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(ctm)
                case "Do":
                    guard let entry = objects[operation.operands.last?.nameValue ?? ""], let number = entry.referenceValue?.number,
                          let stream = file.resolve(entry).streamValue
                    else { continue }
                    if stream.dictionary["Subtype"]?.nameValue == "Image" {
                        let old = sizes[number] ?? .zero
                        sizes[number] = CGSize(width: max(old.width, hypot(ctm.a, ctm.b)), height: max(old.height, hypot(ctm.c, ctm.d)))
                    } else if stream.dictionary["Subtype"]?.nameValue == "Form", open.insert(number).inserted, let body = file.decode(stream) {
                        defer { open.remove(number) }
                        let n = file.resolve(stream.dictionary["Matrix"]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
                        let inner = n.count >= 6
                            ? CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(ctm) : ctm
                        walk([UInt8](body), file.resolve(stream.dictionary["Resources"]).dictionaryValue ?? resources, inner, depth + 1)
                    }
                default: break
                }
            }
        }
        for page in file.pageReferences {
            guard let content = file.contentBytes(forPage: page) else { continue }
            walk([UInt8](content), file.inherited("Resources", forPage: page).dictionaryValue ?? [:], .identity, 0)
        }
        return sizes
    }

    // MARK: - Everything else

    /// A stream packed with Flate, if it isn't packed or is packed worse.
    private static func packed(_ stream: PDFStream, in file: PDFFile) -> PDFStream? {
        let codings = file.resolve(stream.dictionary["Filter"]).asArray.compactMap { file.resolve($0).nameValue }
        guard codings != ["FlateDecode"], !codings.contains(where: PDFFilters.imageFilters.contains), !codings.contains("Crypt"),
              let body = file.decode(stream)
        else { return nil }
        var entries = stream.dictionary
        for key in ["Filter", "DecodeParms", "DP", "Length"] { entries.removeValue(forKey: key) }
        let result = PDFObjectWriter.stream(body, extra: entries)
        return result.raw.count < stream.raw.count ? result : nil
    }

    /// Points everything that named a copy at the one that's kept.
    private static func merge(_ duplicates: [Int: Int], in file: PDFFile, into writer: inout PDFIncrementalWriter) {
        func redirected(_ value: PDFValue, _ depth: Int = 0) -> PDFValue {
            guard depth < 96 else { return value }
            switch value {
            case let .reference(number, _):
                return duplicates[number].map { .reference(number: $0, generation: file.generation(of: $0)) } ?? value
            case let .array(items): return .array(items.map { redirected($0, depth + 1) })
            case let .dictionary(entries): return .dictionary(entries.mapValues { redirected($0, depth + 1) })
            case let .stream(stream):
                return .stream(PDFStream(dictionary: stream.dictionary.mapValues { redirected($0, depth + 1) }, raw: stream.raw))
            default: return value
            }
        }
        for number in 1 ... max(file.maximumObjectNumber, 1) where duplicates[number] == nil {
            let value = writer.current(.reference(number: number, generation: 0))
            let changed = redirected(value)
            if changed != value { writer.set(number, to: changed) }
        }
    }
}
