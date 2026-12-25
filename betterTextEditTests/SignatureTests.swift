import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// Signing a page: where a signature lands, and what a hand's path smooths
/// into.
///
/// Everything checkable about a signature is arithmetic. Whether a stroke was
/// captured at all is a mouse, whether it was written is a file in Application
/// Support, and whether the sheet offers it is a sheet — none of which exists
/// inside a test bundle that never launches the app. What does exist is the
/// part that decides: how big a signature is drawn on the page it was clicked
/// on, whether it kept its shape getting there, and whether the curve through
/// somebody's handwriting still goes where their hand went.
///
/// The last one matters more than it looks. A signature is smoothed on the way
/// in and never again — the stored picture is what the curve drew — so a
/// smoothing that pulls away from the points it was given is a signature that
/// is not quite the one that was signed, permanently and with nothing on screen
/// to say so.
@Suite("Signatures")
struct SignatureTests {
    // MARK: - Fixtures

    /// US Letter, which is what the corpus and every form in it is on.
    private static let paper = CGRect(x: 0, y: 0, width: 612, height: 792)

    /// Somewhere in the lower half of the page, where a signature line is.
    private static let click = CGPoint(x: 300, y: 200)

    /// The proportions of a name signed across a line: wide and short.
    private static let wide = CGSize(width: 600, height: 200)

    /// A page with a line of text and nothing else on it.
    private static func plain() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", """
            BT
            /F1 12 Tf
            72 700 Td
            (Signed:) Tj
            ET
            """),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A picture of one flat colour with an alpha channel, which is what a
    /// captured signature is: ink on nothing.
    private static func picture(_ width: Int, _ height: Int) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let out = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                  out, UTType.png.identifier as CFString, 1, nil
              )
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A hand that moved in a straight line, sampled evenly.
    private static func straight(_ count: Int) -> [CGPoint] {
        (0 ..< count).map { CGPoint(x: 10 + CGFloat($0) * 10, y: 40 + CGFloat($0) * 5) }
    }

    /// Every point a path names, control points included.
    private static func hull(of path: [PDFMarkWriter.Segment]) -> [CGPoint] {
        path.flatMap { segment -> [CGPoint] in
            switch segment {
            case let .move(point), let .line(point): [point]
            case let .curve(first, second, end): [first, second, end]
            case .close: []
            }
        }
    }

    /// The curve itself, walked rather than described: every cubic evaluated at
    /// enough places to catch it leaving anywhere it was said to stay.
    private static func walked(_ path: [PDFMarkWriter.Segment], steps: Int = 24) -> [CGPoint] {
        var points: [CGPoint] = []
        var pen = CGPoint.zero
        for segment in path {
            switch segment {
            case let .move(point):
                pen = point
                points.append(point)
            case let .line(point):
                points.append(point)
                pen = point
            case let .curve(first, second, end):
                for step in 0 ... steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let u = 1 - t
                    points.append(CGPoint(
                        x: u * u * u * pen.x + 3 * u * u * t * first.x
                            + 3 * u * t * t * second.x + t * t * t * end.x,
                        y: u * u * u * pen.y + 3 * u * u * t * first.y
                            + 3 * u * t * t * second.y + t * t * t * end.y
                    ))
                }
                pen = end
            case .close:
                break
            }
        }
        return points
    }

    /// How far a point is from the line through two others — zero for one on
    /// it, whichever way round the line runs.
    private static func offset(_ point: CGPoint, from start: CGPoint, to end: CGPoint) -> CGFloat {
        let run = CGPoint(x: end.x - start.x, y: end.y - start.y)
        let length = hypot(run.x, run.y)
        guard length > 0 else { return hypot(point.x - start.x, point.y - start.y) }
        let cross = run.x * (point.y - start.y) - run.y * (point.x - start.x)
        return abs(cross) / length
    }

    private static func close(_ one: CGFloat, _ other: CGFloat, within: CGFloat = 0.001) -> Bool {
        abs(one - other) <= within
    }

    /// Whether a rectangle holds a point, its own edges included — which
    /// `contains` does not, and which is exactly where a bound that is only
    /// just big enough sits.
    private static func holds(_ box: CGRect, _ point: CGPoint) -> Bool {
        point.x >= box.minX && point.x <= box.maxX && point.y >= box.minY && point.y <= box.maxY
    }

    // MARK: - Where a signature lands

    @Test("A signature is placed a quarter of the page wide")
    func placedAtAQuarterOfTheWidth() {
        let frame = PDFSignature.frame(for: Self.wide, at: Self.click, on: Self.paper)
        #expect(Self.close(frame.width, 612 * PDFSignature.widthFraction))
    }

    @Test("A signature keeps the shape it was captured at", arguments: [
        CGSize(width: 600, height: 200),
        CGSize(width: 1024, height: 128),
        CGSize(width: 300, height: 300),
        CGSize(width: 137, height: 61),
    ])
    func shapeIsKept(_ size: CGSize) {
        let frame = PDFSignature.frame(for: size, at: Self.click, on: Self.paper)
        // The one thing a signature cannot survive: a name pulled wider than it
        // was written is somebody else's handwriting.
        #expect(Self.close(frame.width / frame.height, size.width / size.height, within: 0.0001))
    }

    @Test("A signature taller than it is wide is held to the page's height too")
    func tallSignaturesAreHeldToTheHeight() {
        // Held only by the width, a signature three times as tall as it is wide
        // would be laid down two thirds of the page.
        let frame = PDFSignature.frame(
            for: CGSize(width: 100, height: 300), at: Self.click, on: Self.paper
        )
        #expect(Self.close(frame.height, 792 * PDFSignature.widthFraction))
        #expect(frame.width < 612 * PDFSignature.widthFraction)
    }

    @Test("A signature is centred on the click")
    func centredOnTheClick() {
        let frame = PDFSignature.frame(for: Self.wide, at: Self.click, on: Self.paper)
        #expect(Self.close(frame.midX, Self.click.x))
        #expect(Self.close(frame.midY, Self.click.y))
    }

    @Test("A signature is scaled up as readily as down")
    func drawnSmallStillArrivesFullSize() {
        // The canvas in the sheet is a couple of hundred points across, and a
        // signature kept at the size it was drawn would arrive on the page as a
        // thumbnail of itself.
        let frame = PDFSignature.frame(
            for: CGSize(width: 60, height: 20), at: Self.click, on: Self.paper
        )
        #expect(frame.width > 60)
        #expect(Self.close(frame.width, 612 * PDFSignature.widthFraction))
    }

    @Test("A signature aimed at the edge of the page is moved back onto it", arguments: [
        CGPoint(x: 0, y: 0),
        CGPoint(x: 612, y: 792),
        CGPoint(x: 4, y: 396),
        CGPoint(x: 608, y: 12),
    ])
    func heldOntoThePaper(_ point: CGPoint) {
        let frame = PDFSignature.frame(for: Self.wide, at: point, on: Self.paper)
        #expect(frame.minX >= Self.paper.minX)
        #expect(frame.minY >= Self.paper.minY)
        #expect(frame.maxX <= Self.paper.maxX)
        #expect(frame.maxY <= Self.paper.maxY)
        // Moved, not trimmed: half a signature is worse than the whole of one a
        // few points in.
        #expect(Self.close(frame.width, 612 * PDFSignature.widthFraction))
    }

    @Test("A page whose box does not start at the origin is measured from its own corner")
    func offsetCropBox() {
        // A cropped page states a box with a corner somewhere else, and a
        // signature held to the paper by numbers that assume the origin would
        // be held onto a different page.
        let box = CGRect(x: 72, y: 90, width: 468, height: 612)
        let frame = PDFSignature.frame(for: Self.wide, at: CGPoint(x: 80, y: 95), on: box)
        #expect(Self.close(frame.width, box.width * PDFSignature.widthFraction))
        #expect(frame.minX >= box.minX)
        #expect(frame.minY >= box.minY)
        #expect(box.contains(frame))
    }

    @Test("A signature of no size is not placed at an impossible one")
    func degenerateShapes() {
        for size in [CGSize.zero, CGSize(width: 100, height: 0), CGSize(width: 0, height: 100)] {
            let frame = PDFSignature.frame(for: size, at: Self.click, on: Self.paper)
            #expect(!frame.isNull)
            #expect(!frame.isInfinite)
            #expect(frame.width >= 0)
            #expect(frame.height >= 0)
        }
    }

    // MARK: - The path a hand took

    @Test("The curve passes through every point the hand made")
    func curvePassesThroughThePoints() {
        let points = [
            CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 60), CGPoint(x: 50, y: 20),
            CGPoint(x: 80, y: 70), CGPoint(x: 120, y: 15),
        ]
        let path = PDFSignature.path(through: points)

        // A move to the first point, then one curve per gap, each ending on the
        // point it was drawn to. Interpolating rather than approximating is the
        // whole difference: a curve that merely aims at these points is a
        // different signature.
        #expect(path.count == points.count)
        guard case let .move(start) = path[0] else {
            Issue.record("a stroke has to start with a move")
            return
        }
        #expect(start == points[0])

        for (index, segment) in path.dropFirst().enumerated() {
            guard case let .curve(_, _, end) = segment else {
                Issue.record("a stroke of five points is drawn with curves")
                return
            }
            #expect(end == points[index + 1])
        }
    }

    @Test("A straight run of points stays straight")
    func straightStaysStraight() {
        // Smoothing that bows a straight line is smoothing that has invented
        // something. The underline in a signature is the one part of it that is
        // supposed to be a line.
        let points = Self.straight(6)
        let path = PDFSignature.path(through: points)
        for point in Self.walked(path) {
            #expect(Self.offset(point, from: points[0], to: points[points.count - 1]) < 0.001)
        }
    }

    @Test("A press that never travelled is a dot, and two points are a line")
    func shortStrokes() {
        let point = CGPoint(x: 20, y: 20)
        #expect(PDFSignature.path(through: []).isEmpty)
        // A stroke of no length under a round cap draws the dot the pen left;
        // nothing at all would drop the full stop off an initial.
        #expect(PDFSignature.path(through: [point]) == [.move(point), .line(point)])

        let other = CGPoint(x: 40, y: 30)
        #expect(PDFSignature.path(through: [point, other]) == [.move(point), .line(other)])
    }

    @Test("The curve starts and stops where the pen did")
    func endsAreNotOvershot() {
        let points = Self.straight(5).map { CGPoint(x: $0.x, y: $0.y * 1.4) }
        let walked = Self.walked(PDFSignature.path(through: points))
        #expect(walked.first == points.first)
        #expect(walked.last == points.last)
    }

    // MARK: - Thinning

    @Test("Positions too close together to be handwriting are dropped")
    func thinningDropsTheNoise() {
        // What a trackpad reports while a hand hesitates: a heap of positions a
        // fraction of a point apart, whose direction is noise. Smoothed through,
        // they come back as a tremor in the signature.
        let jitter = (0 ..< 40).map { CGPoint(x: 50 + CGFloat($0) * 0.1, y: 50) }
        let thinned = PDFSignature.thinned(jitter, by: 2)
        #expect(thinned.count < jitter.count)

        for (one, other) in zip(thinned, thinned.dropFirst()).dropLast() {
            #expect(hypot(other.x - one.x, other.y - one.y) >= 2)
        }
    }

    @Test("Thinning keeps where the pen lifted")
    func thinningKeepsTheEnds() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 0), CGPoint(x: 20.5, y: 0)]
        let thinned = PDFSignature.thinned(points, by: 2)
        #expect(thinned.first == points.first)
        // The last position is where the stroke ends, however short the step to
        // it — a stroke that stops before it does ends in the wrong place.
        #expect(thinned.last == points.last)
    }

    @Test("Thinning nothing gives nothing, and one point survives")
    func thinningDegenerateStrokes() {
        #expect(PDFSignature.thinned([]).isEmpty)
        #expect(PDFSignature.thinned([CGPoint(x: 3, y: 4)]) == [CGPoint(x: 3, y: 4)])
    }

    @Test("A stroke that travels is kept in order")
    func thinningKeepsTheOrder() {
        let points = Self.straight(12)
        let thinned = PDFSignature.thinned(points, by: 2)
        #expect(thinned == points, "nothing in a stroke that travels ten points a step is noise")
    }

    // MARK: - What the ink covers

    @Test("The ink's bounds hold the whole curve, pen included")
    func boundsHoldTheCurve() {
        // A sharp turn is where this can fail: a Catmull-Rom control sits
        // outside the run of points it was built from, so the curve reaches
        // slightly past the corner — and a box drawn round the points alone
        // clips the tail of a signature's last letter.
        let stroke = [
            CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 90), CGPoint(x: 64, y: 22),
            CGPoint(x: 110, y: 80),
        ]
        let box = PDFSignature.bounds(of: [stroke], pen: 4)
        #expect(!box.isNull)

        for point in Self.walked(PDFSignature.path(through: stroke)) {
            #expect(Self.holds(box, point))
        }
        // And the pen's own width around every one of them: a stroke is drawn
        // with half the nib either side of the path, and a box that stops at
        // the path stores a signature shaved down both edges.
        for point in stroke {
            #expect(Self.holds(box, CGPoint(x: point.x - 2, y: point.y - 2)))
            #expect(Self.holds(box, CGPoint(x: point.x + 2, y: point.y + 2)))
        }
    }

    @Test("Several strokes are bounded together")
    func boundsCoverEveryStroke() {
        let left = [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)]
        let right = [CGPoint(x: 100, y: 60), CGPoint(x: 140, y: 20)]
        let box = PDFSignature.bounds(of: [left, right], pen: 2)
        // A crossed t and a dotted i are strokes of their own, and a box around
        // only the first is a signature stored with its second half cut off.
        #expect(box.minX <= 9)
        #expect(box.maxX >= 141)
        #expect(box.minY <= 9)
        #expect(box.maxY >= 61)
    }

    @Test("Nothing drawn has no bounds at all")
    func boundsOfNothing() {
        // Null rather than zero: a rectangle at the origin would be saved as a
        // signature of one transparent pixel.
        #expect(PDFSignature.bounds(of: []).isNull)
        #expect(PDFSignature.bounds(of: [[]]).isNull)
    }

    // MARK: - The face a name is typed in

    @Test("The first script face that is installed is the one used")
    func theFirstInstalledHand() {
        #expect(PDFSignature.hand { _ in true } == .named(PDFSignature.hands[0]))
        #expect(
            PDFSignature.hand { $0 != PDFSignature.hands[0] } == .named(PDFSignature.hands[1])
        )
        #expect(PDFSignature.hand { $0 == PDFSignature.hands[2] } == .named(PDFSignature.hands[2]))
    }

    @Test("A Mac with no script face falls back rather than asking for one anyway")
    func noHandInstalled() {
        // Asking for a face that isn't there does not fail — it gets the
        // system's substitute, which is a name set in Helvetica claiming to be
        // handwriting.
        #expect(PDFSignature.hand { _ in false } == .italicSerif)
    }

    @Test("Only faces on the list are ever asked for")
    func onlyKnownHands() {
        var asked: [String] = []
        _ = PDFSignature.hand { family in
            asked.append(family)
            return false
        }
        #expect(asked == PDFSignature.hands)
    }

    // MARK: - Lifting a photograph off its paper

    @Test("Ink stays and paper goes")
    func inkStaysPaperGoes() {
        #expect(Self.close(PDFSignature.opacity(ofLightness: 0), 1))
        #expect(Self.close(PDFSignature.opacity(ofLightness: 1), 0))
        #expect(Self.close(PDFSignature.opacity(ofLightness: PDFSignature.paperLightness), 0))
        // Anything brighter than paper is more paper — an overexposed corner of
        // a photograph, not a stroke.
        #expect(Self.close(PDFSignature.opacity(ofLightness: 2), 0))
    }

    @Test("The edge of a stroke comes out as an edge rather than a staircase")
    func theRampIsARamp() {
        let paper = PDFSignature.paperLightness
        #expect(Self.close(PDFSignature.opacity(ofLightness: paper / 2, paper: paper), 0.5))

        var previous: CGFloat = 2
        for step in 0 ... 20 {
            let opacity = PDFSignature.opacity(ofLightness: CGFloat(step) / 20)
            #expect(opacity <= previous, "a lighter sample cannot be more opaque than a darker one")
            #expect(opacity >= 0 && opacity <= 1)
            previous = opacity
        }
    }

    @Test("A signature already cut out is not cut out twice")
    func nothingIsTakenFromTransparency() {
        // The samples of a transparent PNG's ink are black whatever is around
        // them, and black is what stays.
        #expect(Self.close(PDFSignature.opacity(ofLightness: 0.05), 1 - 0.05 / PDFSignature.paperLightness))
    }

    // MARK: - On the page

    @Test("A placed signature covers the rectangle it was shown in and nothing else")
    func landsWhereItWasShown() throws {
        let original = Self.plain()
        let image = try #require(Self.picture(300, 100))
        let frame = PDFSignature.frame(
            for: CGSize(width: 300, height: 100), at: Self.click, on: Self.paper
        )

        let page = try #require(PageUnderTest(data: original, page: 0))
        let updated = try PDFImageWriter.add(image, at: frame, toPage: page.page, in: page.file)

        // The original bytes are still the file's prefix, so taking a signature
        // back is taking back one revision.
        #expect(updated.prefix(original.count) == original)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let rendered = try #require(RenderedPage(data: updated, page: 0))
        #expect(rendered.ink(in: frame.insetBy(dx: 2, dy: 2)) > 0)

        // And nowhere else: the arithmetic that says a signature is a quarter
        // of the page wide is only worth anything if the ink agrees.
        let above = CGRect(x: frame.minX, y: frame.maxY + 4, width: frame.width, height: 40)
        let beside = CGRect(x: frame.maxX + 4, y: frame.minY, width: 40, height: frame.height)
        #expect(rendered.ink(in: above) == 0)
        #expect(rendered.ink(in: beside) == 0)
    }

    @Test("A signature clicked at the corner of the page is still whole on it")
    func placedAtTheCornerIsWhole() throws {
        let original = Self.plain()
        let image = try #require(Self.picture(300, 100))
        let frame = PDFSignature.frame(
            for: CGSize(width: 300, height: 100), at: CGPoint(x: 606, y: 6), on: Self.paper
        )

        let page = try #require(PageUnderTest(data: original, page: 0))
        let updated = try PDFImageWriter.add(image, at: frame, toPage: page.page, in: page.file)
        let rendered = try #require(RenderedPage(data: updated, page: 0))

        // Every corner of what was placed has ink in it, which is the whole of
        // "none of it went off the paper".
        for corner in [
            CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
            CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY),
        ] {
            let probe = CGRect(x: corner.x - 3, y: corner.y - 3, width: 6, height: 6)
            #expect(rendered.ink(in: probe.intersection(Self.paper)) > 0)
        }
    }
}
