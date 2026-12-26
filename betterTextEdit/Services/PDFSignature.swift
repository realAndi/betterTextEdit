import CoreGraphics
import Foundation

/// A signature put on a page: written by hand, typed in a script face, or a
/// picture of one off disk.
///
/// A picture of a name, and only that. A PDF can also carry a *digital*
/// signature — a hash of the file's bytes under a certificate, which a reader
/// checks and which breaks the moment a byte moves — and that is a different
/// thing with a different promise. What is here says what a pen on paper says:
/// somebody signed it. So it goes into the file the way any other picture does,
/// through `PDFImageWriter`, which is why nothing in this file writes anything.
///
/// What is here instead is the arithmetic: where a signature lands, what shape
/// the ink turned out to be, what a run of pointer positions smooths into, and
/// which face a typed one is set in. None of it is pixels, files, or a mouse,
/// which is exactly what makes it checkable — the parts that are those things
/// are `SignatureStore` and the sheet, and neither has a decision left in it.
enum PDFSignature {
    // MARK: - Where one goes

    /// How much of the page a signature takes when it is placed.
    ///
    /// A quarter of the width, which is about what a name comes to on a form's
    /// signature line — wide enough to read as a signature rather than as
    /// initials, narrow enough that two of them fit on a line that asks for
    /// two.
    static let widthFraction: CGFloat = 0.25

    /// Where a signature of a given shape lands for a click at `point`.
    ///
    /// Centred on the click, which is the rule every mark placed in this mode
    /// follows: the point aimed at is the middle of what appears. A signature
    /// is the one thing here big enough for that rule to need help, which is
    /// why the page draws the box it would land in before the click rather than
    /// after it.
    ///
    /// Scaled up as readily as down, unlike a picture added to a page: a
    /// signature drawn on a canvas of a few dozen points has no size worth
    /// keeping, and the size that means something is the one it is signed at.
    /// The shape is kept whichever way it is scaled — a signature stretched to
    /// fill a box is somebody else's handwriting.
    static func frame(for size: CGSize, at point: CGPoint, on box: CGRect) -> CGRect {
        let paper = box.standardized
        guard size.width > 0, size.height > 0, paper.width > 0, paper.height > 0 else { return paper }

        // Held to the same fraction of the height as of the width, so a tall
        // narrow signature is not laid down the whole page to make its width a
        // quarter of one.
        let scale = min(
            paper.width * widthFraction / size.width,
            paper.height * widthFraction / size.height
        )
        let width = size.width * scale
        let height = size.height * scale
        return held(
            CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height),
            inside: paper
        )
    }

    /// Slides a rectangle back onto the paper it hangs off.
    ///
    /// Moved rather than trimmed: a signature clicked at the very edge of the
    /// page is a signature aimed a few points short, and half of one is worse
    /// than the whole of one a few points in. It always fits, since nothing
    /// here is placed larger than a quarter of the page.
    private static func held(_ rect: CGRect, inside paper: CGRect) -> CGRect {
        var box = rect
        box.origin.x = max(min(box.minX, paper.maxX - box.width), paper.minX)
        box.origin.y = max(min(box.minY, paper.maxY - box.height), paper.minY)
        return box
    }

    // MARK: - What was drawn

    /// The pen a drawn signature is made with, in the points of the canvas it
    /// is drawn on.
    static let pen: CGFloat = 2

    /// How far the pointer has to travel before a stroke takes another point.
    ///
    /// A trackpad reports a position every few milliseconds, so a hand that
    /// pauses mid-letter leaves a heap of positions a fraction of a point
    /// apart whose direction is noise rather than handwriting. Smoothing
    /// through those reproduces the noise faithfully. Dropping them first is
    /// what makes the curve a curve.
    static let step: CGFloat = 2

    /// A stroke's points with the ones too close together to mean anything
    /// dropped.
    ///
    /// Every point but the last is at least `step` from the one before it. The
    /// last is kept whatever it is: it is where the pen left the paper, and a
    /// stroke that stops short of that is a stroke that ends in the wrong
    /// place.
    static func thinned(_ points: [CGPoint], by step: CGFloat = step) -> [CGPoint] {
        guard let first = points.first else { return [] }

        var kept = [first]
        for point in points.dropFirst() where distance(point, kept[kept.count - 1]) >= step {
            kept.append(point)
        }
        if let last = points.last, last != kept[kept.count - 1] { kept.append(last) }
        return kept
    }

    /// The path a stroke's points describe, as the curves the pen would have
    /// made.
    ///
    /// Catmull-Rom, written out as the cubics that a content stream and a
    /// `CGPath` both already speak. The curve passes *through* every point
    /// rather than being pulled towards it, which is the difference between
    /// smoothing a signature and redrawing it — a hand that made a sharp turn
    /// gets a sharp turn back. The tangent at a point is a sixth of the way
    /// between its neighbours, which is the lightest smoothing that is still
    /// smoothing.
    ///
    /// The two ends stand in as their own neighbours, so the curve starts and
    /// stops where the pen did instead of overshooting past it.
    static func path(through points: [CGPoint]) -> [PDFMarkWriter.Segment] {
        switch points.count {
        case 0:
            return []
        case 1:
            // A press that never travelled. A stroke of no length under a round
            // cap is the dot the pen would have left; nothing at all is a
            // deliberate press that drew nothing.
            return [.move(points[0]), .line(points[0])]
        case 2:
            return [.move(points[0]), .line(points[1])]
        default:
            break
        }

        var path: [PDFMarkWriter.Segment] = [.move(points[0])]
        for index in 0 ..< points.count - 1 {
            let before = points[max(index - 1, 0)]
            let start = points[index]
            let end = points[index + 1]
            let after = points[min(index + 2, points.count - 1)]
            path.append(.curve(
                CGPoint(x: start.x + (end.x - before.x) / 6, y: start.y + (end.y - before.y) / 6),
                CGPoint(x: end.x - (after.x - start.x) / 6, y: end.y - (after.y - start.y) / 6),
                end
            ))
        }
        return path
    }

    /// The smallest rectangle the ink is inside: every stroke, opened out by
    /// half the pen either side.
    ///
    /// Measured over the path's own points, control points included, rather
    /// than over the points the hand made. A Bézier stays inside the hull of
    /// its controls but a Catmull-Rom control sits a sixth of a gap outside the
    /// run of points it was built from, so a curve through a sharp turn reaches
    /// slightly past the turn — and a box drawn round the points alone would
    /// clip it.
    ///
    /// Nothing drawn gives `null`, which is what a union of nothing is.
    static func bounds(of strokes: [[CGPoint]], pen: CGFloat = pen) -> CGRect {
        var box = CGRect.null
        for stroke in strokes {
            for point in hull(of: path(through: stroke)) {
                box = box.union(CGRect(origin: point, size: .zero))
            }
        }
        return box.isNull ? .null : box.insetBy(dx: -pen / 2, dy: -pen / 2)
    }

    /// Every point a path names, which between them bound it.
    private static func hull(of path: [PDFMarkWriter.Segment]) -> [CGPoint] {
        path.flatMap { segment -> [CGPoint] in
            switch segment {
            case let .move(point), let .line(point): [point]
            case let .curve(first, second, end): [first, second, end]
            case .close: []
            }
        }
    }

    private static func distance(_ one: CGPoint, _ other: CGPoint) -> CGFloat {
        hypot(one.x - other.x, one.y - other.y)
    }

    // MARK: - Typing one

    /// The faces macOS ships that a name can be set in and still look signed,
    /// best first.
    ///
    /// Probed rather than assumed, every time. Any of these can be disabled in
    /// Font Book or removed from a managed Mac, and asking for a face that
    /// isn't installed does not fail — it gets the system's substitute, which
    /// is a name set in Helvetica claiming to be somebody's handwriting.
    static let hands = ["Snell Roundhand", "Savoye LET", "Apple Chancery"]

    /// What a typed signature is set in.
    enum Hand: Equatable {
        /// An installed face, by the family name it is installed under.
        case named(String)
        /// Nothing cursive is on this Mac. An italic serif is not handwriting
        /// and does not pretend to be, which is the point: it is a name written
        /// in a hand the machine actually has.
        case italicSerif
    }

    /// The first of `hands` that is installed, or the fallback.
    ///
    /// Asked as a question about a name rather than answered from AppKit here,
    /// so that what happens on a Mac with none of them can be checked on one
    /// that has all three.
    static func hand(installed: (String) -> Bool) -> Hand {
        hands.first(where: installed).map(Hand.named) ?? .italicSerif
    }

    // MARK: - Lifting one off its paper

    /// The lightness at which a sample is taken to be paper and nothing else.
    ///
    /// Below what a photograph of white paper comes out at, even in a bad
    /// light, and well above the grey of a stroke's soft edge.
    static let paperLightness: CGFloat = 0.72

    /// How opaque a sample of a given lightness is once the paper it was
    /// photographed on has been taken away.
    ///
    /// A picture of a signature is nearly always ink on white, and white is not
    /// nothing: dropped on a page it covers whatever it lands on, which for a
    /// signature at the foot of a form is the line it was meant to sit on. Ink
    /// has no marker in the file saying it is ink, so lightness stands in —
    /// black stays, paper goes.
    ///
    /// A ramp rather than a threshold. Every stroke is anti-aliased at its
    /// edges, and cutting at a value turns those greys into a staircase; taking
    /// them out at the alpha they already imply keeps the edge the pen left.
    static func opacity(ofLightness lightness: CGFloat, paper: CGFloat = paperLightness) -> CGFloat {
        guard paper > 0 else { return lightness > 0 ? 0 : 1 }
        return min(max(1 - lightness / paper, 0), 1)
    }
}
