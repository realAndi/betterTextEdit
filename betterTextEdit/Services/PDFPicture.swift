import CoreGraphics
import Foundation
import ImageIO

/// A picture in a PDF, whatever it's stored as, as pixels that can be changed.
///
/// A PDF can hold a picture in any of half a dozen codings and as many kinds of
/// colour, with palettes, inverted samples and profiles of its own. Rather than
/// take each of those apart, this makes a little document with nothing in it
/// but the picture and has Core Graphics draw that, a pixel to a pixel — so
/// anything the Mac can show can be worked on, and comes out looking the way
/// it's shown.
struct PDFPicture {
    let file: PDFFile
    let entry: PDFValue
    let dictionary: [String: PDFValue]
    let width: Int
    let height: Int

    /// Larger than any scan or photograph, and short of what would exhaust
    /// memory.
    private static let pixelLimit = 200_000_000

    init?(_ entry: PDFValue, in file: PDFFile) {
        guard let stream = file.resolve(entry).streamValue, stream.dictionary["Subtype"]?.nameValue == "Image",
              let width = file.resolve(stream.dictionary["Width"]).intValue,
              let height = file.resolve(stream.dictionary["Height"]).intValue,
              width > 0, height > 0, width < 100_000, height < 100_000, width * height <= Self.pixelLimit
        else { return nil }
        self.file = file
        self.entry = entry
        dictionary = stream.dictionary
        self.width = width
        self.height = height
    }

    /// A shape to pour a colour through, rather than a picture with colours of
    /// its own.
    var isStencil: Bool { file.resolve(dictionary["ImageMask"]).boolValue == true }

    var codings: [String] { file.resolve(dictionary["Filter"]).asArray.compactMap { file.resolve($0).nameValue } }

    /// How many inks it has: one for grey, three for RGB, four for CMYK — or
    /// `nil` where that takes more working out than it's worth.
    var components: Int? {
        if isStencil { return 1 }
        var space = file.resolve(dictionary["ColorSpace"])
        if space.asArray.first?.nameValue == "Indexed" { space = file.resolve(space.asArray.dropFirst().first) }
        switch space.asArray.first.flatMap({ file.resolve($0).nameValue }) {
        case "DeviceGray", "CalGray", "G": return 1
        case "DeviceRGB", "CalRGB", "Lab", "RGB": return 3
        case "DeviceCMYK", "CMYK": return 4
        case "ICCBased": return file.resolve(space.asArray.last).streamValue?.dictionary["N"]?.intValue
        default: return nil
        }
    }

    // MARK: - Drawing

    /// The picture drawn into a bitmap, at its own size or smaller. Without its
    /// transparency, which is a second picture and is dealt with as one.
    func drawn(width: Int? = nil, height: Int? = nil) -> CGContext? {
        let width = width ?? self.width, height = height ?? self.height
        let isGrey = components == 1
        guard let sheet = try? PDFPageImporter.sheet(showing: entry, size: CGSize(width: self.width, height: self.height), from: file),
              let provider = CGDataProvider(data: sheet as CFData),
              let page = CGPDFDocument(provider)?.page(at: 1),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: isGrey ? CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)! : CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: isGrey ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.saveGState()
        context.interpolationQuality = width == self.width && height == self.height ? .none : .high
        context.scaleBy(x: CGFloat(width) / CGFloat(self.width), y: CGFloat(height) / CGFloat(self.height))
        context.drawPDFPage(page)
        context.restoreGState()
        return context
    }

    // MARK: - Writing back

    /// A bitmap as a picture for a PDF: a JPEG at the quality given, or every
    /// sample as it is.
    static func stream(of context: CGContext, quality: CGFloat?) -> PDFStream? {
        let isGrey = context.colorSpace?.model == .monochrome
        var entries: [String: PDFValue] = [
            "Type": .name("XObject"), "Subtype": .name("Image"), "BitsPerComponent": .integer(8),
            "Width": .integer(context.width), "Height": .integer(context.height),
            "ColorSpace": .name(isGrey ? "DeviceGray" : "DeviceRGB"),
        ]
        if let quality {
            let data = NSMutableData()
            guard let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            entries["Filter"] = .name("DCTDecode")
            entries["Length"] = .integer(data.length)
            return PDFStream(dictionary: entries, raw: data as Data)
        }
        guard let base = context.data else { return nil }
        let bytes = base.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
        var samples = Data(capacity: context.width * context.height * (isGrey ? 1 : 3))
        for row in 0 ..< context.height {
            let line = bytes + row * context.bytesPerRow
            if isGrey {
                samples.append(line, count: context.width)
            } else {
                for column in 0 ..< context.width { samples.append(line + column * 4, count: 3) }
            }
        }
        return PDFObjectWriter.stream(samples, extra: entries)
    }

    /// The same for a stencil: a bit to a pixel, dark where colour goes through.
    private static func stencil(of context: CGContext) -> PDFStream? {
        guard let base = context.data else { return nil }
        let bytes = base.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
        let stride = (context.width + 7) / 8
        var bits = [UInt8](repeating: 0xFF, count: stride * context.height)
        for row in 0 ..< context.height {
            for column in 0 ..< context.width where bytes[row * context.bytesPerRow + column] < 128 {
                bits[row * stride + column / 8] &= ~(0x80 >> UInt8(column % 8))
            }
        }
        return PDFObjectWriter.stream(Data(bits), extra: [
            "Type": .name("XObject"), "Subtype": .name("Image"), "ImageMask": .bool(true), "BitsPerComponent": .integer(1),
            "Width": .integer(context.width), "Height": .integer(context.height),
        ])
    }

    // MARK: - Redacting

    /// The picture with everything under `areas` painted out, where `ctm` is
    /// what puts it on the page. `nil` if it can't be done, in which case the
    /// picture can't be kept.
    func redacting(_ areas: [CGRect], drawnBy ctm: CGAffineTransform, into writer: inout PDFIncrementalWriter) -> PDFValue? {
        guard abs(ctm.a * ctm.d - ctm.b * ctm.c) > 1e-9, let context = drawn() else { return nil }

        // From the page, back through the picture's own square, to its pixels.
        let toPixels = ctm.inverted().concatenating(CGAffineTransform(scaleX: CGFloat(width), y: CGFloat(height)))
        let marks = CGMutablePath()
        for area in areas { marks.addPath(CGPath(rect: area, transform: nil), transform: toPixels) }
        context.setAllowsAntialiasing(false)
        let isMask = isStencil
        context.setFillColor(gray: isMask ? 1 : 0, alpha: 1)
        context.setStrokeColor(gray: isMask ? 1 : 0, alpha: 1)
        // And the pixels the edge runs through.
        context.setLineWidth(2)
        context.addPath(marks)
        context.drawPath(using: .fillStroke)

        if isMask { return Self.stencil(of: context).map { .stream($0) } }
        let isPhotograph = codings.contains { ["DCTDecode", "DCT", "JPXDecode"].contains($0) }
        guard var stream = Self.stream(of: context, quality: isPhotograph ? 0.92 : nil) else { return nil }

        // The outline of something transparent can say what it was.
        for key in ["SMask", "Mask"] {
            guard let mask = dictionary[key], file.resolve(mask).streamValue != nil else { continue }
            guard let picture = PDFPicture(mask, in: file) else { return nil }
            guard let covered = picture.redactingMask(marks: areas, drawnBy: ctm) else { return nil }
            stream.dictionary[key] = writer.add(covered)
        }
        return .stream(stream)
    }

    /// A mask with the marked part made solid, so the paint over the picture
    /// shows and nothing about its shape does.
    private func redactingMask(marks areas: [CGRect], drawnBy ctm: CGAffineTransform) -> PDFValue? {
        guard let context = drawn() else { return nil }
        let toPixels = ctm.inverted().concatenating(CGAffineTransform(scaleX: CGFloat(width), y: CGFloat(height)))
        let marks = CGMutablePath()
        for area in areas { marks.addPath(CGPath(rect: area, transform: nil), transform: toPixels) }
        context.setAllowsAntialiasing(false)
        // Solid is white in a soft mask, and dark in a stencil.
        let solid: CGFloat = isStencil ? 0 : 1
        context.setFillColor(gray: solid, alpha: 1)
        context.setStrokeColor(gray: solid, alpha: 1)
        context.setLineWidth(2)
        context.addPath(marks)
        context.drawPath(using: .fillStroke)
        return (isStencil ? Self.stencil(of: context) : Self.stream(of: context, quality: nil)).map { .stream($0) }
    }
}
