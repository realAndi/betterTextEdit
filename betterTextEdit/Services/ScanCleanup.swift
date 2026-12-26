import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Turns a photograph of a sheet of paper into something worth reading.
///
/// Two corrections, and they are not the same kind of thing. A phone held over
/// a page sees a trapezium rather than a rectangle, and no amount of adjusting
/// the tones will straighten it — that is geometry, and it is undone by knowing
/// where the four corners of the sheet went. The other is that paper
/// photographed indoors is grey, and the ink on it is grey as well; a scanner
/// deals with that by lighting the page itself, and a camera has to be told
/// what the paper was.
///
/// Deliberately gentle on the tones. The temptation is to threshold — every
/// sample either paper or ink — which produces a small file and a page that
/// looks like a fax: hairlines gone, greys gone, anti-aliased type turned to
/// gravel. What is wanted is a page somebody can read and a photograph nobody
/// has to squint at, so the paper is brought back to white and the contrast
/// nudged, and everything in between stays in between.
///
/// Nothing here looks for the corners. Finding them is a recognizer's job, in
/// the same way reading the words is, and it belongs on the same side of the
/// line: the quad arrives as four points and this is arithmetic on them, so it
/// can be held to an answer exactly rather than to whatever a model on disk
/// says this year.
enum ScanCleanup {
    /// Where the sheet's four corners fell in the picture, as fractions of it.
    ///
    /// Normalized with y up from the bottom left, which is how Vision states a
    /// rectangle and how Core Image wants one — so nothing between the two ends
    /// has to flip anything, and the classic upside-down deskew cannot happen.
    struct Quad: Equatable {
        var topLeft: CGPoint
        var topRight: CGPoint
        var bottomLeft: CGPoint
        var bottomRight: CGPoint

        /// The whole frame, which is what a picture with no sheet found in it
        /// is treated as.
        static let whole = Quad(
            topLeft: CGPoint(x: 0, y: 1),
            topRight: CGPoint(x: 1, y: 1),
            bottomLeft: CGPoint(x: 0, y: 0),
            bottomRight: CGPoint(x: 1, y: 0)
        )

        var corners: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

        /// The same four points in a picture's own coordinates.
        func placed(in extent: CGRect) -> Quad {
            func point(_ corner: CGPoint) -> CGPoint {
                CGPoint(
                    x: extent.minX + corner.x * extent.width,
                    y: extent.minY + corner.y * extent.height
                )
            }
            return Quad(
                topLeft: point(topLeft), topRight: point(topRight),
                bottomLeft: point(bottomLeft), bottomRight: point(bottomRight)
            )
        }

        /// How much of the frame the quad covers, by the shoelace formula.
        var area: CGFloat {
            let points = corners
            var sum: CGFloat = 0
            for (index, point) in points.enumerated() {
                let next = points[(index + 1) % points.count]
                sum += point.x * next.y - next.x * point.y
            }
            return abs(sum) / 2
        }

        /// How far the furthest corner is from the corner of the frame it
        /// stands for.
        var skew: CGFloat {
            zip(corners, Quad.whole.corners).reduce(0) { furthest, pair in
                max(furthest, hypot(pair.0.x - pair.1.x, pair.0.y - pair.1.y))
            }
        }

        /// Whether correcting to this quad would be an improvement.
        ///
        /// Two ways it would not be. A quad covering a corner of the frame is
        /// not the sheet — it is a book on the desk beside it, or the shadow
        /// under one — and cropping to it would throw the page away. And a quad
        /// that is the frame, to within a hair, describes a photograph that was
        /// taken square: correcting it would resample every sample in the
        /// picture to move nothing, which costs sharpness and buys none.
        var isWorthCorrecting: Bool {
            area >= Self.leastArea && skew >= Self.leastSkew
        }

        /// Less of the frame than this, and what was found is not the page.
        private static let leastArea: CGFloat = 0.25
        /// A corner within this fraction of the frame's own is square enough.
        private static let leastSkew: CGFloat = 0.01
    }

    // MARK: - What can be worked on at all

    /// Whether a picture has a size worth asking about.
    ///
    /// A Core Image recipe is not a picture but a program, and one built from a
    /// colour has no bounds at all — its extent is infinite, and rendering or
    /// measuring one is a request for every pixel there could ever be. So every
    /// entry point here asks first, and hands back what it was given rather than
    /// setting a renderer off after infinity.
    static func measurable(_ extent: CGRect) -> Bool {
        !extent.isNull && !extent.isInfinite && !extent.isEmpty
            && extent.width.isFinite && extent.height.isFinite
    }

    // MARK: - Geometry

    /// The picture with the sheet in it pulled back into a rectangle.
    ///
    /// A perspective correction is exact rather than approximate: four points
    /// and their four destinations determine the projection completely, so a
    /// page photographed at an angle comes back with its lines parallel and its
    /// type the same size at the top as at the bottom. What it cannot do is
    /// invent the resolution the far edge lost, which is why a scan taken at a
    /// steep angle is still softer along one side.
    ///
    /// A quad not worth correcting leaves the picture exactly as it was, rather
    /// than passing it through the filter to be resampled for nothing.
    static func deskewed(_ image: CIImage, to quad: Quad) -> CIImage {
        guard quad.isWorthCorrecting else { return image }
        let placed = quad.placed(in: image.extent)

        let filter = CIFilter.perspectiveCorrection()
        filter.inputImage = image
        filter.topLeft = placed.topLeft
        filter.topRight = placed.topRight
        filter.bottomLeft = placed.bottomLeft
        filter.bottomRight = placed.bottomRight
        filter.crop = true
        guard let output = filter.outputImage, measurable(output.extent) else {
            return image
        }
        return atOrigin(output)
    }

    /// The same picture with its bottom-left corner at zero.
    ///
    /// A corrected image keeps the extent the correction landed on, and an
    /// extent that does not start at the origin is a picture every renderer
    /// downstream has to remember to offset.
    static func atOrigin(_ image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.minX != 0 || extent.minY != 0 else { return image }
        return image.transformed(
            by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
        )
    }

    // MARK: - Tone

    /// The colour the paper actually came out, which is the one that has to
    /// become white.
    ///
    /// The brightest sample rather than the average: the average of a page is
    /// the paper mixed with the ink on it, and correcting to that would take
    /// the paper past white and lose everything faint written on it. Correcting
    /// to the brightest cannot overshoot, since by definition nothing in the
    /// picture is brighter than what is being sent to white.
    ///
    /// The context is handed in because sampling means rendering, and a picture
    /// this size should be rendered by whatever context is already drawing the
    /// review — not by a second one made per page.
    ///
    /// Stated in the space the filters work in rather than in the picture's
    /// own, which is what the `nil` colour space asks for. The only thing this
    /// number is ever handed to is another filter, and a value sampled through
    /// sRGB and then divided into a linear working value is a correction that
    /// is right in neither space.
    static func whitePoint(of image: CIImage, using context: CIContext) -> CIColor? {
        let extent = image.extent
        guard measurable(extent) else { return nil }

        let filter = CIFilter.areaMaximum()
        filter.inputImage = image
        filter.extent = extent
        guard let output = filter.outputImage else { return nil }

        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            context.render(
                output,
                toBitmap: base,
                rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: nil
            )
        }
        return CIColor(
            red: CGFloat(pixel[0]) / 255,
            green: CGFloat(pixel[1]) / 255,
            blue: CGFloat(pixel[2]) / 255
        )
    }

    /// Below this the brightest thing in the picture is not paper.
    ///
    /// A photograph taken in the dark, or of a screen, or of nothing — sending
    /// its brightest sample to white would multiply every sample in it several
    /// times over and produce a page of noise. Left alone instead.
    private static let leastPaper: CGFloat = 0.15

    /// Above this a channel is already white, and a picture whose channels all
    /// are has nothing to correct.
    private static let alreadyWhite: CGFloat = 0.99

    /// The most any channel may be multiplied by.
    ///
    /// Without a ceiling, a photograph with one weak channel — tungsten light,
    /// which leaves almost no blue — would have that channel multiplied until
    /// its noise was as loud as the page.
    private static let mostGain: CGFloat = 3

    /// How far the contrast is pushed. A tenth is enough to separate grey ink
    /// from grey paper; much more starts eating the strokes of small type.
    private static let contrast: Float = 1.12

    /// Photographed paper carries a colour cast the white point does not
    /// wholly take out, and a page is not more readable for being slightly
    /// blue. Not zero: a scan of something printed in colour is still a scan of
    /// something printed in colour.
    private static let saturation: Float = 0.85

    /// The picture with the paper brought back to white and the ink brought off
    /// it.
    ///
    /// A white point of nil, or one too dark to be paper, leaves the balance
    /// alone — the contrast still goes on, since that much is safe on anything.
    ///
    /// The balance is a matrix rather than `CIWhitePointAdjust`, which maps
    /// white *to* the colour it is given and is therefore the wrong way round
    /// for this: what is wanted is the paper sent to white, which is a gain of
    /// one over each channel of it.
    static func cleaned(_ image: CIImage, whitePoint: CIColor?) -> CIImage {
        var out = image
        if let whitePoint, let gain = gain(for: whitePoint) {
            let balance = CIFilter.colorMatrix()
            balance.inputImage = out
            balance.rVector = CIVector(x: gain.x, y: 0, z: 0, w: 0)
            balance.gVector = CIVector(x: 0, y: gain.y, z: 0, w: 0)
            balance.bVector = CIVector(x: 0, y: 0, z: gain.z, w: 0)
            balance.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            balance.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            if let output = balance.outputImage { out = output }
        }

        let controls = CIFilter.colorControls()
        controls.inputImage = out
        controls.contrast = contrast
        controls.saturation = saturation
        controls.brightness = 0
        return controls.outputImage ?? out
    }

    /// What each channel has to be multiplied by to send the paper to white, or
    /// nothing where there is no paper to send.
    private static func gain(for white: CIColor) -> CIVector? {
        let channels = [white.red, white.green, white.blue]
        guard let brightest = channels.max(), brightest >= leastPaper else { return nil }
        guard channels.contains(where: { $0 < alreadyWhite }) else { return nil }

        let gains = channels.map { channel in
            channel > 0 ? min(1 / channel, mostGain) : mostGain
        }
        return CIVector(x: gains[0], y: gains[1], z: gains[2])
    }

    // MARK: - Both at once

    /// What the review sheet shows as "after": straightened if there was
    /// anything to straighten, and with the paper brought back to white.
    static func processed(_ image: CIImage, quad: Quad?, using context: CIContext) -> CIImage {
        let straight = deskewed(image, to: quad ?? .whole)
        // Sampled after the correction rather than before it, because the
        // correction is also a crop: the brightest thing in the photograph is
        // often the desk lamp, the window, or the desk, and none of those is on
        // the page once the page is all that is left.
        return cleaned(straight, whitePoint: whitePoint(of: straight, using: context))
    }

    // MARK: - Out again

    /// A page as the bytes that go into the PDF.
    ///
    /// JPEG because a photograph is what this is: `PDFImageWriter` copies a
    /// baseline JPEG into the file untouched, so a scan that arrives as one and
    /// leaves as one is stored exactly once, where a lossless form would be
    /// decoded to raw samples and land at ten times the size for a photograph
    /// that has already been through a lens.
    static func jpeg(_ image: CIImage, using context: CIContext, quality: Double = 0.8) -> Data? {
        let ready = atOrigin(image)
        guard measurable(ready.extent) else { return nil }
        return context.jpegRepresentation(
            of: ready,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        )
    }
}
