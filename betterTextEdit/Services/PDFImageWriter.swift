import CoreGraphics
import Foundation
import ImageIO

/// Puts a picture on a page.
///
/// A PDF holds an image as an XObject — a stream of samples with a dictionary
/// saying how wide it is, how many bits a sample has, and what colour space to
/// read it in — which the page then draws by name, at whatever size and place a
/// matrix puts it. Nothing about that is the file format the picture arrived
/// in, so there are exactly two ways to get one in.
///
/// A JPEG goes in as itself. `DCTDecode` *is* JPEG, so the bytes are copied
/// across untouched and the picture keeps the size and the exact pixels it had
/// on disk. Anything else — a PNG, a TIFF, a HEIC off a phone — has no filter
/// that names it, so it is decoded to raw samples and deflated, and what was a
/// 200 KB screenshot becomes a megabyte of RGB. That is the trade the format
/// makes, not a shortcut taken here.
///
/// Transparency is the part that has no equivalent at all: a PDF image has no
/// alpha channel. What it has is a `/SMask`, a second image, greyscale, the same
/// size, whose samples are the alpha — so a picture with soft edges arrives as
/// two streams that a reader multiplies together.
enum PDFImageWriter {
    enum ImageError: LocalizedError {
        case unreadable
        case separatedColour
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: "That picture couldn’t be read."
            case .separatedColour: "That JPEG is in CMYK, which betterTextEdit can’t add to a PDF yet."
            case .tooLarge: "That picture has too many pixels to put in a PDF."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .unreadable:
                "It may be damaged, or in a format macOS doesn’t read."
            case .separatedColour:
                "A CMYK JPEG can only go in as itself or be converted, and converting it would "
                    + "change the colours it was separated for. Save it as RGB and add it again."
            case .tooLarge:
                "Scale it down and add it again."
            }
        }
    }

    /// A picture written into the file, and the size it was written at.
    ///
    /// The size is in samples rather than points. What it settles is the shape:
    /// the rectangle a picture is drawn into is chosen from its proportions,
    /// and a picture drawn into a rectangle of another shape is a picture that
    /// has been stretched.
    struct Embedded {
        let reference: PDFValue
        let size: CGSize
    }

    /// Past this the raw samples alone are hundreds of megabytes, and the file
    /// they would go into is not one anybody wants. It only bites the pictures
    /// that have to be decoded — a JPEG of any size is copied across as it is.
    private static let sampleLimit = 24_000_000

    // MARK: - Putting one on a page

    /// Adds a picture to a page and hands back the whole file.
    ///
    /// `rect` is where it goes, in page space. Nil asks for the placement
    /// nobody has to be asked about: scaled to fit within `Self.fraction` of
    /// the page and centred on it.
    static func add(
        _ image: Data, at rect: CGRect? = nil, toPage page: PDFValue, in file: PDFFile
    ) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        let embedded = try embed(image, into: &writer)
        let target = rect ?? frame(for: embedded.size, on: file.cropBox(forPage: page))
        try place(embedded, at: target, onPage: page, in: file, into: &writer)
        return try writer.build()
    }

    /// How much of the page a picture takes when nothing has said.
    static let fraction: CGFloat = 0.6

    /// Where a picture goes when nobody has said where.
    ///
    /// Its own proportions, at whatever scale fits inside `fraction` of the
    /// page both ways, centred on what the reader is shown. Never enlarged: a
    /// picture of a hundred pixels blown up to half a page is a hundred pixels
    /// with the blur showing, and a picture at its own size is at least honest
    /// about how much of it there is.
    ///
    /// A page's `/Rotate` turns everything drawn on it, the picture included,
    /// about the centre of the page — which is where this puts it, so it is
    /// centred whichever way up the page is shown.
    static func frame(for size: CGSize, on box: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return box }
        let scale = min(
            box.width * fraction / size.width,
            box.height * fraction / size.height,
            1
        )
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(
            x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height
        )
    }

    /// Names an embedded picture on a page and draws it into a rectangle.
    static func place(
        _ image: Embedded,
        at rect: CGRect,
        onPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        let name = try PDFPageResources.add(
            image.reference, to: "XObject", ofPage: page, in: file, into: &writer
        )
        try PDFContentAppender.append(
            operators(drawing: name, at: rect), toPage: page, in: file, into: &writer
        )
    }

    /// The operators that draw a named image into a rectangle of page space.
    ///
    /// An image XObject is drawn in a unit square with its own bottom left at
    /// the origin, whatever its pixels are, so the matrix that places one is
    /// simply the rectangle it is going into: width and height for the scale,
    /// the corner for the translation. Nothing else is needed for `Do` — no
    /// colour, no state — and the pair around it is there so that the state the
    /// rest of the page is drawn in is the state it was in before.
    static func operators(drawing name: String, at rect: CGRect) -> Data {
        let box = rect.standardized
        func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }
        return Data("""
        q
        \(number(box.width)) 0 0 \(number(box.height)) \(number(box.minX)) \(number(box.minY)) cm
        \(PDFObjectWriter.escaped(name: name)) Do
        Q

        """.utf8)
    }

    // MARK: - Measuring

    /// How many samples across and down a picture is once the note about which
    /// way up it goes has been spent.
    ///
    /// Read from the file's properties rather than by decoding it, because the
    /// answer is wanted before the picture is embedded — a page cut to fit a
    /// scan has to state its size before anything is drawn on it — and decoding
    /// a folder of scans twice over costs a second a page for nothing.
    static func size(of image: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        let (seen, by, _) = orientation(of: source).applied(to: width, by: height)
        return CGSize(width: seen, height: by)
    }

    // MARK: - Embedding

    /// Writes a picture into the file as an image XObject.
    static func embed(_ image: Data, into writer: inout PDFIncrementalWriter) throws -> Embedded {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil) else {
            throw ImageError.unreadable
        }
        let turn = orientation(of: source)

        if let header = JPEGHeader(image) {
            // Four components is CMYK, and there is no honest cheap answer:
            // passing it through means writing a colour space this engine can't
            // check the inversion of, and decoding it means converting colours
            // that were separated deliberately.
            guard header.components != 4 else { throw ImageError.separatedColour }
            // A photograph off a phone is stored the way the sensor read it,
            // with a note saying which way up it goes. Copying the bytes across
            // would copy the pixels and lose the note, so it goes down the
            // other path and is turned on the way.
            if header.isPassable, turn == .up {
                return passThrough(image, header: header, into: &writer)
            }
        }
        return try raster(source, turn: turn, into: &writer)
    }

    /// A JPEG written as itself: the bytes on disk become the stream, and
    /// `DCTDecode` is what turns them back into pixels.
    private static func passThrough(
        _ image: Data, header: JPEGHeader, into writer: inout PDFIncrementalWriter
    ) -> Embedded {
        let stream = PDFObjectWriter.stream(image, extra: [
            "Type": .name("XObject"),
            "Subtype": .name("Image"),
            "Width": .integer(header.width),
            "Height": .integer(header.height),
            "BitsPerComponent": .integer(header.precision),
            "ColorSpace": .name(header.components == 1 ? "DeviceGray" : "DeviceRGB"),
            "Filter": .name("DCTDecode"),
        ], compress: false)
        return Embedded(
            reference: writer.add(.stream(stream)),
            size: CGSize(width: header.width, height: header.height)
        )
    }

    /// Everything else: decoded to samples, written as RGB, with whatever
    /// transparency it had carried alongside as a mask.
    ///
    /// Everything comes out as RGB whatever it went in as, so a grey picture
    /// pays three bytes a pixel — which Flate takes most of the way back, since
    /// the three are identical. The alternative is a colour space per format
    /// and a decision per picture, for a saving the compressor already makes.
    private static func raster(
        _ source: CGImageSource, turn: Orientation, into writer: inout PDFIncrementalWriter
    ) throws -> Embedded {
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageError.unreadable
        }
        let (width, height, transform) = turn.applied(to: decoded.width, by: decoded.height)
        guard width > 0, height > 0 else { throw ImageError.unreadable }
        guard width * height <= sampleLimit else { throw ImageError.tooLarge }

        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ImageError.unreadable }
        context.concatenate(transform)
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
        guard let raw = context.data else { throw ImageError.unreadable }

        let count = width * height
        var samples = [UInt8](repeating: 0, count: count * 3)
        var mask = [UInt8](repeating: 0xFF, count: count)
        var isTransparent = false

        let pixels = raw.bindMemory(to: UInt8.self, capacity: count * 4)
        samples.withUnsafeMutableBufferPointer { rgb in
            mask.withUnsafeMutableBufferPointer { alpha in
                for index in 0 ..< count {
                    let pixel = index * 4
                    let opacity = pixels[pixel + 3]
                    alpha[index] = opacity
                    guard opacity != 0 else {
                        isTransparent = true
                        continue
                    }
                    if opacity == 0xFF {
                        rgb[index * 3] = pixels[pixel]
                        rgb[index * 3 + 1] = pixels[pixel + 1]
                        rgb[index * 3 + 2] = pixels[pixel + 2]
                        continue
                    }
                    // A bitmap context holds colour multiplied by the alpha; a
                    // `/SMask` states the two separately, and a reader that
                    // multiplies an already-multiplied sample draws a picture
                    // whose soft edges are darker than they were.
                    isTransparent = true
                    for channel in 0 ..< 3 {
                        rgb[index * 3 + channel] =
                            UInt8(min(255, Int(pixels[pixel + channel]) * 255 / Int(opacity)))
                    }
                }
            }
        }

        var dictionary: [String: PDFValue] = [
            "Type": .name("XObject"),
            "Subtype": .name("Image"),
            "Width": .integer(width),
            "Height": .integer(height),
            "BitsPerComponent": .integer(8),
            "ColorSpace": .name("DeviceRGB"),
        ]
        if isTransparent {
            dictionary["SMask"] = writer.add(.stream(PDFObjectWriter.stream(Data(mask), extra: [
                "Type": .name("XObject"),
                "Subtype": .name("Image"),
                "Width": .integer(width),
                "Height": .integer(height),
                "BitsPerComponent": .integer(8),
                "ColorSpace": .name("DeviceGray"),
            ])))
        }
        return Embedded(
            reference: writer.add(.stream(PDFObjectWriter.stream(Data(samples), extra: dictionary))),
            size: CGSize(width: width, height: height)
        )
    }

    // MARK: - Which way up

    /// What a file says about the way its picture is stored, which is not
    /// always the way it is meant to be seen.
    ///
    /// A camera writes the sensor's rows in the order it read them and states
    /// separately how the result should be turned. Nothing in a PDF carries
    /// that note, so it has to be spent here — the samples are written the way
    /// up they are meant to be looked at.
    enum Orientation: Int {
        case up = 1
        case upMirrored = 2
        case down = 3
        case downMirrored = 4
        case leftMirrored = 5
        case right = 6
        case rightMirrored = 7
        case left = 8

        /// The size the picture is seen at and the transform that gets it
        /// there, given the size it is stored at.
        func applied(to width: Int, by height: Int) -> (Int, Int, CGAffineTransform) {
            let w = CGFloat(width), h = CGFloat(height)
            return switch self {
            case .up:
                (width, height, .identity)
            case .upMirrored:
                (width, height, CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0))
            case .down:
                (width, height, CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h))
            case .downMirrored:
                (width, height, CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h))
            // The four that come out on end, and swap the picture's sides
            // with it. The two mirrored ones are reflections in the two
            // diagonals: 5 leaves the corner stored first as the corner seen
            // first, and 7 sends it to the one diagonally opposite. They are
            // each other read backwards, which is exactly how one comes to be
            // written for the other.
            case .leftMirrored:
                (height, width, CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w))
            case .right:
                (height, width, CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w))
            case .rightMirrored:
                (height, width, CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
            case .left:
                (height, width, CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0))
            }
        }
    }

    private static func orientation(of source: CGImageSource) -> Orientation {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let stated = properties?[kCGImagePropertyOrientation] as? Int,
              let orientation = Orientation(rawValue: stated)
        else { return .up }
        return orientation
    }

    // MARK: - What a JPEG says about itself

    /// The frame header of a JPEG: the one segment that states the picture's
    /// size and how many components it is made of.
    ///
    /// Read here rather than asked of ImageIO because the question is not "what
    /// are the pixels" but "may these exact bytes be handed to a PDF reader as
    /// they stand" — and that depends on how the file is coded, which a decoded
    /// image no longer says. `DCTDecode` is baseline JPEG; a progressive one is
    /// still a JPEG, still opens everywhere else, and is refused by enough PDF
    /// readers that copying it in would produce a file that renders here and
    /// nowhere else. Those go down the decoding path instead.
    struct JPEGHeader {
        var width: Int
        var height: Int
        var components: Int
        var precision: Int
        /// Whether the coding is one `DCTDecode` is defined over.
        var isSequential: Bool

        /// Whether the bytes can be copied into a PDF as they stand.
        var isPassable: Bool {
            isSequential && precision == 8 && (components == 1 || components == 3)
        }

        init?(_ data: Data) {
            let bytes = [UInt8](data)
            guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }

            var index = 2
            while index + 3 < bytes.count {
                guard bytes[index] == 0xFF else { return nil }
                // A marker may be padded with any number of 0xFF bytes.
                var marker = bytes[index + 1]
                while marker == 0xFF, index + 2 < bytes.count {
                    index += 1
                    marker = bytes[index + 1]
                }
                // The markers that stand alone, with no segment behind them.
                if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9) {
                    index += 2
                    continue
                }
                let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
                guard length >= 2, index + 1 + length < bytes.count else { return nil }

                switch marker {
                // Every frame marker except the three that mean something else:
                // 0xC4 is a Huffman table, 0xC8 is reserved, 0xCC is an
                // arithmetic coding table.
                case 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
                    guard length >= 8 else { return nil }
                    precision = Int(bytes[index + 4])
                    height = Int(bytes[index + 5]) << 8 | Int(bytes[index + 6])
                    width = Int(bytes[index + 7]) << 8 | Int(bytes[index + 8])
                    components = Int(bytes[index + 9])
                    // Baseline and extended sequential, both of which are what
                    // every reader means by JPEG. Progressive, lossless and
                    // arithmetic coding are not.
                    isSequential = marker == 0xC0 || marker == 0xC1
                    guard width > 0, height > 0, components > 0 else { return nil }
                    return

                case 0xDA:
                    // The scan begins and no frame header was found.
                    return nil

                default:
                    index += 2 + length
                }
            }
            return nil
        }
    }
}
