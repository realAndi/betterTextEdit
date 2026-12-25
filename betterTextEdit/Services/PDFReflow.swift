import CoreGraphics
import Foundation

/// A rewrapped paragraph, worked out down to the matrix each line goes at.
///
/// Kept apart from the writing on purpose. Deciding where the lines break and
/// where they land is arithmetic that can be checked; turning that into
/// operators is byte work that can't. Everything the rewriter needs to know is
/// settled here, so the rewriter only has to spell it out.
struct PDFReflowPlan {
    struct Placement {
        var text: String
        /// The line matrix this line is set from — absolute, so nothing about
        /// it depends on what the operators before it happened to leave behind.
        var lineMatrix: CGAffineTransform
    }

    /// The run whose bytes are replaced by the whole paragraph.
    var anchor: PDFTextRun
    var placements: [Placement]
    /// Runs blanked because their text moved into the placements.
    var emptied: [PDFTextRun]

    var font: PDFFontEmbedder.Choice?
    /// Another of the file's own faces to set the paragraph in, in place of
    /// embedding an installed one. Its resource is already named where these
    /// operators are, so the file grows by nothing at all.
    var reusing: PDFFontInfo?
    var size: CGFloat?
    var color: PDFColor?

    /// Lines the paragraph gained past where it used to end. They land below
    /// the block, over whatever was already there.
    var overflow: Int

    /// Whether any of this would be drawn outside what the paragraph's own
    /// container confines it to — a form XObject's `/BBox`, most often.
    ///
    /// Not a rounding concern and not cosmetic. Text past that edge is written
    /// into the file, spelled correctly, and never drawn: the page renders as
    /// though the paragraph had been deleted. Since macOS puts every page it
    /// prints inside a form, this is the ordinary case on a large share of real
    /// documents rather than an exotic one, and it is the reason a move has to
    /// be able to refuse.
    var escapes: Bool

    /// The one case that needs no repositioning at all: a single line, still on
    /// its own baseline. Worth knowing, because it can then be written the way
    /// it always was — as a replacement for one operator, touching nothing else.
    var isInPlace: Bool
}

/// A paragraph the page draws itself, rather than one spliced into an operator
/// that was already there.
///
/// Two things arrive as this. Text somebody typed that the document never had,
/// which has no operator to replace because there is nothing to replace. And a
/// paragraph moved out of the form it was drawn through: its operators are
/// still in that form, a form's `/BBox` clips whatever is drawn through it, and
/// so the only way for it to be seen at its new position is for the page to
/// draw it instead.
///
/// Everything here is in page coordinates and points. An appended stream starts
/// under the identity, so there is no text space to reproduce — which makes
/// this the simpler of the two ways to put words on a page, not the harder one.
/// What it does start in is whatever text state the page's own content left
/// behind, which the writer states over rather than the plan working around.
struct PDFInsertionPlan {
    struct Line {
        var text: String
        /// Where the pen starts, in page space.
        var origin: CGPoint
    }

    var lines: [Line]
    /// The size the glyphs come out at on the page.
    var size: CGFloat
    var color: PDFColor

    /// The face to set it in: one to embed, or one the file already carries.
    var font: PDFFontEmbedder.Choice?
    var reusing: PDFFontInfo?
    /// Where that font's resources live, so it can be carried to the page if
    /// the page cannot already name it.
    var reusingFrom: PDFContentContainer?
    /// The page those resources belong to, when it is not the page being drawn
    /// on. A paragraph moved between pages leaves its font behind: the name in
    /// its operators is resolved against the resources of the page it came
    /// from, and means nothing, or something else, on the page it lands on.
    var reusingFromPage: Int?

    /// Runs to blank because their text has moved here. Empty for text that is
    /// new to the document.
    var replacing: [PDFTextRun]

    var isEmpty: Bool { lines.allSatisfy { $0.text.isEmpty } }
}

/// What a change to a paragraph turns out to be.
enum PDFTextChange {
    /// Rewrite it where it stands.
    case rewrite(PDFReflowPlan)
    /// Draw it from the page instead, because where it is going is somewhere
    /// its own container would not have let it be seen.
    case promote(PDFInsertionPlan)
    /// Take it off the page: every run it was drawn by blanked, and nothing
    /// put where they stood.
    case delete([PDFTextRun])
}

/// The three things that make a run of glyphs wider than its glyphs are.
///
/// Read off the run being rewritten when there is one, and all at their neutral
/// values when there is not — text being added to a page has no operator behind
/// it to inherit spacing from.
struct PDFTextSpacing {
    var character: CGFloat = 0
    var word: CGFloat = 0
    var horizontalScale: CGFloat = 1

    static let none = PDFTextSpacing()

    init(character: CGFloat = 0, word: CGFloat = 0, horizontalScale: CGFloat = 1) {
        self.character = character
        self.word = word
        self.horizontalScale = horizontalScale
    }

    init(_ run: PDFTextRun) {
        character = run.characterSpacing
        word = run.wordSpacing
        horizontalScale = run.horizontalScale
    }
}

/// Rewraps a paragraph and works out where each line goes.
enum PDFReflow {
    /// How much a line may exceed the column before it breaks. Widths are
    /// summed in thousandths and the total is compared against a width derived
    /// from positions on the page, so the two agree to a fraction of a unit but
    /// not exactly; without a little slack the last word of a line that fitted
    /// perfectly well originally would be pushed onto the next one.
    private static let slack: CGFloat = 0.01

    // MARK: - Planning

    /// Works out what has to change to make the block say something else, or
    /// sit somewhere else, or both.
    ///
    /// Nil means nothing does — the text came back the way it went in, the
    /// frame is where it always was, and the rewrap produced exactly the lines
    /// already on the page.
    static func plan(
        for block: PDFTextBlock,
        replacement: String,
        frame: PDFTextFrame? = nil,
        font: PDFFontEmbedder.Choice?,
        reusing: PDFFontInfo? = nil,
        size: CGFloat?,
        color: PDFColor?
    ) throws -> PDFReflowPlan? {
        let wanted = frame ?? block.frame
        let moved = !wanted.matches(block.frame)
        let resized = abs(wanted.width - block.frame.width) > 0.01

        // The face everything below is measured and set in: the paragraph's
        // own unless another of the file's was picked in its place.
        let face = reusing ?? block.font

        let restyled = font != nil
            || reusing != nil
            || size.map { abs($0 - block.declaredSize) > 0.0001 } ?? false
            || color.map { $0 != block.color } ?? false
        guard restyled || moved || replacement != block.text else { return nil }

        guard let setter = PDFTextSetter(font: font, original: face) else {
            throw PDFTextRewriter.RewriteError.unsupportedFont(font?.displayName ?? face.baseFont)
        }

        let target = size ?? block.declaredSize
        let anchor = block.anchor

        // The frame arrives in page units and the wrap works in text space, so
        // it comes back through the paragraph's own scale on the way in.
        let columnWidth = wanted.width / block.scale
        let leading = wanted.leading / block.verticalScale
        let indent = wanted.firstLineIndent / block.scale

        // A paragraph of one line has no column to wrap to. Its own width is
        // just how long that text happened to be, not how much room it had, so
        // breaking at it would fold a heading with half the page to its right
        // onto a second line. Only a line break the user actually typed splits
        // it — unless the width has been set deliberately, which is someone
        // saying how wide they want it.
        let column = block.isMultiline || resized ? columnWidth : .greatestFiniteMagnitude

        guard let wrapped = wrap(
            replacement, setter: setter, size: target, run: anchor,
            columnWidth: column, firstLineIndent: indent
        ) else {
            throw PDFTextRewriter.RewriteError.cannotEncode(replacement, font: setter.displayName)
        }

        // Lines at the top that rewrapped to exactly what is already on the
        // page are left alone — not rewritten identically, but not touched at
        // all. Editing the last line of a paragraph then costs one line, and
        // the kerning the writer chose survives everywhere above it.
        //
        // Compared without trailing space, because a reconstructed line often
        // has one — a gap the writer positioned rather than spaced, put back by
        // the line reader — and a rewrap never emits one.
        //
        // None of it applies to a paragraph that has moved: every line of it is
        // going somewhere new, however little its text changed.
        let existing = block.lines.map { trimmed($0.text) }
        var anchorIndex = 0
        if !restyled, !moved {
            while anchorIndex < min(existing.count, wrapped.count),
                  existing[anchorIndex] == trimmed(wrapped[anchorIndex]) {
                anchorIndex += 1
            }
            guard anchorIndex < wrapped.count || anchorIndex < existing.count else { return nil }
            // Every line matched and the counts agree: the paragraph is
            // unchanged however different the typing looked.
            if anchorIndex == wrapped.count, anchorIndex == existing.count { return nil }
            // The prefix can't run past the lines that exist to anchor on.
            anchorIndex = min(anchorIndex, existing.count - 1)
        }

        let anchorLine = block.lines[anchorIndex]
        let anchorRun = anchorLine.runs[0]

        // Where the paragraph is set from. Left where it was found unless a
        // frame asked for somewhere else, in which case the pen is placed at
        // the point that frame named and the matrix is otherwise untouched —
        // same size, same angle.
        let base = moved
            ? block.lineMatrix(placingPenAt: wanted.origin, like: anchorRun)
            : anchorRun.lineMatrix

        // Where the body's left edge sits relative to the matrix the lines are
        // set from. A moved paragraph is set from its body edge, because that
        // is what its frame named; one staying put is set from the anchor
        // line's own pen, which may be indented away from the body.
        let bodyOffset = moved
            ? 0
            : -(block.textSpaceLeft(of: anchorLine) - block.columnLeft)

        var placements: [PDFReflowPlan.Placement] = []
        for (offset, text) in wrapped[anchorIndex...].enumerated() {
            let line = anchorIndex + offset
            let fromBody: CGFloat = switch wanted.alignment {
            case .left: line == 0 ? indent : 0
            case .centred, .right:
                try alignedOffset(
                    text, setter: setter, size: target, run: anchorRun,
                    columnWidth: columnWidth, alignment: wanted.alignment
                )
            }

            // A paragraph staying where it is must not have its anchor line
            // shift by a rounding error, so that one is an exact zero rather
            // than two measured numbers that ought to cancel.
            let settled = !moved && offset == 0 && wanted.alignment == .left
            let dx = settled ? 0 : bodyOffset + fromBody
            let dy = -leading * CGFloat(offset)
            placements.append(.init(
                text: String(text),
                lineMatrix: CGAffineTransform(translationX: dx, y: dy).concatenating(base)
            ))
        }

        // Whether any of it would land outside what the container allows.
        //
        // Measured from the placements rather than from the frame, because the
        // frame says where the text was *sent* and the placements say where it
        // actually goes — a rewrap can push the last line further down than the
        // frame's own height suggested.
        var escapes = false
        if let confine = anchorRun.containerBounds {
            let ascent = face.ascent * target * block.verticalScale
            let descent = face.descent * target * block.verticalScale
            for placement in placements {
                let matrix = placement.lineMatrix.concatenating(anchorRun.ctm)
                let pen = CGPoint(x: matrix.tx, y: matrix.ty)
                guard let width = advance(of: placement.text, setter: setter, size: target, run: anchorRun)
                else { continue }
                let line = CGRect(
                    x: pen.x,
                    y: pen.y + descent,
                    width: width * block.scale,
                    height: (ascent - descent)
                )
                if !confine.insetBy(dx: -0.5, dy: -0.5).contains(line) { escapes = true; break }
            }
        }

        let emptied = block.lines[anchorIndex...]
            .flatMap(\.runs)
            .filter { $0.id != anchorRun.id }

        let inPlace = !moved
            && placements.count == 1
            && wanted.alignment == .left
            && anchorIndex == 0
            && block.lines.count == 1

        return PDFReflowPlan(
            anchor: anchorRun,
            placements: placements,
            emptied: emptied,
            font: font,
            reusing: reusing,
            size: size,
            color: color,
            overflow: max(0, wrapped.count - block.lines.count),
            escapes: escapes,
            isInPlace: inPlace
        )
    }

    // MARK: - The column a single line was never given

    /// The frame a paragraph is committed with: the one a drag handed in, or
    /// the column inferred for a line of one that has just outgrown itself.
    ///
    /// One door for that question rather than two, because two answers to it
    /// are a disagreement between what the field on the page shows and what the
    /// file gets — the preview lays the text out in this, and the commit writes
    /// it into this.
    static func frame(
        for block: PDFTextBlock,
        typing replacement: String,
        dragged: PDFTextFrame? = nil,
        among blocks: [PDFTextBlock],
        on page: CGRect,
        font: PDFFontEmbedder.Choice? = nil,
        reusing: PDFFontInfo? = nil,
        size: CGFloat? = nil
    ) -> PDFTextFrame? {
        widened(
            dragged, of: block, typing: replacement, among: blocks, on: page,
            font: font, reusing: reusing, size: size
        ) ?? dragged
    }

    /// The frame a paragraph of one line has to be committed with before a
    /// longer sentence can be typed into it.
    ///
    /// Nil wherever the question does not arise, which is nearly always. A
    /// paragraph of more than one line was wrapped to a real column and says so
    /// itself. A width somebody dragged out is an answer already, and nothing
    /// read off the page may overrule it. And text that still fits the line it
    /// is on needs no room made for it — which is what keeps retyping a
    /// paragraph into itself a no-op, since a frame widened underneath the user
    /// is a move, and a move is a revision written for a change nobody made.
    static func widened(
        _ frame: PDFTextFrame?,
        of block: PDFTextBlock,
        typing replacement: String,
        among blocks: [PDFTextBlock],
        on page: CGRect,
        font: PDFFontEmbedder.Choice? = nil,
        reusing: PDFFontInfo? = nil,
        size: CGFloat? = nil
    ) -> PDFTextFrame? {
        guard !block.isMultiline else { return nil }
        // Text on its side has no width across the page to infer: every
        // distance the inference measures runs along the page's own x axis,
        // which is not where a turned baseline runs.
        guard abs(block.anchor.angle) < 0.02 else { return nil }

        let wanted = frame ?? block.frame
        guard abs(wanted.width - block.frame.width) < 0.01 else { return nil }

        // A line being re-aligned needs the column for a different reason, and
        // needs the whole of it. An alignment is measured against the column's
        // edges, and a line centred inside its own width is centred exactly
        // where it already was — so the bar would have promised a change and
        // written a revision that moved nothing. A paragraph of one line always
        // reads as `.left`, so a frame naming anything else is the bar asking
        // for a change rather than the page stating one.
        if wanted.alignment != block.alignment {
            let column = wanted.spanning(columnOf: block, among: blocks, on: page)
            return column.matches(wanted) ? nil : column
        }

        let face = reusing ?? block.font
        guard let setter = PDFTextSetter(font: font, original: face) else { return nil }
        let target = size ?? block.declaredSize

        // Both sides measured the same way rather than the replacement against
        // a width taken off the page: the page's width includes the per-pair
        // kerning the original writer chose, which no sum of font metrics
        // reproduces, and comparing across the two would find a paragraph
        // retyped into itself a fraction wider than itself.
        guard let already = advance(of: block.text, setter: setter, size: target, run: block.anchor)
        else { return nil }
        var longest: CGFloat = 0
        for line in replacement.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let width = advance(of: line, setter: setter, size: target, run: block.anchor)
            else { return nil }
            longest = max(longest, width)
        }
        guard longest > max(already, wanted.width / block.scale) + slack else { return nil }

        let column = wanted.widened(toColumnOf: block, among: blocks, on: page)
        return column.matches(wanted) ? nil : column
    }

    // MARK: - Text the page draws itself

    /// Lays out a paragraph in page coordinates, for a stream that will be
    /// appended rather than spliced.
    ///
    /// Nil when there is nothing to draw. Throws when the face cannot say what
    /// was typed, which is the same refusal a rewrite makes and for the same
    /// reason.
    static func insertion(
        text: String,
        frame: PDFTextFrame,
        size: CGFloat,
        color: PDFColor = .black,
        font: PDFFontEmbedder.Choice?,
        reusing: PDFFontInfo? = nil,
        reusingFrom: PDFContentContainer? = nil,
        reusingFromPage: Int? = nil,
        replacing: [PDFTextRun] = []
    ) throws -> PDFInsertionPlan? {
        // Nothing anyone would see: a box closed without a word typed into it,
        // or with nothing but spaces. There is no revision to write for that,
        // and writing one anyway would put a step on the undo stack for a
        // change nobody can point at.
        guard size > 0, text.contains(where: { !$0.isWhitespace }) else { return nil }

        let original = reusing ?? PDFFontInfo()
        guard let setter = PDFTextSetter(font: font, original: original) else {
            throw PDFTextRewriter.RewriteError.unsupportedFont(font?.displayName ?? original.baseFont)
        }

        guard let wrapped = wrap(
            text, setter: setter, size: size, spacing: .none,
            columnWidth: frame.width > 0 ? frame.width : .greatestFiniteMagnitude,
            firstLineIndent: max(0, frame.firstLineIndent)
        ) else {
            throw PDFTextRewriter.RewriteError.cannotEncode(text, font: setter.displayName)
        }

        var lines: [PDFInsertionPlan.Line] = []
        for (index, line) in wrapped.enumerated() {
            let offset: CGFloat = switch frame.alignment {
            case .left:
                index == 0 ? frame.firstLineIndent : 0
            case .centred, .right:
                try alignedOffset(
                    line, setter: setter, size: size, spacing: .none,
                    columnWidth: frame.width, alignment: frame.alignment
                )
            }
            lines.append(.init(
                text: line,
                origin: CGPoint(
                    x: frame.origin.x + offset,
                    y: frame.origin.y - frame.leading * CGFloat(index)
                )
            ))
        }

        guard !lines.isEmpty else { return nil }
        return PDFInsertionPlan(
            lines: lines, size: size, color: color, font: font,
            reusing: reusing, reusingFrom: reusingFrom,
            reusingFromPage: reusingFromPage, replacing: replacing
        )
    }

    /// Taking a paragraph off the page.
    ///
    /// Nothing is wrapped, measured, or set in any font, because there is no
    /// replacement to set: every run the paragraph was drawn by is blanked
    /// where it stands. Every other edit has to be able to *say* what it puts
    /// there, and a subsetted font that states no mapping back from its own
    /// codes can say nothing at all — which is what leaves this as the one edit
    /// nearly every document can take.
    ///
    /// Nil for a paragraph no run drew, which the reader cannot produce and
    /// which there would be nothing to write a revision for.
    static func deletion(of block: PDFTextBlock) -> PDFTextChange? {
        let runs = block.allRuns
        return runs.isEmpty ? nil : .delete(runs)
    }

    /// The change a paragraph needs: rewritten where it is, or lifted onto the
    /// page because where it is going is outside what its container draws.
    static func change(
        for block: PDFTextBlock,
        replacement: String,
        frame: PDFTextFrame? = nil,
        font: PDFFontEmbedder.Choice?,
        reusing: PDFFontInfo? = nil,
        size: CGFloat?,
        color: PDFColor?
    ) throws -> PDFTextChange? {
        // A paragraph retyped to nothing is a paragraph deleted, and the two
        // are better one thing than two that happen to agree: a rewrite reaches
        // the same page by wrapping an empty string into a line, placing that
        // line, and setting it in a font — none of which a deletion has to be
        // right about.
        if replacement.isEmpty, !block.text.isEmpty { return deletion(of: block) }

        guard let plan = try plan(
            for: block, replacement: replacement, frame: frame,
            font: font, reusing: reusing, size: size, color: color
        ) else { return nil }

        guard plan.escapes else { return .rewrite(plan) }

        // The size a rewrite states is the one the file declares, which is
        // often 1 with the real size carried in the text matrix. An appended
        // stream has no such matrix, so it wants the size on the page.
        let declared = size ?? block.declaredSize
        guard let promoted = try insertion(
            text: replacement,
            frame: frame ?? block.frame,
            size: declared * block.sizeRatio,
            color: color ?? block.color,
            font: font,
            reusing: font == nil ? (reusing ?? block.font) : nil,
            reusingFrom: block.container,
            replacing: block.lines.flatMap(\.runs)
        ) else { return .rewrite(plan) }

        return .promote(promoted)
    }

    /// Where a line starts, relative to the body's left edge, when the
    /// paragraph is not left-aligned.
    private static func alignedOffset(
        _ text: some StringProtocol,
        setter: PDFTextSetter,
        size: CGFloat,
        run: PDFTextRun,
        columnWidth: CGFloat,
        alignment: PDFTextBlock.Alignment
    ) throws -> CGFloat {
        try alignedOffset(
            text, setter: setter, size: size, spacing: PDFTextSpacing(run),
            columnWidth: columnWidth, alignment: alignment
        )
    }

    private static func alignedOffset(
        _ text: some StringProtocol,
        setter: PDFTextSetter,
        size: CGFloat,
        spacing: PDFTextSpacing,
        columnWidth: CGFloat,
        alignment: PDFTextBlock.Alignment
    ) throws -> CGFloat {
        guard let width = advance(of: text, setter: setter, size: size, spacing: spacing) else {
            throw PDFTextRewriter.RewriteError.cannotEncode(String(text), font: setter.displayName)
        }
        return switch alignment {
        case .centred: (columnWidth - width) / 2
        case .right: columnWidth - width
        case .left: 0
        }
    }

    private static func trimmed(_ text: String) -> String {
        var out = text
        while out.hasSuffix(" ") || out.hasSuffix("\t") { out.removeLast() }
        return out
    }

    // MARK: - Wrapping

    /// Breaks text into lines that fit the column.
    ///
    /// Greedy, which is what every word processor that isn't TeX does, and what
    /// produced the lines already on the page — so an unedited paragraph
    /// rewraps to the lines it already has, and nothing is rewritten.
    ///
    /// Nil when the face has no glyph for something typed. Better to say so
    /// than to break the line around a character that will never be drawn.
    static func wrap(
        _ text: String,
        setter: PDFTextSetter,
        size: CGFloat,
        run: PDFTextRun,
        columnWidth: CGFloat,
        firstLineIndent: CGFloat
    ) -> [String]? {
        wrap(text, setter: setter, size: size, spacing: PDFTextSpacing(run),
             columnWidth: columnWidth, firstLineIndent: firstLineIndent)
    }

    static func wrap(
        _ text: String,
        setter: PDFTextSetter,
        size: CGFloat,
        spacing: PDFTextSpacing,
        columnWidth: CGFloat,
        firstLineIndent: CGFloat
    ) -> [String]? {
        var lines: [String] = []

        // Breaks the user typed are kept whatever the column says.
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let indent = lines.isEmpty ? max(0, firstLineIndent) : 0
            guard let wrapped = wrapParagraph(
                paragraph, setter: setter, size: size, spacing: spacing,
                columnWidth: columnWidth, firstLineIndent: indent
            ) else { return nil }
            lines.append(contentsOf: wrapped)
        }

        return lines.isEmpty ? [""] : lines
    }

    private static func wrapParagraph(
        _ paragraph: Substring,
        setter: PDFTextSetter,
        size: CGFloat,
        spacing: PDFTextSpacing,
        columnWidth: CGFloat,
        firstLineIndent: CGFloat
    ) -> [String]? {
        guard !paragraph.isEmpty else { return [""] }
        guard columnWidth > 0 else { return [String(paragraph)] }

        var lines: [String] = []
        var current = ""
        var used: CGFloat = 0
        var available = columnWidth - firstLineIndent

        for token in tokenize(paragraph) {
            let word = token.drop { $0 == " " || $0 == "\t" }

            if current.isEmpty {
                // A line always takes its first word, however long it is. The
                // alternative is an empty line followed by the same problem.
                guard let width = advance(of: word, setter: setter, size: size, spacing: spacing)
                else { return nil }
                current = String(word)
                used = width
                continue
            }

            guard let width = advance(of: token, setter: setter, size: size, spacing: spacing)
            else { return nil }

            if used + width <= available + slack {
                current += token
                used += width
            } else {
                lines.append(current)
                available = columnWidth
                guard let wordWidth = advance(of: word, setter: setter, size: size, spacing: spacing)
                else { return nil }
                current = String(word)
                used = wordWidth
            }
        }

        lines.append(current)
        return lines
    }

    /// Splits a paragraph at every point a line may break, keeping the
    /// whitespace with the word that follows it — so a line never ends in a
    /// space it would have to be trimmed of, and joining the tokens back up
    /// reproduces the paragraph exactly.
    ///
    /// A hyphen is a break opportunity too. Without it a word the original
    /// writer split across two lines comes back as one long token that then
    /// overhangs the column.
    private static func tokenize(_ paragraph: Substring) -> [Substring] {
        var tokens: [Substring] = []
        var start = paragraph.startIndex
        var index = paragraph.startIndex
        var inWord = false

        while index < paragraph.endIndex {
            let character = paragraph[index]
            if character == " " || character == "\t" {
                if inWord {
                    tokens.append(paragraph[start ..< index])
                    start = index
                    inWord = false
                }
                index = paragraph.index(after: index)
            } else {
                inWord = true
                index = paragraph.index(after: index)
                if character == "-" {
                    tokens.append(paragraph[start ..< index])
                    start = index
                    inWord = false
                }
            }
        }

        if start < paragraph.endIndex { tokens.append(paragraph[start...]) }
        return tokens
    }

    // MARK: - Measuring

    /// The advance a stretch of text produces, in text space — the same sum the
    /// reader accumulates and the same one the rewriter puts back, so a line
    /// measured here occupies exactly the width it is written at.
    static func advance(
        of text: some StringProtocol,
        setter: PDFTextSetter,
        size: CGFloat,
        spacing: PDFTextSpacing
    ) -> CGFloat? {
        guard let metrics = setter.metrics(of: text) else { return nil }
        return (metrics.width / 1000 * size
            + spacing.character * CGFloat(metrics.glyphCount)
            + spacing.word * CGFloat(metrics.wordSpaces)) * spacing.horizontalScale
    }

    /// The same, for a run that already exists and carries its own spacing.
    static func advance(
        of text: some StringProtocol,
        setter: PDFTextSetter,
        size: CGFloat,
        run: PDFTextRun
    ) -> CGFloat? {
        advance(of: text, setter: setter, size: size, spacing: PDFTextSpacing(run))
    }
}
