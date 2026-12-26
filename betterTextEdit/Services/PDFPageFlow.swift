import CoreGraphics
import Foundation

/// Making room under a paragraph that has gained a line, and closing the gap
/// under one that has lost one.
///
/// A PDF has no flow. Every line is where it was put, and a paragraph that
/// grows is written over whatever comes next. On a page set as one column of
/// text that is never what anyone wants: what comes next should go down by a
/// line, and the page has room for it at the bottom.
///
/// Worked out only where it is plain what belongs to the column and what
/// doesn't, and left alone everywhere else. A form, a table or a picture half
/// moved is a worse page than one with two lines on top of each other, which
/// at least looks like what it is.
struct PDFPageFlow {
    /// How far down everything goes, in points. Negative is up.
    var drop: CGFloat
    var blocks: [PDFTextBlock]
    /// Which of the page's marks go too, by their place in the list.
    var marks: Set<Int>
    /// The pictures and drawings among them, the same way.
    var graphics: Set<Int>
    /// And the windows some of it is seen through.
    var clips: Set<Int>
    /// The part of the page that moves, where it is now.
    var band: CGRect

    /// How much white, in lines, ends a column. A footer sits below more than
    /// this and stays at the foot of the page.
    private static let gap: CGFloat = 2.6
    /// As near the paper's edge as anything is pushed that wasn't already.
    private static let margin: CGFloat = 14

    /// What has to move for a paragraph as it is now laid out, or nil where
    /// nothing does or nothing safely can.
    init?(
        for setter: PDFParagraphSetter,
        among blocks: [PDFTextBlock],
        in model: PDFPageText,
        fixed: [CGRect] = []
    ) {
        let block = setter.block
        // Only one that stayed put. A paragraph somebody has dragged is where
        // they want it, and what is under it is what they put it over.
        guard abs(block.anchor.angle) < 0.02, abs(setter.frame.origin.y - block.frame.origin.y) < 0.01,
              let last = setter.lines.last, let before = block.lines.last
        else { return nil }
        let baseline = before.runs.map(\.origin.y).min() ?? before.origin.y
        let wasAt = setter.lastBaselineOnPage, isAt = CGPoint(x: last.x, y: last.y).applying(block.textToPage).y
        let drop = wasAt - isAt
        guard abs(drop) > 0.5 else { return nil }

        let leading = max(block.frame.leading, block.renderedSize)
        var left = min(block.penLeft, setter.frame.origin.x)
        var right = max(block.penRight, setter.frame.origin.x + min(setter.frame.width, 10_000))
        var foot = baseline
        var moving: [PDFTextBlock] = []

        // Down the page, a paragraph at a time, as long as each is under the
        // last. Whatever overlaps the column across the page is in it, and
        // widens it: under a narrow title there is a wide paragraph, and beside
        // the next title there is a date.
        let below = blocks.filter { $0.id != block.id && Self.top($0) < baseline - block.renderedSize * 0.2 }
            .sorted { Self.top($0) > Self.top($1) }
        for next in below {
            let crosses = next.penRight > left && next.penLeft < right
            guard crosses else { continue }
            guard abs(next.anchor.angle) < 0.02 else { return nil }
            if foot - Self.top(next) > leading * Self.gap { break }
            moving.append(next)
            left = min(left, next.penLeft)
            right = max(right, next.penRight)
            foot = min(foot, Self.bottom(next))
        }
        guard !moving.isEmpty else { return nil }

        let moved = Set(moving.map(\.id))
        let head = moving.map { Self.top($0) + $0.renderedSize }.max() ?? baseline
        var band = CGRect(
            x: left - 2, y: foot - leading * 0.35, width: right - left + 4,
            // Down from the tails of the paragraph's last line, so that a rule
            // between it and what is next goes with what is next.
            height: max(0, min(max(head, baseline - block.renderedSize * 0.3), baseline - block.renderedSize * 0.12)
                - foot + leading * 0.35)
        )

        // Something level with what is moving that isn't going with it. In a
        // second column of prose that is as it should be. In a row of a table
        // it is the rest of the row.
        for other in blocks where !moved.contains(other.id) && other.id != block.id {
            let isLevel = other.lines.contains { line in
                moving.contains { $0.lines.contains { abs($0.origin.y - line.origin.y) < 1 } }
            }
            if isLevel, other.lines.count == 1 { return nil }
        }
        // Text that isn't in any paragraph: there is no saying what it is to
        // the words beside it.
        let known = Set((blocks.flatMap(\.allRuns)).map(\.id))
        for run in model.runs where run.isVisible && !known.contains(run.id) && !run.text.allSatisfy(\.isWhitespace) {
            if run.bounds.intersects(band) { return nil }
        }
        let reach = band.union(band.offsetBy(dx: 0, dy: -drop))
        // Plenty of writers paint the whole sheet white before anything else.
        func isPaper(_ box: CGRect) -> Bool {
            let shared = box.intersection(model.cropBox)
            return shared.width > model.cropBox.width * 0.95 && shared.height > model.cropBox.height * 0.95
        }
        for area in fixed where area.intersects(reach) { return nil }
        // A picture or a drawing goes along whole. One that is only partly in
        // the way is a frame, a table's upright, or something beside the text.
        var graphics = Set<Int>()
        for (index, graphic) in model.graphics.enumerated() {
            let bounds = graphic.bounds.insetBy(dx: -0.01, dy: -0.01)
            // A mark the size of a letter hangs out to the left of its text,
            // where a bullet does.
            let isSmall = bounds.width < leading * 1.5 && bounds.height < leading * 1.5
            guard bounds.intersects(isSmall ? reach.insetBy(dx: -leading * 2, dy: 0) : reach),
                  !graphic.bounds.contains(reach), !isPaper(graphic.bounds)
            else { continue }
            guard band.insetBy(dx: -leading * 2, dy: 0).contains(graphic.bounds), graphic.container == block.container,
                  graphic.range != nil
            else {
                // Beside the paragraph itself, and so not in the way.
                if isSmall, !bounds.intersects(reach) || bounds.minY > band.maxY { continue }
                return nil
            }
            graphics.insert(index)
        }

        // Lines and tints go with the text they are among. One that starts
        // above and ends below is a box drawn round some of it.
        var marks = Set<Int>()
        for (index, mark) in model.marks.enumerated() where mark.container == block.container {
            guard mark.bounds.maxX > band.minX, mark.bounds.minX < band.maxX else { continue }
            if mark.bounds.maxY <= band.maxY, mark.bounds.minY >= band.minY - leading {
                if setter.covers(mark.bounds) { continue }
                marks.insert(index)
            } else if mark.bounds.insetBy(dx: 0, dy: -0.01).intersects(reach), !mark.bounds.contains(reach),
                      !isPaper(mark.bounds), !setter.covers(mark.bounds) {
                return nil
            }
        }

        // What any of it is seen through has to show it where it is going: by
        // being wide enough already, or by going along. A window that something
        // else is seen through as well can't.
        var clips = Set<Int>()
        let goingRuns = Set(moving.flatMap(\.allRuns).map(\.id))
        func isShown(_ box: CGRect, through own: [Int]) -> Bool {
            own.allSatisfy { index in
                let clip = model.clips[index]
                let now = box.offsetBy(dx: 0, dy: -drop)
                if clips.contains(index) || clip.bounds.union(box).insetBy(dx: -0.5, dy: -0.5).contains(now) { return true }
                guard clip.range != nil, clip.bounds.maxY <= band.maxY + leading, clip.bounds.minY >= band.minY - leading,
                      model.runs.allSatisfy({ !$0.clips.contains(index) || goingRuns.contains($0.id) }),
                      model.marks.enumerated().allSatisfy({ !$0.element.clips.contains(index) || marks.contains($0.offset) }),
                      model.graphics.enumerated().allSatisfy({ !$0.element.clips.contains(index) || graphics.contains($0.offset) })
                else { return false }
                clips.insert(index)
                return true
            }
        }
        for run in moving.flatMap(\.allRuns) where !isShown(run.bounds, through: run.clips) { return nil }
        for index in marks {
            // Only what is seen of it now has to be seen of it then.
            let mark = model.marks[index]
            let seen = mark.clips.reduce(mark.bounds) { $0.intersection(model.clips[$1].bounds) }
            if !seen.isNull, !isShown(seen, through: mark.clips) { return nil }
        }

        for index in graphics {
            let graphic = model.graphics[index]
            let seen = graphic.clips.reduce(graphic.bounds) { $0.intersection(model.clips[$1].bounds) }
            if !seen.isNull, !isShown(seen, through: graphic.clips) { return nil }
        }

        // All of what moves is inside the band, for anything showing it moving.
        for bounds in marks.map({ model.marks[$0].bounds }) + graphics.map({ model.graphics[$0].bounds }) {
            let across = bounds.intersection(model.cropBox)
            guard !across.isNull else { continue }
            band = CGRect(
                x: min(band.minX, across.minX - 1), y: band.minY,
                width: max(band.maxX, across.maxX + 1) - min(band.minX, across.minX - 1), height: band.height
            )
        }

        // And there has to be somewhere to go.
        let floor = model.cropBox.minY + min(Self.margin, max(0, foot - model.cropBox.minY))
        guard drop < 0 || foot - drop >= floor else { return nil }

        self.drop = drop
        self.blocks = moving
        self.marks = marks
        self.graphics = graphics
        self.clips = clips
        self.band = band
    }

    /// Every paragraph that moves, set again where it goes.
    func plans() throws -> [PDFReflowPlan] {
        try blocks.compactMap { block in
            var frame = block.frame
            frame.origin.y -= drop
            return try PDFReflow.plan(for: block, styled: PDFStyledText(block), frame: frame)
        }
    }

    private static func top(_ block: PDFTextBlock) -> CGFloat { block.lines.map(\.origin.y).max() ?? 0 }
    private static func bottom(_ block: PDFTextBlock) -> CGFloat { block.lines.map(\.origin.y).min() ?? 0 }
}
