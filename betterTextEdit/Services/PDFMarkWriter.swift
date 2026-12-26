import CoreGraphics
import Foundation

/// The marks a form gets filled in with: a tick, a cross, a dot, a rule to
/// sign above, a ring around a choice.
///
/// The forms this is for have no fields in them. A PDF that was designed to be
/// filled in carries an AcroForm — named boxes with values, which a reader
/// fills and a server reads back — and almost none of the forms anybody is
/// actually handed do. A scan of a printed sheet is a picture; a form exported
/// from a word processor is lines and labels drawn on paper. Neither has
/// anywhere to put an answer, so an answer has to be *drawn* on them.
///
/// Which is why these are content and not annotations. An annotation is a note
/// about the page, kept beside it, and everything that flattens, prints,
/// stamps, or re-exports a PDF is entitled to drop one — a filled-in form that
/// arrives at the other end blank is worse than one that was never filled in,
/// because nobody checks. A mark written into the page's own content stream is
/// part of what the page draws, and survives whatever the page survives.
///
/// The geometry is separated from the writing on purpose. A mark is a few
/// points in a rectangle, and where those points are is the whole of whether a
/// tick looks like a tick — so `path(for:in:)` answers that on its own, in
/// coordinates anything can check, rather than only as bytes in a stream.
enum PDFMarkWriter {
    /// The five marks. Between them they answer every question a printed form
    /// asks: yes, no, this one, sign here, and this is the one I mean.
    enum Mark: String, CaseIterable, Identifiable, Sendable {
        case check
        case cross
        case dot
        case line
        case circle

        var id: String { rawValue }

        /// A dot is the one mark with an inside rather than an outline, and a
        /// filled path needs no room left around it for a pen.
        var isFilled: Bool { self == .dot }

        /// How heavy the pen is, as a fraction of the smaller side of the box
        /// the mark is drawn in — so a mark placed larger is drawn with a
        /// thicker line rather than the same hairline stretched.
        ///
        /// A tick and a cross are made by a hand pressing; a ring around a word
        /// and a rule to sign on are made by one travelling, and are lighter
        /// for it.
        var weight: CGFloat {
            switch self {
            case .check, .cross: 0.12
            case .line: 0.08
            case .circle: 0.06
            case .dot: 0
            }
        }

        /// The shape of the box it is placed in, in ems. A tick, a cross and a
        /// dot are the size of a checkbox, which is the size of the type beside
        /// it; a ring has to go around a word; a rule to sign on is as long as
        /// a signature.
        var proportions: CGSize {
            switch self {
            case .check, .cross, .dot: CGSize(width: 1, height: 1)
            case .line: CGSize(width: 6, height: 1)
            case .circle: CGSize(width: 2, height: 2)
            }
        }
    }

    /// The three sizes a mark can be placed at, for the box that is bigger than
    /// the type beside it and the one that is smaller.
    enum Size: String, CaseIterable, Identifiable, Sendable {
        case small
        case medium
        case large

        var id: String { rawValue }

        var factor: CGFloat {
            switch self {
            case .small: 0.75
            case .medium: 1
            case .large: 1.5
            }
        }
    }

    /// One step of a mark's outline, in the operators a content stream spells
    /// it with: `m`, `l`, `c` and `h`.
    ///
    /// A path rather than a list of points, because two of the five marks are
    /// not polylines: a ring is four curves, and a cross is two strokes that do
    /// not join. A list of points could describe neither.
    enum Segment: Equatable {
        case move(CGPoint)
        case line(CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
        case close
    }

    /// What a mark is drawn in until somebody says otherwise.
    ///
    /// Not black. Ink on paper never is, and a mark in pure black reads as part
    /// of the form rather than as something added to it — which for a filled-in
    /// form is exactly the wrong way round.
    static let ink = PDFColor.gray(0.13)

    /// The size a mark is placed at on a page with no text to take one from,
    /// which is most of them: a scan has no text at all, and the marks are
    /// mostly for scans.
    static let defaultEm: CGFloat = 12

    /// There is no exact cubic for a circle; this is the constant that makes
    /// the error invisible.
    private static let kappa: CGFloat = 0.5523

    // MARK: - Where a mark goes

    /// The box a mark placed by a click occupies, in page coordinates.
    ///
    /// Centred on the click for every mark, the rule the click has to mean the
    /// same thing each time: the point aimed at is the middle of what appears.
    /// A rule to sign above is centred too, so it is the middle of the line
    /// rather than its left end that lands under the pointer.
    ///
    /// `em` is the size the page's own text is set at, so a tick sits in a
    /// form's boxes at the size the form was printed at.
    static func frame(for mark: Mark, at point: CGPoint, em: CGFloat, size: Size) -> CGRect {
        let scale = max(em, 1) * size.factor
        let width = mark.proportions.width * scale
        let height = mark.proportions.height * scale
        return CGRect(
            x: point.x - width / 2, y: point.y - height / 2, width: width, height: height
        )
    }

    // MARK: - What a mark is

    /// The outline of a mark drawn in a rectangle of page space.
    ///
    /// Every point it names is inside `rect`, stroke included: a stroked path
    /// is drawn with half the pen's width either side of it, so the path is
    /// laid out in a rectangle already shrunk by that much and the ink lands
    /// where the mark was asked for rather than half a line outside it. A
    /// filled mark has nothing outside its own outline and uses the rectangle
    /// as given.
    static func path(for mark: Mark, in rect: CGRect) -> [Segment] {
        let box = drawn(mark, in: rect.standardized)

        switch mark {
        case .check:
            // The short arm down to the turn, then the long one up past it.
            // The corner it starts from and the one it ends over are left
            // empty, which is what makes a tick read as a tick rather than as a
            // narrow V.
            return [
                .move(at(box, 0.06, 0.5)),
                .line(at(box, 0.38, 0.1)),
                .line(at(box, 0.94, 0.86)),
            ]

        case .cross:
            return [
                .move(CGPoint(x: box.minX, y: box.minY)),
                .line(CGPoint(x: box.maxX, y: box.maxY)),
                .move(CGPoint(x: box.minX, y: box.maxY)),
                .line(CGPoint(x: box.maxX, y: box.minY)),
            ]

        case .dot, .circle:
            return ring(in: box)

        case .line:
            return [
                .move(CGPoint(x: box.minX, y: box.midY)),
                .line(CGPoint(x: box.maxX, y: box.midY)),
            ]
        }
    }

    /// How thick the pen is for a mark drawn in a rectangle.
    ///
    /// Measured against the shorter side, which is what keeps a rule to sign on
    /// from being drawn six times heavier than a tick of the same height — and
    /// what stops the room left for the pen from being wider than the box it is
    /// left in.
    static func width(of mark: Mark, in rect: CGRect) -> CGFloat {
        let box = rect.standardized
        return max(0.4, min(box.width, box.height) * mark.weight)
    }

    /// The rectangle the outline is actually laid out in.
    private static func drawn(_ mark: Mark, in box: CGRect) -> CGRect {
        mark.isFilled ? box : inset(box, by: width(of: mark, in: box) / 2)
    }

    /// A point stated as fractions of a box, y up as the page counts it.
    private static func at(_ box: CGRect, _ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: box.minX + box.width * x, y: box.minY + box.height * y)
    }

    /// An ellipse as four Bézier arcs, closed, starting and ending at the right
    /// of it. Closed rather than merely returned to the start: a stroked ring
    /// left open joins its two ends with a cap instead of a join, and the seam
    /// shows.
    private static func ring(in box: CGRect) -> [Segment] {
        let x = box.midX, y = box.midY
        let rx = box.width / 2, ry = box.height / 2
        let cx = rx * kappa, cy = ry * kappa

        return [
            .move(CGPoint(x: x + rx, y: y)),
            .curve(
                CGPoint(x: x + rx, y: y + cy), CGPoint(x: x + cx, y: y + ry),
                CGPoint(x: x, y: y + ry)
            ),
            .curve(
                CGPoint(x: x - cx, y: y + ry), CGPoint(x: x - rx, y: y + cy),
                CGPoint(x: x - rx, y: y)
            ),
            .curve(
                CGPoint(x: x - rx, y: y - cy), CGPoint(x: x - cx, y: y - ry),
                CGPoint(x: x, y: y - ry)
            ),
            .curve(
                CGPoint(x: x + cx, y: y - ry), CGPoint(x: x + rx, y: y - cy),
                CGPoint(x: x + rx, y: y)
            ),
            .close,
        ]
    }

    /// Shrinks a box without ever turning it inside out, which `insetBy` will
    /// happily do to a box narrower than twice the inset.
    private static func inset(_ box: CGRect, by amount: CGFloat) -> CGRect {
        let shrunk = box.insetBy(dx: min(amount, box.width / 3), dy: min(amount, box.height / 3))
        return shrunk.isEmpty ? box : shrunk
    }

    // MARK: - Writing one

    /// The operators that draw a mark into a rectangle of page space.
    ///
    /// Wrapped in its own `q`/`Q`, so the pen, the colour and the caps it sets
    /// are spent on this mark and the page goes back to the state it was in.
    /// Round caps and joins, because a mark made by a hand has no square
    /// corners — and because a stroke of no length is drawn as a dot rather
    /// than as nothing, which is what a tick placed in a box of a few points
    /// comes down to.
    static func operators(_ mark: Mark, in rect: CGRect, color: PDFColor = ink) -> Data {
        let box = rect.standardized
        var body = "q\n"
        body += mark.isFilled ? filling(color) : stroking(color, width: width(of: mark, in: box))
        for segment in path(for: mark, in: box) { body += operators(segment) }
        body += mark.isFilled ? "f\n" : "S\n"
        return Data((body + "Q\n").utf8)
    }

    /// Puts a mark on a page and hands back the whole file.
    ///
    /// One stream per mark, appended after everything the page already draws —
    /// so a tick goes on top of the box it is ticking rather than under it, and
    /// taking one back is taking back one revision.
    static func add(
        _ mark: Mark,
        in rect: CGRect,
        color: PDFColor = ink,
        toPage page: PDFValue,
        in file: PDFFile
    ) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        try PDFContentAppender.append(
            operators(mark, in: rect, color: color), toPage: page, in: file, into: &writer
        )
        return try writer.build()
    }

    // MARK: - Operators

    private static func operators(_ segment: Segment) -> String {
        switch segment {
        case let .move(point):
            "\(number(point.x)) \(number(point.y)) m\n"
        case let .line(point):
            "\(number(point.x)) \(number(point.y)) l\n"
        case let .curve(first, second, end):
            "\(number(first.x)) \(number(first.y)) \(number(second.x)) \(number(second.y)) "
                + "\(number(end.x)) \(number(end.y)) c\n"
        case .close:
            "h\n"
        }
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }

    private static func filling(_ color: PDFColor) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) rg\n"
    }

    private static func stroking(_ color: PDFColor, width: CGFloat) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) RG\n"
            + "\(number(width)) w\n1 J\n1 j\n"
    }
}
