import CoreGraphics
import Foundation

/// Where a paragraph sits on the page and how it is set.
///
/// Everything about a paragraph's placement that a rewrite has to be *told*
/// rather than work out for itself. Until this existed, `plan` read all of it
/// off the block it was rewriting, which meant a paragraph could only ever be
/// put back exactly where it was found — reflow and nothing else. Passing it in
/// makes moving, resizing, re-aligning and reflowing one operation with
/// different numbers.
///
/// Stated in page units throughout, because that is what someone dragging a box
/// is speaking in. Turning it into the text space the file writes in is the
/// plan's job, and it needs the paragraph's own transform to do it.
struct PDFTextFrame: Equatable {
    /// The body's left edge, on the first line's baseline.
    ///
    /// The body rather than the first line, because the first line is the one
    /// that disagrees: an indent moves it right, and centring moves it by
    /// however wide it happens to be. Anchoring on either would mean a centred
    /// paragraph dragged to a point did not arrive at that point — its own
    /// alignment would push it off again. The body's edge is the one thing
    /// every line of a paragraph is measured from, so it is what a frame names.
    var origin: CGPoint
    /// The width lines wrap to, measured from the body's left edge.
    var width: CGFloat
    /// Baseline to baseline.
    var leading: CGFloat
    /// How far the first line starts to the right of the body. Negative for the
    /// hanging indent a bullet makes.
    var firstLineIndent: CGFloat
    var alignment: PDFTextBlock.Alignment

    /// Whether two frames are the same to the precision a page is measured at.
    ///
    /// A frame read off a block, handed to a view, and read back is not
    /// bit-identical to the one it started as. Treating that round trip as a
    /// move would reposition every paragraph the moment it was opened.
    func matches(_ other: PDFTextFrame) -> Bool {
        abs(origin.x - other.origin.x) < 0.01
            && abs(origin.y - other.origin.y) < 0.01
            && abs(width - other.width) < 0.01
            && abs(leading - other.leading) < 0.01
            && abs(firstLineIndent - other.firstLineIndent) < 0.01
            && alignment == other.alignment
    }

    /// Single spacing, as every word processor means it.
    private static let singleSpacing: CGFloat = 1.2
    /// How far above the baseline a first line reaches when the face has not
    /// been asked — the same fraction `PDFFontInfo` falls back to.
    private static let assumedAscent: CGFloat = 0.75
    /// Where a column with no width of its own stops: the half inch nearly
    /// every page already leaves at its edge.
    private static let defaultMargin: CGFloat = 36

    /// The frame a box drawn over the page stands for.
    ///
    /// A box has a top edge and a frame has a first baseline, and the two are
    /// an ascent apart. Anchored on the top edge instead, the first line would
    /// be set with its capitals hanging above the box that was drawn for it.
    /// `ascent` is that distance as a fraction of the size, taken from the face
    /// the text will be set in; nil for a caller with nothing to ask.
    ///
    /// `page` is the box the reader is actually looking at — the crop box — and
    /// it is what answers a box too narrow to set anything in. A click with no
    /// drag behind it means "start typing here", not "in a column of no width",
    /// so it is given one that runs to the page's own margin.
    static func drawn(
        in box: CGRect,
        on page: CGRect,
        size: CGFloat,
        ascent: CGFloat? = nil,
        alignment: PDFTextBlock.Alignment = .left
    ) -> PDFTextFrame {
        let narrowest = size * 3
        let isColumn = box.width >= narrowest
        // Where the click is inside the page's own margin there is no room to
        // the right of it for even the narrowest column, so it is pulled back
        // to the left rather than hung off the edge of the paper.
        let left = isColumn ? box.minX : min(box.minX, page.maxX - defaultMargin - narrowest)
        return PDFTextFrame(
            origin: CGPoint(x: left, y: box.maxY - (ascent ?? assumedAscent) * size),
            width: isColumn ? box.width : page.maxX - defaultMargin - left,
            leading: size * singleSpacing,
            firstLineIndent: 0,
            alignment: alignment
        )
    }
}

/// A paragraph, reassembled from the lines that drew it.
///
/// A line is already a reconstruction — a PDF has show-text operators, not
/// lines — and a paragraph is one more level of the same guess. It is also the
/// level at which editing stops feeling like a trick. Retyping a single line
/// can only ever produce text that happens to fit the space the old text
/// occupied; a paragraph can be rewrapped, so a sentence can get longer.
///
/// The evidence for a paragraph is geometric: lines stacked at a consistent
/// leading, at a consistent size, overlapping horizontally, agreeing on one of
/// their edges. That is what a reader's eye uses too, and like the eye it is
/// wrong on layouts designed to defeat it — a two-column page whose columns
/// happen to share a leading, a table of one-line cells. The outline drawn
/// before anything is typed is the defence: a wrong guess is visible rather
/// than silent.
struct PDFTextBlock: Identifiable {
    /// How the lines line up, which is what a rewrap has to reproduce.
    enum Alignment {
        case left
        case centred
        case right
        /// Flush on both edges, by widening the spaces on every line but the
        /// last of a paragraph. Placed like `left` in every other respect.
        case justified
    }

    let id: UUID
    /// Top to bottom.
    var lines: [PDFTextLine]
    /// The paragraph as one string: lines the writer wrapped are joined into
    /// continuous prose, and breaks the writer meant are kept as newlines.
    var text: String
    var bounds: CGRect
    var alignment: Alignment

    /// Baseline-to-baseline distance, in the text space the lines are set in.
    var leading: CGFloat
    /// Text space to page space for this paragraph: the anchor's line matrix
    /// composed with whatever the page had already done to its coordinates.
    ///
    /// This is the paragraph's frame of reference, and every measurement below
    /// is stated in it. Placement is worked out here too, which is the point —
    /// a rewrite states line matrices, and line matrices live in text space, so
    /// a distance the user dragged across the page has to arrive in these terms
    /// before it means anything.
    var textToPage: CGAffineTransform
    /// The way back, kept rather than inverted at each call.
    var pageToText: CGAffineTransform

    /// The body's left edge, in text space.
    var columnLeft: CGFloat
    /// The width the lines are wrapped to, in text space, measured from the
    /// body's left edge.
    var columnWidth: CGFloat
    /// How far the first line starts to the right of the body — positive for a
    /// paragraph indent, negative for a hanging one.
    var firstLineIndent: CGFloat
    /// Page units per unit of text space across the baseline, and down it.
    ///
    /// Equal on almost every page and not on all of them: a writer is free to
    /// scale the two axes differently, and a frame stated in page units has to
    /// come back through the right one or a moved paragraph lands with its
    /// lines the wrong distance apart.
    var scale: CGFloat
    var verticalScale: CGFloat { max(hypot(textToPage.c, textToPage.d), 0.0001) }

    /// Where a line's pen starts, in this paragraph's text space.
    func textSpaceLeft(of line: PDFTextLine) -> CGFloat {
        line.origin.applying(pageToText).x
    }

    /// The body's left edge on the page, level with the first line's baseline —
    /// where anything laid over the paragraph has to start.
    var columnOriginOnPage: CGPoint {
        CGPoint(x: columnLeft, y: lines[0].origin.applying(pageToText).y).applying(textToPage)
    }

    /// Where the paragraph's text starts and stops across the page, in the pen
    /// positions placement is done in rather than the glyph boxes drawing
    /// reports.
    var penLeft: CGFloat { lines.map(\.penLeft).min() ?? bounds.minX }
    var penRight: CGFloat { lines.map(\.penRight).max() ?? bounds.maxX }

    /// The frame the paragraph occupies now. Handed back unchanged, a rewrite
    /// puts every line exactly where it found it.
    var frame: PDFTextFrame {
        PDFTextFrame(
            origin: columnOriginOnPage,
            width: columnWidth * scale,
            leading: leading * verticalScale,
            firstLineIndent: firstLineIndent * scale,
            alignment: alignment
        )
    }

    /// A line matrix like this run's, but with its pen at a given point on the
    /// page.
    ///
    /// The linear part is left exactly alone, so the text keeps the size and
    /// the angle it was set at and only the translation moves. Working out by
    /// how much means asking what page distance one unit of text space covers,
    /// which is what the paragraph's own transform is for.
    func lineMatrix(placingPenAt point: CGPoint, like run: PDFTextRun) -> CGAffineTransform {
        var linear = run.lineMatrix.concatenating(run.ctm)
        let here = CGPoint(x: linear.tx, y: linear.ty)
        linear.tx = 0
        linear.ty = 0

        let determinant = linear.a * linear.d - linear.b * linear.c
        guard abs(determinant) > 1e-9 else { return run.lineMatrix }

        let delta = CGPoint(x: point.x - here.x, y: point.y - here.y).applying(linear.inverted())
        return CGAffineTransform(translationX: delta.x, y: delta.y).concatenating(run.lineMatrix)
    }

    var isUniform: Bool
    var hasKerning: Bool

    /// The run the paragraph is measured in terms of: the first one set the way
    /// most of the paragraph is.
    ///
    /// Not simply the first. A paragraph that opens with two words in bold is a
    /// paragraph in roman, and its size, its font and its colour are the
    /// roman's.
    var anchor: PDFTextRun
    var font: PDFFontInfo { anchor.font }
    var declaredSize: CGFloat { anchor.declaredSize }
    var color: PDFColor { anchor.color }
    var renderedSize: CGFloat { anchor.renderedSize }

    /// How much bigger the glyphs come out than the size the `Tf` asked for.
    ///
    /// Rarely 1. A great many writers — CoreText among them, so most PDFs macOS
    /// produces — set `/F1 1 Tf` and carry the real size in the text matrix, so
    /// the declared size says 1 for eleven-point text. Anything shown to a
    /// person has to be the size they can see; anything written back has to be
    /// the size the file is expecting.
    var sizeRatio: CGFloat { declaredSize > 0 ? renderedSize / declaredSize : 1 }
    var isMultiline: Bool { lines.count > 1 }
    var container: PDFContentContainer { anchor.container }

    /// Gathered afresh each time, and a page out of a browser has an operator
    /// to a letter: ask once and keep it, never inside a loop.
    var allRuns: [PDFTextRun] { lines.flatMap(\.runs) }
    var runCount: Int { lines.reduce(0) { $0 + $1.runs.count } }
}

// MARK: - Where a line's pen starts and stops

extension PDFTextLine {
    /// The pen position the line starts from — not the glyph bounding box,
    /// which a first letter's side bearing shifts by a fraction of an em.
    /// Placement is done in pen positions, so measurement has to be too.
    var penLeft: CGFloat { origin.x }
    var penRight: CGFloat { inkEnd.x }
    var penCentre: CGFloat { (penLeft + penRight) / 2 }

    /// Where the last thing anyone can see on the line ends. Writers leave a
    /// space at the end of a line about as often as they don't, and a column
    /// measured to the far side of one is a space too wide.
    var inkEnd: CGPoint {
        for run in runs.reversed() {
            for index in run.glyphs.indices.reversed()
            where !run.glyphs[index].text.allSatisfy(\.isWhitespace) {
                return index + 1 < run.glyphOrigins.count ? run.glyphOrigins[index + 1] : run.endpoint
            }
        }
        return runs[runs.count - 1].endpoint
    }

    /// How much of the page's width the line's first few characters take up.
    func width(ofFirst count: Int) -> CGFloat {
        var left = count
        var end = penLeft
        for run in runs {
            for index in run.glyphs.indices {
                guard left > 0 else { return end - penLeft }
                left -= run.glyphs[index].text.count
                end = index + 1 < run.glyphOrigins.count ? run.glyphOrigins[index + 1].x : run.endpoint.x
            }
        }
        return end - penLeft
    }

    /// How wide each space between two words came out, whichever way it was
    /// made: a space shown, the pen moved, or a run started further along.
    var wordGaps: [CGFloat] {
        var out: [CGFloat] = []
        var ended: CGFloat?
        var opened = false
        for (position, run) in runs.enumerated() {
            if position > 0, run.origin.x - runs[position - 1].endpoint.x > run.renderedSize * 0.16 { opened = true }
            for index in run.glyphs.indices {
                if run.glyphs[index].text.allSatisfy(\.isWhitespace) {
                    opened = true
                    continue
                }
                if opened, let ended { out.append(run.glyphOrigins[index].x - ended) }
                opened = false
                ended = index + 1 < run.glyphOrigins.count ? run.glyphOrigins[index + 1].x : run.endpoint.x
            }
        }
        return out
    }
}

// MARK: - Lists

extension PDFTextLine {
    /// What a line of a list starts with.
    enum ListMarker {
        /// A mark that is for nothing else.
        case bullet
        /// `1.`, `(a)`, `iv)`.
        case number
        /// A dash or a star, which prose has uses for as well.
        case dash
    }

    var listMarker: ListMarker? {
        let text = self.text.drop { $0.isWhitespace }
        guard let first = text.first else { return nil }
        let token = text.prefix { !$0.isWhitespace }
        // With nothing after it, it is a mark on its own and not an item.
        guard token.count < text.count else { return nil }

        // Word's bullets come out of symbol fonts, and keep the private codes
        // they have there.
        let isPrivate = first.unicodeScalars.first.map { (0xF000 ... 0xF0FF).contains($0.value) } ?? false
        if token.count == 1, isPrivate || "•◦▪▫‣⁃●○■□◆◇➢➤►▶✓✔❖·∙".contains(first) { return .bullet }
        // The hollow bullet Word makes out of a letter, in a font of its own.
        if token == "o", runs.count > 1, let next = runs.first(where: { $0.text.contains { !$0.isWhitespace && $0 != "o" } }),
           next.font.displayName != runs[0].font.displayName { return .bullet }
        if token.count == 1, "-–—*".contains(first) { return .dash }

        var number = token
        if number.first == "(" { number = number.dropFirst() }
        guard let last = number.last, last == "." || last == ")" else { return nil }
        number = number.dropLast()
        let isDigits = (1 ... 3).contains(number.count) && number.allSatisfy(\.isNumber)
        let isLetter = number.count == 1 && number.allSatisfy(\.isLetter)
        let isRoman = (2 ... 5).contains(number.count) && number.allSatisfy { "ivxlc".contains($0) }
        return isDigits || isLetter || isRoman ? .number : nil
    }
}

extension PDFTextLine {
    /// Where the first word of an item starts, past its bullet or its number.
    var textAfterMarker: CGPoint? {
        guard listMarker != nil else { return nil }
        var isPastMarker = false, hasMarker = false
        for (position, run) in runs.enumerated() {
            if position > 0, hasMarker, run.origin.x - runs[position - 1].endpoint.x > run.renderedSize * 0.16 {
                isPastMarker = true
            }
            for index in run.glyphs.indices {
                if run.glyphs[index].text.allSatisfy(\.isWhitespace) {
                    if hasMarker { isPastMarker = true }
                } else if isPastMarker {
                    return run.glyphOrigins[index]
                } else {
                    hasMarker = true
                }
            }
        }
        return nil
    }
}

extension PDFTextRun {
    /// Whether two stretches are the same kind of text: one size, one weight,
    /// one slant, one colour.
    func isSetLike(_ other: PDFTextRun) -> Bool {
        abs(renderedSize - other.renderedSize) <= max(renderedSize, other.renderedSize) * 0.03
            && font.isBold == other.font.isBold && font.isItalic == other.font.isItalic
            && color.matches(other.color)
    }
}

// MARK: - The column a paragraph of one line never stated

extension PDFTextFrame {
    /// This frame, widened to the column the page says the paragraph sits in.
    ///
    /// A paragraph of one line states no width. Its own is how long that text
    /// happened to be rather than how much room it had, so a longer sentence
    /// typed into it has nothing to break against and comes out as a single
    /// line running off the page — the most visible way editing a PDF looks
    /// broken. Nothing in the file says what the writer's column was, so it is
    /// inferred from what is around it, and only ever outwards: a narrower
    /// answer would be introducing a wrap nobody asked for.
    ///
    /// Whichever edge the alignment names is the one that stays put. A centred
    /// line grows around its own centre, so gaining a column does not slide it
    /// sideways.
    func widened(
        toColumnOf block: PDFTextBlock,
        among blocks: [PDFTextBlock],
        on page: CGRect
    ) -> PDFTextFrame {
        let column = Self.column(around: block, among: blocks, on: page)
        var out = self
        switch alignment {
        case .left, .justified:
            out.width = max(width, column.upperBound - origin.x)
        case .centred:
            let centre = origin.x + width / 2
            let half = max(width / 2, min(centre - column.lowerBound, column.upperBound - centre))
            out.origin.x = centre - half
            out.width = half * 2
        case .right:
            let edge = origin.x + width
            out.width = max(width, edge - column.lowerBound)
            out.origin.x = edge - out.width
        }
        return out
    }

    /// This frame, set to the whole column the page says the paragraph sits in.
    ///
    /// The other question `widened(toColumnOf:)` answers, and the reason there
    /// are two. Typing asks for room to break in, and must not move the line to
    /// get it. Re-aligning asks where the column's edges *are*, because an edge
    /// is the only thing an alignment can mean — a line set against the middle
    /// of its own width is set exactly where it already was.
    ///
    /// Never narrower than the frame it was given, for the same reason as the
    /// other: a column inferred inwards would introduce a wrap nobody asked for.
    func spanning(
        columnOf block: PDFTextBlock,
        among blocks: [PDFTextBlock],
        on page: CGRect
    ) -> PDFTextFrame {
        let column = Self.column(around: block, among: blocks, on: page)
        var out = self
        out.origin.x = min(origin.x, column.lowerBound)
        out.width = max(origin.x + width, column.upperBound) - out.origin.x
        return out
    }

    /// How far a column runs across the page, in page units — three answers, in
    /// the order of how much the page actually says.
    private static func column(
        around block: PDFTextBlock,
        among blocks: [PDFTextBlock],
        on page: CGRect
    ) -> ClosedRange<CGFloat> {
        let em = max(block.renderedSize, 1)

        // What the paragraph is drawn through, when that is a box somebody put
        // around a column rather than around the page. A form the size of its
        // own page says nothing a page does not — and that is the shape of
        // every page macOS prints — so it is no evidence of a column. Nor is a
        // box drawn tight around the text, which states where the text stops
        // rather than where it was allowed to.
        if let bounds = block.anchor.containerBounds,
           bounds.width < page.width - em,
           bounds.width > block.penRight - block.penLeft + em,
           bounds.minX <= block.penLeft + em,
           bounds.maxX >= block.penRight - em {
            return bounds.minX ... bounds.maxX
        }

        // What the rest of the column does. Paragraphs stacked at this one's
        // left edge, overlapping it across the page, were wrapped to a width
        // somebody chose — which is the width this line was never told.
        let tolerance = em * PDFTextBlocks.edgeTolerance
        let stacked = blocks.filter {
            $0.id != block.id
                && $0.container == block.container
                && $0.penRight > block.penLeft && $0.penLeft < block.penRight
                && abs($0.penLeft - block.penLeft) <= tolerance
        }
        if let right = stacked.map(\.penRight).max(), right > block.penRight + tolerance {
            return min(stacked.map(\.penLeft).min() ?? block.penLeft, block.penLeft) ... right
        }

        // The page, inset by the margin its own text keeps to: the smaller of
        // the two gaps its text leaves, mirrored, so the column is one the page
        // has already shown can be reached. A page with next to nothing on it
        // has nothing to read that off, and falls back on the half inch nearly
        // every page leaves at its edge.
        let inset: CGFloat
        if blocks.count >= 3,
           let left = blocks.map(\.penLeft).min(),
           let right = blocks.map(\.penRight).max(),
           right - left > page.width * 0.4 {
            inset = min(max(min(left - page.minX, page.maxX - right), 0), page.width / 4)
        } else {
            inset = min(defaultMargin, page.width / 4)
        }
        return (page.minX + inset) ... (page.maxX - inset)
    }
}

enum PDFTextBlocks {
    /// How much two baselines' spacing can differ from the block's established
    /// leading and still belong to it.
    private static let leadingTolerance: CGFloat = 0.3

    /// The range of baseline gaps, as a multiple of the text's own size, that
    /// reads as "the next line of the same paragraph". Below it the lines are
    /// on top of each other; above it there is a paragraph break.
    private static let gapRange: ClosedRange<CGFloat> = 0.7 ... 2.2

    /// How far two edges can sit apart and still count as aligned, as a
    /// fraction of the text's size.
    fileprivate static let edgeTolerance: CGFloat = 0.6

    /// The largest first-line indent that still reads as one paragraph rather
    /// than two, in ems.
    private static let indentLimit: CGFloat = 4

    // MARK: - Grouping

    /// Gathers lines into paragraphs. Every line ends up in exactly one block,
    /// so a line that joins nothing becomes a block of its own — which is how
    /// single-line editing keeps behaving exactly as it did.
    static func group(_ lines: [PDFTextLine]) -> [PDFTextBlock] {
        // Deciding whether the writer wrapped a line or ended it means
        // measuring, and measuring means a reverse map per font. Pages reuse
        // two or three fonts across dozens of paragraphs, so they are built
        // once and shared.
        var setters: [String: PDFTextSetter?] = [:]
        func setter(for font: PDFFontInfo) -> PDFTextSetter? {
            let key = "\(font.resourceName)\u{0}\(font.baseFont)"
            if let cached = setters[key] { return cached }
            let made = PDFTextSetter(font: nil, original: font)
            setters[key] = made
            return made
        }

        var buckets: [PDFContentContainer: [PDFTextLine]] = [:]
        for line in lines { buckets[line.runs[0].container, default: []].append(line) }

        var blocks: [PDFTextBlock] = []
        for (_, bucket) in buckets {
            // Rotated text is never grouped. Stacking lines through an
            // arbitrary rotation would produce paragraphs that are wrong in a
            // way that is hard to see until it is saved.
            // Down the page, then across. Equal baselines need the second half
            // of that or the order is not an order at all: two columns share
            // every baseline, and which of the pair came first would be down to
            // whatever the sort happened to do.
            let horizontal = bucket
                .filter { abs($0.runs[0].angle) < 0.02 }
                .sorted {
                    abs($0.origin.y - $1.origin.y) > 0.01
                        ? $0.origin.y > $1.origin.y
                        : $0.origin.x < $1.origin.x
                }
            for line in bucket where abs(line.runs[0].angle) >= 0.02 {
                blocks.append(build([line], setter: setter))
            }

            // Every paragraph still able to take another line, rather than only
            // the one most recently added to.
            //
            // Two columns hand their lines over interleaved — left, right,
            // left, right, all the way down — and a grouper that only ever
            // looks at the line it saw last finds that no two consecutive lines
            // belong together and gives up on both columns, returning a page of
            // one-line paragraphs. Which is the shape of page reflow is least
            // able to help with, since a single line carries no evidence of the
            // column it was wrapped to.
            var open: [(lines: [PDFTextLine], leading: CGFloat?)] = []
            let columns = columnEdges(of: horizontal)

            for (position, line) in horizontal.enumerated() {
                // A paragraph whose last line sits too far above this one can
                // never take another: the gap would be refused, and every line
                // still to come is lower still.
                var index = 0
                while index < open.count {
                    let last = open[index].lines[open[index].lines.count - 1]
                    let reach = max(last.renderedSize, line.renderedSize) * gapRange.upperBound
                    if last.origin.y - line.origin.y > reach {
                        blocks.append(build(open.remove(at: index).lines, setter: setter))
                    } else {
                        index += 1
                    }
                }

                // Where more than one paragraph would have it, the one it
                // overlaps most is the one it belongs to.
                let candidates = open.indices.filter { candidate in
                    let last = open[candidate].lines[open[candidate].lines.count - 1]
                    return joins(
                        line, to: last, in: open[candidate].lines,
                        gap: last.origin.y - line.origin.y, leading: open[candidate].leading,
                        column: columns[position]
                    )
                }
                let joined = candidates.max {
                    overlap(line, open[$0].lines.last!) < overlap(line, open[$1].lines.last!)
                }

                if let joined {
                    if open[joined].lines.count == 1 {
                        open[joined].leading = open[joined].lines[0].origin.y - line.origin.y
                    }
                    open[joined].lines.append(line)
                } else {
                    open.append(([line], nil))
                }
            }

            for paragraph in open { blocks.append(build(paragraph.lines, setter: setter)) }
        }

        return blocks.sorted {
            abs($0.lines[0].origin.y - $1.lines[0].origin.y) > 1
                ? $0.lines[0].origin.y > $1.lines[0].origin.y
                : $0.lines[0].origin.x < $1.lines[0].origin.x
        }
    }

    private static func joins(
        _ line: PDFTextLine,
        to previous: PDFTextLine,
        in current: [PDFTextLine],
        gap: CGFloat,
        leading: CGFloat?,
        column: ClosedRange<CGFloat>
    ) -> Bool {
        let em = max(previous.renderedSize, line.renderedSize)
        guard em > 0 else { return false }

        // Whether the writer ended the line above, or it ran out of room. The
        // evidence is the same `wrapped` goes by: if this line's first word
        // would have fitted up there, somebody chose to put it down here.
        let first = line.text.prefix { !$0.isWhitespace }.count
        let isEnded = (column.upperBound - column.lowerBound) - (previous.penRight - previous.penLeft)
            // By a clear margin. The column is only as wide as the widest line
            // in it, and one that missed by a hair missed.
            > line.width(ofFirst: first) + em * 0.85 + max(0, previous.penLeft - column.lowerBound)

        // An item of a list is a paragraph, however closely it follows the one
        // before. Taken as only another line, the end of each item is joined to
        // the start of the next and neither can be edited as itself.
        switch line.listMarker {
        case .bullet: return false
        case .number, .dash:
            // These are also how a line of prose can happen to start.
            let isInList = current[0].listMarker != nil
            if isEnded || isInList || abs(line.penLeft - previous.penLeft) > em * edgeTolerance { return false }
        case nil: break
        }

        // A line that was ended is only part of the same paragraph as the next
        // when they are two of a kind, as the lines of an address are. A title,
        // the employer under it and the text under that are each ended too, and
        // they are three things.
        let isAlike = previous.lead.isSetLike(line.lead)
        if isEnded {
            guard isAlike else { return false }
            if let leading {
                if abs(gap - leading) > max(0.5, leading * 0.1) { return false }
            } else if gap > em * 1.5 {
                return false
            }
        }
        // Two short lines of different kinds, neither with any room to have
        // been judged by: a date in bold over a place in italic.
        if !isAlike, previous.isUniform, line.isUniform, max(
            previous.penRight - previous.penLeft, line.penRight - line.penLeft
        ) < em * 15 { return false }

        // Text of a different size is a different thing — a heading, a
        // footnote, a caption — even when it is directly underneath.
        let smaller = min(previous.renderedSize, line.renderedSize)
        guard smaller / em > 0.8 else { return false }

        // The next line has to actually be the next line.
        guard gap > 0, gapRange.contains(gap / em) else { return false }

        // Once a block has a leading, everything after it keeps to that. This
        // is what separates the last line of one paragraph from the first line
        // of the next when both are set the same way: the gap between
        // paragraphs is wider than the gap inside one.
        if let leading, abs(gap - leading) > max(0.5, leading * leadingTolerance) { return false }

        // Columns side by side can share a leading and a size and have nothing
        // to do with each other.
        guard overlap(line, previous) > 0 else { return false }

        // Lines of a paragraph agree on one of their edges. Which one is what
        // makes it left-aligned, centred, or right-aligned — all three of which
        // a rewrap can reproduce, so all three are allowed to group.
        let tolerance = em * edgeTolerance
        if abs(line.penLeft - previous.penLeft) <= tolerance { return true }
        if abs(line.penRight - previous.penRight) <= tolerance { return true }
        if abs(line.penCentre - previous.penCentre) <= tolerance { return true }

        // A paragraph whose first line is indented — or whose first line hangs
        // out to the left, which is what a bullet does — agrees on no edge at
        // all until its second line. Only the first join gets this latitude.
        if current.count == 1, abs(line.penLeft - previous.penLeft) <= em * indentLimit { return true }

        return false
    }

    /// How wide the text around each line runs: from the leftmost to the
    /// rightmost edge of the lines that start about where it does and stand
    /// over or under it.
    private static func columnEdges(of lines: [PDFTextLine]) -> [ClosedRange<CGFloat>] {
        lines.map { line in
            let reach = max(line.renderedSize, 1) * indentLimit
            var low = line.penLeft, high = line.penRight
            for other in lines where abs(other.penLeft - line.penLeft) <= reach && overlap(line, other) > 0 {
                low = min(low, other.penLeft)
                high = max(high, other.penRight)
            }
            return low ... max(low, high)
        }
    }

    /// How much of the page's width two lines have in common. Negative when
    /// they do not meet at all, which is what a gap between columns looks like.
    private static func overlap(_ line: PDFTextLine, _ other: PDFTextLine) -> CGFloat {
        min(line.bounds.maxX, other.bounds.maxX) - max(line.bounds.minX, other.bounds.minX)
    }

    // MARK: - Measuring one

    private static func build(
        _ lines: [PDFTextLine],
        setter: (PDFFontInfo) -> PDFTextSetter?
    ) -> PDFTextBlock {
        let alignment = self.alignment(of: lines)
        let anchor = PDFTextLine.lead(of: lines.flatMap(\.runs))

        // The paragraph's own frame of reference. A page that has been scaled,
        // flipped or turned before the text was set makes every distance on it
        // a different distance in the text space the file writes in, and the
        // only honest way across is the transform the page actually used.
        let textToPage = anchor.lineMatrix.concatenating(anchor.ctm)
        let determinant = textToPage.a * textToPage.d - textToPage.b * textToPage.c
        let invertible = abs(determinant) > 1e-9
        let pageToText = invertible ? textToPage.inverted() : .identity

        // A degenerate matrix draws nothing anyone can see, but it must not
        // take the arithmetic down with it: fall back on measuring the page and
        // the advance against each other, which needs no inverse.
        let horizontal = invertible
            ? hypot(textToPage.a, textToPage.b)
            : measuredScale(of: lines)

        func left(of line: PDFTextLine) -> CGFloat {
            invertible ? line.origin.applying(pageToText).x : line.penLeft / horizontal
        }
        func right(of line: PDFTextLine) -> CGFloat {
            invertible
                ? line.inkEnd.applying(pageToText).x
                : line.penRight / horizontal
        }
        func baseline(of line: PDFTextLine) -> CGFloat {
            invertible ? line.origin.applying(pageToText).y : line.origin.y / horizontal
        }

        // The body's left edge: the first line is excluded from it, because an
        // indent is exactly the first line disagreeing with the body.
        let columnLeft: CGFloat = switch alignment {
        case .left where lines.count > 1, .justified where lines.count > 1: lines.dropFirst().map(left).min() ?? left(of: lines[0])
        default:
            // An item of a list that fits on one line has nothing under it to
            // show where a second would start. Under its first word is where
            // every list puts one.
            if lines.count == 1, invertible, let text = lines[0].textAfterMarker {
                text.applying(pageToText).x
            } else {
                lines.map(left).min() ?? 0
            }
        }
        let columnRight = lines.map(right).max() ?? columnLeft

        var bounds = lines[0].bounds
        for line in lines.dropFirst() { bounds = bounds.union(line.bounds) }

        let first = lines[0]
        let columnWidth = max(0, columnRight - columnLeft)
        return PDFTextBlock(
            id: first.id,
            lines: lines,
            text: joined(
                lines, columnLeft: columnLeft, columnWidth: columnWidth,
                scale: max(abs(horizontal), 0.0001), right: right, setter: setter
            ),
            bounds: bounds,
            alignment: alignment,
            leading: leading(of: lines, baseline: baseline),
            textToPage: textToPage,
            pageToText: pageToText,
            columnLeft: columnLeft,
            columnWidth: columnWidth,
            firstLineIndent: left(of: first) - columnLeft,
            scale: horizontal,
            isUniform: lines.allSatisfy {
                $0.isUniform
                    && $0.runs[0].font.baseFont == first.runs[0].font.baseFont
                    && abs($0.declaredSize - first.declaredSize) < 0.01
                    && $0.color == first.color
            },
            hasKerning: lines.contains(where: \.hasKerning),
            anchor: anchor
        )
    }

    private static func alignment(of lines: [PDFTextLine]) -> PDFTextBlock.Alignment {
        guard lines.count > 1 else { return .left }
        let em = lines.map(\.renderedSize).max() ?? 1
        let tolerance = em * edgeTolerance

        func spread(_ values: [CGFloat]) -> CGFloat {
            guard let low = values.min(), let high = values.max() else { return 0 }
            return high - low
        }

        // The first line is left out of the left-edge test so an indent does
        // not disqualify an otherwise plainly left-aligned paragraph — but only
        // where there is still a body left to measure. Dropping the first of
        // two lines leaves one, and one line agrees with itself about
        // everything, which read every two-line centred paragraph as flush left.
        let body = lines.count > 2 ? Array(lines.dropFirst()) : lines
        let lefts = spread(body.map(\.penLeft))
        let rights = spread(lines.map(\.penRight))
        let centres = spread(lines.map(\.penCentre))

        // Whichever edge the lines actually agree on, rather than the first one
        // that happens to be within tolerance: centred text can hold its left
        // edges close enough to pass a lone threshold while its centres are
        // exact. Left still wins a tie, which is what makes justified text —
        // flush on both edges — rewrap as left-aligned.
        if isJustified(lines, em: em) { return .justified }
        if lefts <= tolerance, lefts <= centres, lefts <= rights { return .left }
        if centres <= tolerance, centres <= rights { return .centred }
        if rights <= tolerance { return .right }
        return .left
    }

    /// Whether the lines were stretched to meet both edges.
    ///
    /// Meeting them isn't enough by itself: a column of figures does that, and
    /// so do two lines that happen to come out even. The spaces are what gives
    /// it away. Set naturally they are all one width, and stretched they are a
    /// different width on every line.
    private static func isJustified(_ lines: [PDFTextLine], em: CGFloat) -> Bool {
        let edge = max(0.35, em * 0.06)
        let body = lines.dropFirst()
        guard let left = body.map(\.penLeft).min(), let right = lines.map(\.penRight).max(),
              body.allSatisfy({ abs($0.penLeft - left) <= edge }),
              abs(lines[0].penLeft - left) <= em * indentLimit
        else { return false }

        let full = lines.dropLast()
        let flush = full.filter { right - $0.penRight <= edge }
        let spaces = flush.compactMap { line -> CGFloat? in
            let gaps = line.wordGaps
            return gaps.isEmpty ? nil : gaps.reduce(0, +) / CGFloat(gaps.count)
        }
        guard let widest = spaces.max(), let narrowest = spaces.min() else { return false }

        if full.count >= 2 {
            // One short line among them is a break the writer made.
            return flush.count >= 2 && flush.count * 4 >= full.count * 3 && widest - narrowest > em * 0.015
        }
        // Two lines, of which the first is flush with itself. The last is set
        // naturally, so it says how wide a space is when nothing stretches it.
        let last = lines[lines.count - 1].wordGaps
        guard !last.isEmpty, lines[lines.count - 1].penRight < right - em else { return false }
        let natural = last.reduce(0, +) / CGFloat(last.count)
        let first = lines[0].wordGaps
        return abs(widest - natural) > em * 0.03
            && (first.max() ?? 0) - (first.min() ?? 0) < em * 0.08
    }

    /// Page units per unit of text space, for a paragraph whose own transform
    /// cannot be inverted — measured by comparing the widest run's advance
    /// against the distance it actually covered.
    private static func measuredScale(of lines: [PDFTextLine]) -> CGFloat {
        let runs = lines.flatMap(\.runs)
        let widest = runs.max { abs($0.textAdvance) < abs($1.textAdvance) }
        if let widest, abs(widest.textAdvance) > 0.01 {
            let distance = hypot(
                widest.endpoint.x - widest.origin.x,
                widest.endpoint.y - widest.origin.y
            )
            if distance > 0 { return distance / abs(widest.textAdvance) }
        }
        let first = lines[0].runs[0]
        guard first.declaredSize > 0 else { return 1 }
        return max(first.renderedSize / first.declaredSize, 0.0001)
    }

    /// The baseline step, in text space.
    ///
    /// Measured between real baselines wherever there are two, because that is
    /// what the file actually did. `TL` is only consulted for a paragraph of
    /// one line, which has nothing to measure and might still have to grow.
    private static func leading(
        of lines: [PDFTextLine],
        baseline: (PDFTextLine) -> CGFloat
    ) -> CGFloat {
        var steps: [CGFloat] = []
        for (previous, line) in zip(lines, lines.dropFirst()) {
            let gap = baseline(previous) - baseline(line)
            if gap > 0 { steps.append(gap) }
        }
        if !steps.isEmpty {
            steps.sort()
            return steps[steps.count / 2]
        }

        let first = lines[0].runs[0]
        if first.leading > 0 { return first.leading }
        return first.declaredSize * 1.2
    }

    /// Joins lines into a paragraph, deciding for each break whether the writer
    /// meant it.
    ///
    /// The question is not how short the line looks. It is whether the next
    /// word would have fitted: if it would have, the writer chose to break, and
    /// flattening that break would turn a two-line address into one line the
    /// moment it was committed. If it would not have, the line ended because it
    /// ran out of room, and that break is the wrap's to make again.
    ///
    /// Measuring rather than guessing at a right margin matters most on exactly
    /// the text that is hardest to read: ragged-right prose, where the last
    /// line of one paragraph and a short line inside another look identical
    /// from the edge alone.
    private static func joined(
        _ lines: [PDFTextLine],
        columnLeft: CGFloat,
        columnWidth: CGFloat,
        scale: CGFloat,
        right: (PDFTextLine) -> CGFloat,
        setter: (PDFFontInfo) -> PDFTextSetter?
    ) -> String {
        var text = lines[0].text
        for (previous, line) in zip(lines, lines.dropFirst()) {
            if wrapped(previous, before: line, columnLeft: columnLeft,
                       columnWidth: columnWidth, scale: scale, right: right, setter: setter) {
                if previous.text.hasSuffix("-") {
                    // A word the writer broke across the line. The hyphen stays
                    // — guessing that it was hyphenation rather than a real
                    // hyphen would silently rewrite "well-known" as "wellknown".
                    text += ""
                } else if !previous.text.hasSuffix(" "), !line.text.hasPrefix(" ") {
                    text += " "
                }
            } else {
                text += "\n"
            }
            text += line.text
        }
        return text
    }

    private static func wrapped(
        _ previous: PDFTextLine,
        before line: PDFTextLine,
        columnLeft: CGFloat,
        columnWidth: CGFloat,
        scale: CGFloat,
        right: (PDFTextLine) -> CGFloat,
        setter: (PDFFontInfo) -> PDFTextSetter?
    ) -> Bool {
        let word = line.text.prefix { $0 != " " && $0 != "\t" }
        guard !word.isEmpty else { return false }

        // How much room was left on the line after the last glyph on it.
        let remaining = columnWidth - (right(previous) - columnLeft)
        guard remaining > 0 else { return true }

        // The word is on the page, so how wide it is needs no working out: it
        // runs from where its line starts to where its last letter ends. Only
        // the space in front of it has to be measured, in the font the line
        // above ended in.
        let tail = previous.runs[previous.runs.count - 1]
        let space = setter(tail.font).flatMap {
            PDFReflow.advance(of: " ", setter: $0, size: tail.declaredSize, run: tail)
        } ?? tail.declaredSize * 0.25
        return line.width(ofFirst: word.count) / scale + space > remaining
    }
}
