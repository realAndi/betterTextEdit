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

    /// The first run anything is written over.
    var anchor: PDFTextRun
    /// The lines that are not where they were, or not as they were. A line that
    /// came out the way the page has it isn't among them, and isn't touched.
    var placements: [Placement]
    /// What draws them: each stretch in the operator of the run it is set like,
    /// so that everything the page set up for that run is still in force.
    var pieces: [PDFTextPiece]
    /// Runs blanked because nothing of theirs is left, or what is left is drawn
    /// by another.
    var emptied: [PDFTextRun]
    /// The layout they came out of, for whatever else has to follow the words.
    var setter: PDFParagraphSetter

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
    /// The same paragraph with everything it was set in, for one that was
    /// already in the document. Drawn in place of `lines`, which has room for
    /// one font, one size and one colour.
    var pieces: [PDFTextPiece] = []
    var setter: PDFParagraphSetter?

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
        try plan(for: block, styled: styled(
            block, saying: replacement, font: font, reusing: reusing, size: size, color: color
        ), frame: frame)
    }

    /// The same, for text that says what each character of it is set like.
    static func plan(
        for block: PDFTextBlock,
        styled: PDFStyledText,
        frame: PDFTextFrame? = nil,
        fallback: PDFFontFallback = .none
    ) throws -> PDFReflowPlan? {
        let setter = try PDFParagraphSetter(styled, in: block, frame: frame, fallback: fallback)
        return plan(from: setter)
    }

    private static func plan(from setter: PDFParagraphSetter) -> PDFReflowPlan? {
        let (pieces, emptied) = setter.pieces()
        guard let anchor = pieces.first?.run ?? emptied.first else { return nil }
        return PDFReflowPlan(
            anchor: anchor,
            placements: setter.lines.filter { !$0.isUntouched }.map {
                .init(text: setter.text(of: $0), lineMatrix: setter.matrix(of: $0))
            },
            pieces: pieces,
            emptied: emptied,
            setter: setter,
            overflow: max(0, setter.lines.count - setter.block.lines.count),
            escapes: pieces.contains { escapes($0, from: setter.block) }
        )
    }

    /// The paragraph saying something else, set the way it was or the way it
    /// was asked to be. `size` is what a `Tf` states, as the block states it.
    static func styled(
        _ block: PDFTextBlock,
        saying replacement: String,
        font: PDFFontEmbedder.Choice? = nil,
        reusing: PDFFontInfo? = nil,
        size: CGFloat? = nil,
        color: PDFColor? = nil
    ) -> PDFStyledText {
        var styled = PDFStyledText(block)
        if replacement != block.text { styled = styled.retyped(as: replacement) }
        styled.restyle(
            styled.elements.indices, of: block, font: font, reusing: reusing,
            size: size.map { $0 * block.sizeRatio }, color: color,
            among: font == nil ? [] : PDFFontEmbedder.availableFonts()
        )
        return styled
    }

    /// Whether a stretch would be drawn outside what its run is confined to.
    ///
    /// Measured where the text actually goes rather than from the frame, since
    /// a rewrap can push the last line further down than the frame's height
    /// suggested. Where the paragraph already stood counts as inside: writers
    /// clip tightly, a font's full height is more than its letters use, and
    /// text that was being drawn there goes on being drawn there.
    private static func escapes(_ piece: PDFTextPiece, from block: PDFTextBlock) -> Bool {
        guard let confine = piece.run.containerBounds else { return false }
        let face = piece.reusing ?? piece.run.font
        let bottom = piece.origin.y + face.descent * piece.renderedSize
        let line = CGRect(
            x: piece.origin.x, y: bottom, width: max(0, piece.width),
            height: (face.ascent - face.descent) * piece.renderedSize
        )
        return !confine.union(piece.run.bounds).insetBy(dx: -0.5, dy: -0.5).contains(line)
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
        frame(
            for: block,
            styled: styled(block, saying: replacement, font: font, reusing: reusing, size: size),
            dragged: dragged, among: blocks, on: page
        )
    }

    static func frame(
        for block: PDFTextBlock,
        styled: PDFStyledText,
        dragged: PDFTextFrame? = nil,
        among blocks: [PDFTextBlock],
        on page: CGRect,
        fallback: PDFFontFallback = .none
    ) -> PDFTextFrame? {
        let spaced = releaded(dragged, of: block, for: styled)
        if let centred = recentred(spaced, of: block, for: styled, on: page, fallback: fallback) { return centred }
        return widened(spaced, of: block, typing: styled, among: blocks, on: page, fallback: fallback) ?? spaced
    }

    /// Lines set further apart, or closer, with text that is all being made
    /// bigger or smaller. Kept at the old distance, a paragraph made half as
    /// big again is set on top of itself.
    private static func releaded(
        _ frame: PDFTextFrame?, of block: PDFTextBlock, for styled: PDFStyledText
    ) -> PDFTextFrame? {
        let wanted = frame ?? block.frame
        guard abs(wanted.leading - block.frame.leading) < 0.01, block.renderedSize > 0 else { return frame }
        let runs = block.allRuns
        var smallest = CGFloat.greatestFiniteMagnitude
        for element in styled.elements where !element.character.isWhitespace {
            guard let size = element.change.size, runs[element.run].renderedSize > 0 else { return frame }
            smallest = min(smallest, size / runs[element.run].renderedSize)
        }
        guard smallest < .greatestFiniteMagnitude, abs(smallest - 1) > 0.001 else { return frame }
        var out = wanted
        out.leading *= smallest
        return out
    }

    /// A title in the middle of the page, kept there as it gets longer or
    /// shorter.
    ///
    /// One line says nothing about how it is aligned, and is taken for flush
    /// left. A name across the top of a résumé is the exception anybody would
    /// see: it stood exactly halfway across, and grown from its left edge it no
    /// longer does. Halfway to within half a point is not somewhere a line ends
    /// up by accident, unless it is so wide that it starts at the margin.
    private static func recentred(
        _ frame: PDFTextFrame?, of block: PDFTextBlock, for styled: PDFStyledText,
        on page: CGRect, fallback: PDFFontFallback
    ) -> PDFTextFrame? {
        guard !block.isMultiline, block.alignment == .left, abs(block.anchor.angle) < 0.02,
              abs(block.lines[0].penCentre - page.midX) < 0.5, block.penRight - block.penLeft < page.width * 0.7,
              !styled.elements.contains(where: { $0.character.isNewline })
        else { return nil }
        var out = frame ?? block.frame
        guard out.alignment == .left, abs(out.width - block.frame.width) < 0.01,
              abs(out.origin.x - block.frame.origin.x) < 0.01,
              let setter = try? PDFParagraphSetter(styled, in: block, frame: nil, fallback: fallback)
        else { return nil }
        let width = setter.naturalWidth * block.scale
        // Past the margins it has to wrap, which is the column's business.
        guard abs(width - out.width) > 0.02, width < page.width - 72 else { return nil }
        out.origin.x -= (width - out.width) / 2
        out.width = width + 0.05
        return out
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
    private static func widened(
        _ frame: PDFTextFrame?,
        of block: PDFTextBlock,
        typing styled: PDFStyledText,
        among blocks: [PDFTextBlock],
        on page: CGRect,
        fallback: PDFFontFallback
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

        // Measured the way it will be set, so what is still on the page counts
        // for the width it has there and only what was typed is worked out.
        guard let setter = try? PDFParagraphSetter(styled, in: block, frame: nil, fallback: fallback),
              setter.naturalWidth > wanted.width / block.scale + slack
        else { return nil }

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
            case .left, .justified:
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
        if replacement.isEmpty, !block.text.isEmpty { return deletion(of: block) }
        return try change(for: block, styled: styled(
            block, saying: replacement, font: font, reusing: reusing, size: size, color: color
        ), frame: frame)
    }

    static func change(
        for block: PDFTextBlock,
        styled: PDFStyledText,
        frame: PDFTextFrame? = nil,
        fallback: PDFFontFallback = .none
    ) throws -> PDFTextChange? {
        // A paragraph retyped to nothing is a paragraph deleted, and the two
        // are better one thing than two that happen to agree: a rewrite reaches
        // the same page by wrapping an empty string into a line, placing that
        // line, and setting it in a font — none of which a deletion has to be
        // right about.
        if styled.elements.isEmpty, !block.text.isEmpty { return deletion(of: block) }

        let setter = try PDFParagraphSetter(styled, in: block, frame: frame, fallback: fallback)
        guard let plan = plan(from: setter) else { return nil }
        guard plan.escapes else { return .rewrite(plan) }

        return .promote(PDFInsertionPlan(
            lines: setter.lines.map {
                .init(text: setter.text(of: $0), origin: CGPoint(x: $0.x, y: $0.y).applying(block.textToPage))
            },
            size: block.renderedSize, color: block.color,
            reusing: block.font, reusingFrom: block.container,
            replacing: block.allRuns,
            pieces: setter.pieces(everything: true).drawn,
            setter: setter
        ))
    }

    /// Where a line starts, relative to the body's left edge, when the
    /// paragraph is not left-aligned.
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
        case .left, .justified: 0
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
