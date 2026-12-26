import CoreGraphics
import CoreText
import Foundation

/// A stretch of glyphs to be drawn by one of the paragraph's own operators.
///
/// Written where the run it is set like was written, in whatever state the page
/// had set up there. So what it looks like is not described here, only what is
/// different: a font, a size or a colour, when one was asked for.
struct PDFTextPiece {
    struct Glyph {
        var codes: Data
        /// Where its pen starts, measured from the start of the piece, in the
        /// run's own text space.
        var offset: CGFloat
        /// How far showing it moves the pen, in the same.
        var advance: CGFloat
    }

    /// The run whose operator draws it.
    var run: PDFTextRun
    var text: String
    var glyphs: [Glyph]
    /// The line matrix that puts the pen at its start, under the run's `ctm`.
    var matrix: CGAffineTransform
    /// Where that is on the page.
    var origin: CGPoint
    /// Page units from the start of the first glyph to the end of the last.
    var width: CGFloat

    var font: PDFFontEmbedder.Choice?
    var emphasis = PDFFontEmbedder.Emphasis.none
    /// Glyphs and what they stand for, for a face being embedded.
    var mapping: [CGGlyph: String] = [:]
    var reusing: PDFFontInfo?
    /// As a `Tf` would state it.
    var size: CGFloat
    var rise: CGFloat
    var color: PDFColor?

    /// How far that is from where the pen is when the run's operator is
    /// reached, for a piece that starts where the run did: nothing, unless the
    /// operator opened by moving the pen. Nil for one that starts elsewhere.
    var lead: CGFloat?

    /// The size its glyphs come out at.
    var renderedSize: CGFloat {
        run.declaredSize != 0 ? run.renderedSize * size / run.declaredSize : run.renderedSize
    }
}

/// Which faces may stand in for a character the paragraph's own font has no
/// glyph for. Empty, it stands for no substitution at all.
struct PDFFontFallback {
    /// The document's other fonts, where the paragraph's operators can name
    /// them. The same face is often in a file twice, each half with letters the
    /// other lacks.
    var inDocument: [PDFFontInfo] = []
    var installed: [PDFFontEmbedder.Choice] = []

    static let none = PDFFontFallback()

    init(inDocument: [PDFFontInfo] = [], installed: [PDFFontEmbedder.Choice] = []) {
        self.inDocument = inDocument
        self.installed = installed
    }

    /// Everything that could stand in for a paragraph's own fonts: what the
    /// page's operators can already name, then what can be embedded.
    init(for block: PDFTextBlock, in model: PDFPageText) {
        // Out of a dictionary, so put in an order that is the same twice.
        inDocument = (model.fonts[block.container] ?? [:]).values.sorted { $0.resourceName < $1.resourceName }
        installed = PDFFontEmbedder.availableFonts()
    }
}

/// Lays a paragraph out, letting every character keep what it is set in.
///
/// The characters that were already on the page are placed by where the page
/// had them, not by what their font says their widths are. The two differ by
/// everything a typesetter does on purpose: kerning, tracking, a justified
/// line's wider spaces, a tab. Measuring them again would lose all of it, so
/// only what was typed is measured.
struct PDFParagraphSetter {
    struct Line {
        /// Everything on it, spaces at the end included.
        var atoms: Range<Int>
        /// The same without them.
        var ink: Range<Int>
        /// Whether it begins after a break somebody meant.
        var isFirst: Bool
        /// Whether it ends at one.
        var isLast: Bool
        /// Which of the paragraph's lines says exactly the same.
        var original: Int?
        /// Where its pen starts, in the paragraph's text space.
        var x: CGFloat = 0
        var y: CGFloat = 0
        /// Whether it is where it was and as it was, and so isn't written.
        var isUntouched = false
    }

    /// The smallest thing that moves as one: a letter, a ligature, a space.
    struct Atom {
        enum Kind { case ink, space, newline }
        var kind: Kind
        var text: String
        var run: Int
        var change = PDFStyleChange()
        /// Which characters of the original it is. Nil for something typed.
        var sources: Range<Int>?
        var line: Int?
        /// Where it was on the page, for something that was drawn there.
        var from: CGFloat?
        var to: CGFloat?
        /// How much bigger it is being made.
        var factor: CGFloat = 1
        /// How far the pen moves for it when nothing on the page says.
        var advance: CGFloat
        var glyphs: [(codes: Data, offset: CGFloat, advance: CGFloat)] = []
        var glyphRange: Range<Int>?
        var font: PDFFontEmbedder.Choice?
        var emphasis = PDFFontEmbedder.Emphasis.none
        var reusing: PDFFontInfo?
        var mapping: [CGGlyph: String] = [:]
    }

    let block: PDFTextBlock
    let frame: PDFTextFrame
    let runs: [PDFTextRun]
    private(set) var atoms: [Atom] = []
    private(set) var lines: [Line] = []

    private let sources: [PDFCharacterSource]
    private let geometry: [Geometry]
    /// The first character of each of the paragraph's lines.
    private let starts: [Int]
    private let lefts: [CGFloat]
    /// Whether each of them begins after a break the writer meant.
    private let hard: [Bool]
    private let letters: [Character]
    private let baselines: [CGFloat]
    /// How wide a space is when nothing has stretched it.
    private let space: CGFloat
    private let isMoved: Bool
    private let isResized: Bool

    /// One run, in the paragraph's terms.
    private struct Geometry {
        /// Units of the paragraph's text space to one of the run's.
        var unit: CGFloat
        /// Where each glyph's pen was, and where the last one left it.
        var pens: [CGFloat]
        /// Where the pen was when the operator was reached.
        var pen: CGFloat
        /// How far above its line's baseline it sits, not counting `Ts`.
        var lift: CGFloat = 0
        var baseline: CGFloat
    }

    // MARK: - Setting up

    init(
        _ styled: PDFStyledText,
        in block: PDFTextBlock,
        frame: PDFTextFrame? = nil,
        fallback: PDFFontFallback = .none
    ) throws {
        self.block = block
        let wanted = frame ?? block.frame
        self.frame = wanted
        let runs = block.allRuns
        self.runs = runs
        let sources = block.characterSources ?? []
        self.sources = sources
        isMoved = !wanted.matches(block.frame)
        isResized = abs(wanted.width - block.frame.width) > 0.01

        var geometry = runs.map { run -> Geometry in
            let toBlock = run.pageMatrix.concatenating(block.pageToText)
            // A slanted matrix carries a raised glyph sideways as well as up.
            let slant = run.rise * toBlock.c
            let pen = CGPoint.zero.applying(run.textMatrix).applying(run.ctm).applying(block.pageToText)
            return Geometry(
                unit: abs(toBlock.a) > 1e-6 ? toBlock.a : 1,
                pens: (run.glyphOrigins + [run.endpoint]).map { $0.applying(block.pageToText).x - slant },
                pen: pen.x,
                baseline: pen.y
            )
        }

        // A line's baseline is the one most of it sits on, so a line that opens
        // with a raised figure isn't thought to be raised itself.
        var baselines: [CGFloat] = [], lefts: [CGFloat] = []
        var next = 0
        for line in block.lines {
            let own = next ..< next + line.runs.count
            next = own.upperBound
            var counts: [(y: CGFloat, count: Int)] = []
            for index in own {
                let y = geometry[index].baseline
                let count = runs[index].text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
                if let at = counts.firstIndex(where: { abs($0.y - y) < 0.01 * max(1, block.declaredSize) }) {
                    counts[at].count += count
                } else {
                    counts.append((y, count))
                }
            }
            let most = counts.map(\.count).max() ?? 0
            let baseline = counts.first { $0.count == most }?.y ?? 0
            for index in own { geometry[index].lift = geometry[index].baseline - baseline }
            baselines.append(baseline)
            lefts.append(geometry[own.lowerBound].pens[0])
        }
        self.geometry = geometry
        self.baselines = baselines
        self.lefts = lefts

        var starts: [Int] = []
        for (index, source) in sources.enumerated() where !source.isJoint && source.line == starts.count {
            starts.append(index)
        }
        if starts.count != block.lines.count { starts = [] }
        self.starts = starts
        let letters = Array(block.text)
        self.letters = letters
        hard = starts.map { $0 == 0 || letters[$0 - 1].isNewline }

        let natural = (block.alignment == .justified ? block.lines.last?.wordGaps ?? [] : [])
        let every = natural.isEmpty ? block.lines.flatMap(\.wordGaps) : natural
        space = every.isEmpty ? block.declaredSize * 0.25 : every.sorted()[every.count / 2] / block.scale

        try makeAtoms(styled, fallback: fallback)
        breakLines()
        placeLines()
    }

    // MARK: - Characters into atoms

    private func geometryOfSource(_ index: Int) -> (from: CGFloat, to: CGFloat)? {
        let source = sources[index]
        let pens = geometry[source.run].pens
        if source.glyphs.isEmpty {
            // Between two runs. It is as wide as the distance between them.
            guard !source.isJoint, source.run + 1 < geometry.count else { return nil }
            return (pens[pens.count - 1], geometry[source.run + 1].pens[0])
        }
        guard source.glyphs.upperBound < pens.count else { return nil }
        return (pens[source.glyphs.lowerBound], pens[source.glyphs.upperBound])
    }

    /// How far a glyph the run already has moves the pen, in the run's own text
    /// space: what the operator will do, whatever was wanted of it.
    private func advance(
        width: CGFloat, count: Int = 1, size: CGFloat, isWordSpace: Bool, in run: PDFTextRun
    ) -> CGFloat {
        (width / 1000 * size + run.characterSpacing * CGFloat(count) + (isWordSpace ? run.wordSpacing : 0))
            * run.horizontalScale
    }

    private mutating func makeAtoms(_ styled: PDFStyledText, fallback: PDFFontFallback) throws {
        let elements = styled.elements
        var faces = Faces(fallback: fallback)
        let standIns = try faces.standIns(for: elements, runs: runs, sources: sources, text: styled.string)

        var index = 0
        while index < elements.count {
            let element = elements[index]
            if element.character.isNewline {
                atoms.append(Atom(
                    kind: .newline, text: "\n", run: element.run,
                    sources: element.source.map { $0 ..< $0 + 1 }, advance: 0
                ))
                index += 1
                continue
            }

            let run = runs[element.run]
            let factor = element.change.size.map { run.renderedSize > 0 ? $0 / run.renderedSize : 1 } ?? 1

            if standIns[index] == nil, !element.change.changesFace,
               let first = element.source, sources[first].part == 0, !sources[first].isJoint {
                let parts = sources[first].parts
                let whole = index + parts <= elements.count && (0 ..< parts).allSatisfy {
                    elements[index + $0].source == first + $0 && elements[index + $0].change == element.change
                        && standIns[index + $0] == nil
                }
                if whole, let place = geometryOfSource(first) {
                    atoms.append(kept(
                        elements[index ..< index + parts], from: first, at: place, factor: factor
                    ))
                    index += parts
                    continue
                }
            }

            atoms.append(try typed(element, factor: factor, face: standIns[index], faces: &faces))
            index += 1
        }
    }

    /// Something the page already draws, with the codes it draws it with.
    private func kept(
        _ elements: ArraySlice<PDFStyledText.Element>, from first: Int,
        at place: (from: CGFloat, to: CGFloat), factor: CGFloat
    ) -> Atom {
        let element = elements[elements.startIndex]
        let source = sources[first]
        let run = runs[source.run]
        let unit = geometry[source.run].unit
        let pens = geometry[source.run].pens
        let isSpace = elements.allSatisfy(\.character.isWhitespace)

        var glyphs: [(codes: Data, offset: CGFloat, advance: CGFloat)] = []
        var advance = (place.to - place.from) * factor
        for glyph in source.glyphs where !run.glyphs[glyph].isGap {
            let shown = run.glyphs[glyph]
            var codes = Data()
            for byte in (0 ..< max(1, run.font.bytesPerCode)).reversed() {
                codes.append(UInt8(truncatingIfNeeded: shown.code >> (8 * UInt32(byte))))
            }
            let offset = (pens[glyph] - place.from) * factor
            let moved = self.advance(
                width: shown.width, size: run.declaredSize * factor, isWordSpace: shown.isWordSpace, in: run
            )
            glyphs.append((codes, offset, moved))
            advance = offset + moved * unit
        }
        if isSpace, block.alignment == .justified {
            // As wide as it would have been left alone.
            advance = glyphs.isEmpty || run.wordSpacing == 0 && glyphs[0].advance * unit < space * 0.5
                ? space * factor
                : self.advance(
                    width: run.glyphs[source.glyphs.lowerBound].width, size: run.declaredSize * factor,
                    isWordSpace: false, in: run
                ) * unit
        }

        return Atom(
            kind: isSpace ? .space : .ink,
            text: String(elements.map(\.character)), run: source.run, change: element.change,
            sources: first ..< first + elements.count, line: source.line,
            from: place.from, to: place.to, factor: factor, advance: advance,
            glyphs: glyphs, glyphRange: source.glyphs
        )
    }

    /// Something that has to be found a glyph.
    private func typed(
        _ element: PDFStyledText.Element, factor: CGFloat, face: Faces.Face?, faces: inout Faces
    ) throws -> Atom {
        let run = runs[element.run]
        let isSpace = element.character.isWhitespace
        let isStandIn = face != nil
        let face = face ?? faces.asked(element.change) ?? .existing(run.font)
        var atom = Atom(
            kind: isSpace ? .space : .ink, text: String(element.character), run: element.run,
            change: element.change,
            // The space that joined two lines is still that space, which is
            // what lets a line that didn't change be told from one that did.
            sources: element.source.map { $0 ..< $0 + 1 },
            factor: factor, advance: space * factor
        )
        switch face {
        case let .embedded(choice):
            atom.font = choice
            // A face nobody chose has to pass for the one it is standing in
            // for. One somebody did choose is as light as they chose it.
            atom.emphasis = isStandIn && !element.change.changesFace
                ? .init(for: run.font, in: choice) : element.change.emphasis
            // Already thickened by the page, and still will be.
            if run.isStroked { atom.emphasis.isThickened = false }
        case let .existing(font) where font.resourceName != run.font.resourceName: atom.reusing = font
        case .existing: break
        }

        guard let setting = faces.setter(for: face)?.set(atom.text) else {
            // A font with no space in it, which is what TeX uses: the pen is
            // moved instead, the way the rest of the line does it.
            if isSpace { return atom }
            throw PDFTextRewriter.RewriteError.cannotEncode(atom.text, font: run.font.displayName)
        }
        let size = run.declaredSize * factor
        let moved = advance(
            width: setting.width, count: setting.glyphCount, size: size,
            isWordSpace: setting.wordSpaces > 0, in: run
        )
        atom.glyphs = [(setting.bytes, 0, moved)]
        atom.mapping = setting.mapping
        let plain = isSpace && block.alignment == .justified
            ? advance(width: setting.width, count: setting.glyphCount, size: size, isWordSpace: false, in: run) : moved
        atom.advance = plain * geometry[element.run].unit
        return atom
    }

    /// Whether two atoms stood next to each other on the page, in one line, and
    /// so say by where they were how far apart they go.
    private func adjoined(_ index: Int) -> Bool {
        guard index + 1 < atoms.count else { return false }
        let here = atoms[index], next = atoms[index + 1]
        return here.sources?.upperBound == next.sources?.lowerBound && here.sources != nil
            && here.from != nil && next.from != nil
            && here.line == next.line && abs(here.factor - next.factor) < 0.0001
    }

    /// How far the pen goes from the start of one atom to the start of the
    /// next. `rigid` holds a stretched space at the width it was stretched to.
    private func step(_ index: Int, rigid: Bool) -> CGFloat {
        let atom = atoms[index]
        guard adjoined(index), let from = atom.from, let next = atoms[index + 1].from else { return atom.advance }
        if !rigid, block.alignment == .justified, atom.kind == .space || atoms[index + 1].kind == .space {
            return atom.advance
        }
        return (next - from) * atom.factor
    }

    // MARK: - Atoms into lines

    /// What had to be set in a face nobody asked for, because the one it was
    /// typed in has no such letters, and which face that was.
    var standIns: [(text: String, face: String)] {
        var out: [(text: String, face: String)] = []
        for atom in atoms where atom.kind == .ink && !atom.change.changesFace {
            guard let face = atom.font?.displayName else { continue }
            if let last = out.indices.last, out[last].face == face {
                if !out[last].text.contains(atom.text) { out[last].text += atom.text }
            } else {
                out.append((atom.text, face))
            }
        }
        return out
    }

    /// How wide some atoms are, set naturally.
    private func width(_ range: Range<Int>, rigid: Bool = false) -> CGFloat {
        guard let last = range.last else { return 0 }
        return range.dropLast().reduce(0) { $0 + step($1, rigid: rigid) } + atoms[last].advance
    }

    /// The widest thing between two breaks somebody typed.
    var naturalWidth: CGFloat {
        atoms.indices.split { atoms[$0].kind == .newline }
            .map { width(trimmed($0.startIndex ..< $0.endIndex), rigid: true) }.max() ?? 0
    }

    private func trimmed(_ range: Range<Int>) -> Range<Int> {
        var end = range.upperBound
        while end > range.lowerBound, atoms[end - 1].kind != .ink { end -= 1 }
        return range.lowerBound ..< end
    }

    private var columnWidth: CGFloat { frame.width / block.scale }

    /// Every character has to be on a line. Keeping the page's own breaks is a
    /// nicety, and if it ever leaves something out it is given up: a paragraph
    /// broken afresh is a paragraph, and one missing a word is not.
    private mutating func breakLines() {
        breakLines(keepingBreaks: true)
        var reached = 0
        let isWhole = lines.allSatisfy { line in
            defer { reached = line.atoms.upperBound }
            return line.atoms.lowerBound >= reached
                && atoms[reached ..< line.atoms.lowerBound].allSatisfy { $0.kind == .newline }
        } && atoms[reached...].allSatisfy { $0.kind == .newline }
            // And a line that is said to be one of the page's has to be it,
            // since that is a line nothing will be written for.
            && lines.allSatisfy { $0.original == nil || $0.ink.isEmpty || original(for: $0.ink) == $0.original }
        if !isWhole { breakLines(keepingBreaks: false) }
    }

    private mutating func breakLines(keepingBreaks: Bool) {
        let starts = keepingBreaks ? self.starts : []
        let count = atoms.count
        var out: [Line] = []

        func add(_ range: Range<Int>, isFirst: Bool, isLast: Bool, original: Int? = nil) {
            out.append(Line(atoms: range, ink: trimmed(range), isFirst: isFirst, isLast: isLast, original: original))
        }
        /// The atom a line of the original starts at, if it is still there.
        let atomAt = Dictionary(
            atoms.enumerated().compactMap { index, atom in atom.sources.map { ($0.lowerBound, index) } },
            uniquingKeysWith: { first, _ in first }
        )
        /// Lines of the original, whole. `limit` is where they stop being what
        /// they were. The last of them ends there whatever has become of the
        /// letter the next one started with: it may be gone, and it may have
        /// had something typed in front of it.
        func keep(_ range: Range<Int>, limit: Int) {
            for line in range {
                guard let start = atomAt[starts[line]] else { continue }
                var end = line + 1 < starts.count ? min(atomAt[starts[line + 1]] ?? limit, limit) : count
                let ends = line + 1 >= starts.count || hard[line + 1]
                if ends, end > start, line + 1 < starts.count, atoms[end - 1].kind == .newline { end -= 1 }
                add(start ..< end, isFirst: hard[line], isLast: ends, original: line)
            }
        }

        // What is the same from the beginning, and what is the same to the end.
        // Between the two, lines are broken afresh. Outside, they are broken
        // where the writer broke them, whether or not this would have.
        func isSame(_ index: Int) -> Bool { atoms[index].sources != nil && !atoms[index].change.changesMetrics }
        var head = 0, reached = 0
        while head < count, isSame(head), atoms[head].sources?.lowerBound == reached {
            reached = atoms[head].sources!.upperBound
            head += 1
        }
        var tail = count, back = sources.count
        while tail > 0, isSame(tail - 1), atoms[tail - 1].sources?.upperBound == back {
            back = atoms[tail - 1].sources!.lowerBound
            tail -= 1
        }

        var index = 0
        if !isResized, !starts.isEmpty {
            if head == count, reached == sources.count {
                keep(0 ..< starts.count, limit: count)
                lines = out
                return
            }
            var line = starts.lastIndex { $0 <= reached } ?? 0
            // A shorter first word may fit on the line above.
            if line > 0, !hard[line] {
                let wordEnd = (starts[line] ..< sources.count).first { letters[$0].isWhitespace } ?? sources.count
                if reached < wordEnd { line -= 1 }
            }
            keep(0 ..< line, limit: head)
            index = min(atomAt[starts[line]] ?? head, head)
            if line == 0 { index = 0 }
        }

        let column = block.isMultiline || isResized ? columnWidth : .greatestFiniteMagnitude
        let left = block.columnLeft
        var isFirst = index == 0 || atoms[index - 1].kind == .newline
        if count == 0 { add(0 ..< 0, isFirst: true, isLast: true) }

        while index < count {
            // Back in step with the page: everything from here on is a line it
            // already has.
            if !isResized, index >= tail, let source = atoms[index].sources?.lowerBound,
               let line = starts.firstIndex(of: source), hard[line] == isFirst {
                keep(line ..< starts.count, limit: count)
                break
            }

            let indent = frame.alignment == .left || frame.alignment == .justified
                ? leading(of: index, line: out.count, isFirst: isFirst) - left : 0
            // A bullet hangs out to the left of its text, and the line it is on
            // is that much longer than the ones under it.
            let available = column - indent
            var pen: CGFloat = 0, spaces: CGFloat = 0
            var fits: Int?
            var end = index
            var next: Int?
            while end < count {
                let atom = atoms[end]
                if atom.kind == .newline { next = end + 1; break }
                if end > index, atom.kind == .ink,
                   atoms[end - 1].kind == .space || atoms[end - 1].text.hasSuffix("-") { fits = end }
                if atom.kind == .ink, let fits {
                    // Stretched text can be squeezed as well, a little.
                    let slack = frame.alignment == .justified ? spaces * 0.08 : 0
                    if pen + atom.advance > available + slack + 0.01 * max(1, block.declaredSize) {
                        end = fits
                        next = fits
                        break
                    }
                }
                let moved = step(end, rigid: false)
                if atom.kind == .space { spaces += moved }
                pen += moved
                end += 1
            }

            let isLast = end >= count || atoms[end].kind == .newline
            add(index ..< end, isFirst: isFirst, isLast: isLast)
            guard let next else { break }
            isFirst = isLast
            index = next
            if index >= count, isLast { add(count ..< count, isFirst: true, isLast: true) }
        }

        // A line broken afresh can still come out as one that was there.
        if !starts.isEmpty {
            for index in out.indices where out[index].original == nil {
                out[index].original = original(for: out[index].ink)
            }
        }
        lines = out
    }

    /// Which line of the page says exactly this, letter for letter.
    private func original(for ink: Range<Int>) -> Int? {
        guard let first = ink.first, let source = atoms[first].sources?.lowerBound,
              let line = starts.firstIndex(of: source)
        else { return nil }
        for index in ink {
            guard !atoms[index].change.changesMetrics, atoms[index].line == line else { return nil }
            if index + 1 < ink.upperBound, !adjoined(index) { return nil }
        }
        let end = atoms[ink.upperBound - 1].sources!.upperBound
        let next = line + 1 < starts.count ? starts[line + 1] : sources.count
        let rest = (end ..< next).allSatisfy { letters[$0].isWhitespace }
        return rest ? line : nil
    }

    // MARK: - Where lines go

    /// Where a line starting with this atom starts, against the left edge.
    ///
    /// A line that starts with what one of the page's lines started with starts
    /// where that one did. That is what holds a list's hanging lines and an
    /// address's stepped ones where they were.
    private func leading(of atom: Int, line: Int, isFirst: Bool) -> CGFloat {
        let indent = frame.firstLineIndent / block.scale
        // Only while it is an edge that is being kept. A centred line starts
        // wherever its width leaves it.
        let wasFlush = block.alignment == .left || block.alignment == .justified
        if wasFlush, atom < atoms.count, let source = atoms[atom].sources?.lowerBound,
           let original = starts.firstIndex(of: source), hard[original] == isFirst,
           original > 0 || abs(indent - block.firstLineIndent) < 0.001 {
            return lefts[original]
        }
        return block.columnLeft + (line == 0 ? indent : 0)
    }

    private mutating func placeLines() {
        let shift: CGPoint = {
            guard isMoved else { return .zero }
            let to = frame.origin.applying(block.pageToText)
            let from = block.frame.origin.applying(block.pageToText)
            return CGPoint(x: to.x - from.x, y: to.y - from.y)
        }()
        let step = frame.leading / block.verticalScale
        let isReleaded = abs(frame.leading - block.frame.leading) > 0.01
        let sameEdges = !isResized && frame.alignment == block.alignment

        for index in lines.indices {
            let line = lines[index]
            if isReleaded {
                lines[index].y = baselines[0] - step * CGFloat(index)
            } else if index < baselines.count {
                lines[index].y = baselines[index]
            } else {
                lines[index].y = baselines[baselines.count - 1] - step * CGFloat(index - baselines.count + 1)
            }

            switch frame.alignment {
            case .left, .justified:
                lines[index].x = leading(of: line.ink.lowerBound, line: index, isFirst: line.isFirst)
            case .centred, .right:
                if sameEdges, let original = line.original {
                    lines[index].x = lefts[original]
                } else {
                    let room = columnWidth - width(line.ink, rigid: block.alignment != .justified)
                    lines[index].x = block.columnLeft + (frame.alignment == .centred ? room / 2 : room)
                }
            }
            lines[index].isUntouched = !isMoved && line.original == index && sameEdges
                && line.atoms.allSatisfy { atoms[$0].change.isEmpty }
            lines[index].x += shift.x
            lines[index].y += shift.y
        }
    }

    /// Where every character of one of the page's own lines was that anyone
    /// could see, on the page and level with the line's baseline.
    func inkPlaces(ofLine line: Int) -> [(character: Int, from: CGPoint, to: CGPoint)]? {
        guard starts.indices.contains(line) else { return nil }
        let end = line + 1 < starts.count ? starts[line + 1] : sources.count
        return (starts[line] ..< end).compactMap { index in
            guard !letters[index].isWhitespace, let place = geometryOfSource(index) else { return nil }
            return (
                index,
                CGPoint(x: place.from, y: baselines[line]).applying(block.textToPage),
                CGPoint(x: place.to, y: baselines[line]).applying(block.textToPage)
            )
        }
    }

    /// Where the paragraph's last line stood, on the page.
    var lastBaselineOnPage: CGFloat {
        CGPoint(x: 0, y: baselines[baselines.count - 1]).applying(block.textToPage).y
    }

    /// The sizes its letters come out at.
    var pieceSizes: Set<CGFloat> {
        Set(atoms.lazy.filter { $0.kind == .ink }.map { runs[$0.run].renderedSize * $0.factor })
    }

    /// A line as something on screen has to lay it out to match.
    struct Shown {
        /// Which characters are on it, counting from the start of the text.
        var characters: Range<Int>
        /// Where its pen starts, on the page.
        var origin: CGPoint
        var width: CGFloat
        /// How much more would fit before the next word did.
        var slack: CGFloat
        var isStretched: Bool
    }

    /// Every line and where it goes, for text that stands upright on the page.
    /// Nil for any other, which nothing on screen can be laid out to match.
    var shown: [Shown]? {
        let toPage = block.textToPage
        guard toPage.a > 0, toPage.d > 0, abs(toPage.b) < 1e-4 * toPage.a else { return nil }
        var counts = [0]
        counts.reserveCapacity(atoms.count + 1)
        for atom in atoms { counts.append(counts[counts.count - 1] + atom.text.count) }

        return lines.enumerated().map { index, line in
            let pens = pens(of: line)
            var end = line.x
            if let last = line.ink.last { end = pens[last - line.atoms.lowerBound] + atoms[last].advance }
            var slack = CGFloat.greatestFiniteMagnitude
            if !line.isLast, index + 1 < lines.count {
                let next = lines[index + 1].ink
                let word = next.prefix { atoms[$0].kind == .ink }
                slack = word.isEmpty ? 0 : width(word.startIndex ..< word.endIndex) * 0.6 * block.scale
            }
            let isStretched = frame.alignment == .justified && !line.isLast
            return Shown(
                characters: counts[line.atoms.lowerBound] ..< counts[line.atoms.upperBound],
                origin: CGPoint(x: line.x, y: line.y).applying(toPage),
                width: (end - line.x) * block.scale, slack: slack, isStretched: isStretched
            )
        }
    }

    /// Where each atom of a line goes.
    func pens(of line: Line) -> [CGFloat] {
        let sameEdges = !isResized && frame.alignment == block.alignment
        let rigid = line.original != nil && sameEdges || block.alignment != .justified
        var extra: CGFloat = 0
        if frame.alignment == .justified, !line.isLast, !(line.original != nil && sameEdges) {
            let spaces = line.ink.filter { atoms[$0].kind == .space }.count
            let left = leading(of: line.ink.lowerBound, line: 0, isFirst: line.isFirst)
            let room = columnWidth - (line.isFirst ? left - block.columnLeft : 0) - width(line.ink, rigid: rigid)
            // Past an em to a space the line wasn't going to look right
            // whichever way it was set.
            if spaces > 0 { extra = min(room / CGFloat(spaces), block.declaredSize) }
        }

        var out: [CGFloat] = []
        var pen = line.x
        for index in line.atoms {
            out.append(pen)
            pen += step(index, rigid: rigid)
            if atoms[index].kind == .space, index < line.ink.upperBound { pen += extra }
        }
        return out
    }

    // MARK: - Lines into pieces

    /// Everything that has to be drawn, run by run.
    ///
    /// `everything` includes the lines and the runs that are fine where they
    /// are, for a paragraph being drawn somewhere else altogether.
    func pieces(everything: Bool = false) -> (drawn: [PDFTextPiece], emptied: [PDFTextRun]) {
        struct Stretch { var range: Range<Int>, places: [CGFloat], y: CGFloat, run: Int, stays: Bool }
        var stretches: [Stretch] = []
        var next = 0
        let owned = block.lines.map { line -> Range<Int> in
            defer { next += line.runs.count }
            return next ..< next + line.runs.count
        }
        for line in lines {
            let pens = pens(of: line)
            // Only its own runs are there because it is. The space after a word
            // deleted from the start of the next line ends up on the end of
            // this one, and must not hold on to the word.
            let own = line.isUntouched ? line.original.map { owned[$0] } : nil
            // A space the page has at the end of a line stays at the end of
            // one. A space that only stood for the line ending isn't drawn
            // where another line ends.
            var stop = line.atoms.upperBound
            while stop > line.ink.upperBound, atoms[stop - 1].from == nil { stop -= 1 }
            var start = line.atoms.lowerBound
            while start < stop {
                var end = start + 1
                while end < stop, joins(start, end) { end += 1 }
                let range = start ..< end
                start = end
                let places = range.map { pens[$0 - line.atoms.lowerBound] }
                stretches.append(Stretch(
                    range: range, places: places, y: line.y, run: atoms[range.lowerBound].run,
                    stays: own?.contains(atoms[range.lowerBound].run) == true
                        || isWhereItWas(range, places, at: line.y)
                ))
            }
        }

        // An operator is replaced or it isn't. Where a word typed on the end of
        // one line went over onto the next, the run it is set like has that
        // word to draw and its own, though its own hasn't moved.
        let written = Set(stretches.filter { everything || !$0.stays }.map(\.run))
        let drawn = stretches.filter { written.contains($0.run) }
            .compactMap { piece($0.range, $0.places, at: $0.y) }

        // A run whose glyphs stand for nothing has no character to be moved by,
        // and stays where it is.
        var settled = Set(stretches.map(\.run)).subtracting(written)
        if !sources.isEmpty { settled.formUnion(Set(runs.indices).subtracting(sources.map(\.run))) }
        // Nor has a run of nothing but the space at the end of a line that is
        // staying as it is.
        for line in lines where line.isUntouched {
            if let original = line.original { settled.formUnion(Set(owned[original]).subtracting(written)) }
        }

        let drawing = Set(drawn.map(\.run.id))
        let emptied = runs.indices.filter { !settled.contains($0) && !drawing.contains(runs[$0].id) }
        return (drawn, emptied.map { runs[$0] })
    }

    private func joins(_ first: Int, _ next: Int) -> Bool {
        let left = atoms[first], right = atoms[next]
        return left.run == right.run && left.change == right.change
            && left.font == right.font && left.emphasis == right.emphasis && left.reusing?.resourceName == right.reusing?.resourceName
    }

    /// Whether this is the whole of a run, with every glyph where the page
    /// already draws it.
    private func isWhereItWas(_ range: Range<Int>, _ places: [CGFloat], at y: CGFloat) -> Bool {
        let run = atoms[range.lowerBound].run
        guard abs(y + geometry[run].lift - geometry[run].baseline) < 0.002 * max(1, block.declaredSize) else { return false }
        var reached = 0
        for (index, place) in zip(range, places) {
            let atom = atoms[index]
            // The space between two runs belongs to neither.
            if atom.glyphs.isEmpty, atom.glyphRange == nil { continue }
            guard let glyphs = atom.glyphRange, let from = atom.from, atom.change.isEmpty else { return false }
            if glyphs.isEmpty { continue }
            guard glyphs.lowerBound == reached, abs(place - from) < 0.002 * max(1, block.declaredSize) else { return false }
            reached = glyphs.upperBound
        }
        return reached == runs[run].glyphs.count
    }

    private func piece(_ range: Range<Int>, _ places: [CGFloat], at y: CGFloat) -> PDFTextPiece? {
        guard let first = zip(range, places).first(where: { !atoms[$0.0].glyphs.isEmpty }) else { return nil }
        let atom = atoms[first.0]
        let run = runs[atom.run]
        let own = geometry[atom.run]
        let start = first.1 + atom.glyphs[0].offset

        var glyphs: [PDFTextPiece.Glyph] = []
        var mapping: [CGGlyph: String] = [:]
        var end = start
        for (index, place) in zip(range, places) {
            for glyph in atoms[index].glyphs {
                let pen = place + glyph.offset
                glyphs.append(.init(codes: glyph.codes, offset: (pen - start) / own.unit, advance: glyph.advance))
                if atoms[index].kind == .ink { end = pen + glyph.advance * own.unit }
            }
            mapping.merge(atoms[index].mapping) { current, _ in current }
        }

        let origin = CGPoint(x: start, y: y + own.lift * atom.factor).applying(block.textToPage)
        var matrix = block.lineMatrix(placingPenAt: origin, like: run)
        if atom.emphasis.isSlanted {
            matrix = CGAffineTransform(a: 1, b: 0, c: PDFFontEmbedder.Emphasis.slant, d: 1, tx: 0, ty: 0)
                .concatenating(matrix)
        }
        let stands = abs(start - own.pens[0]) < 0.0005 * max(1, block.declaredSize)
            && abs(y + own.lift * atom.factor - own.baseline) < 0.0005 * max(1, block.declaredSize)
        return PDFTextPiece(
            run: run, text: range.map { atoms[$0].text }.joined(), glyphs: glyphs,
            matrix: matrix, origin: origin, width: (end - start) * block.scale,
            font: atom.font, emphasis: atom.emphasis, mapping: mapping, reusing: atom.reusing,
            size: run.declaredSize * atom.factor, rise: run.rise * atom.factor, color: atom.change.color,
            lead: stands && !atom.emphasis.isSlanted ? (own.pens[0] - own.pen) / own.unit : nil
        )
    }

    func text(of line: Line) -> String { line.ink.map { atoms[$0].text }.joined() }

    /// The matrix a line starts from, stated the way the paragraph's leading
    /// run would state it.
    func matrix(of line: Line) -> CGAffineTransform {
        block.lineMatrix(
            placingPenAt: CGPoint(x: line.x, y: line.y).applying(block.textToPage), like: block.anchor
        )
    }
}

// MARK: - Finding a glyph

extension PDFParagraphSetter {
    /// The faces a paragraph's characters are set in, and what stands in for
    /// one that hasn't got what was typed.
    struct Faces {
        enum Face {
            case existing(PDFFontInfo)
            case embedded(PDFFontEmbedder.Choice)

            var key: String {
                switch self {
                case let .existing(font): "/\(font.resourceName)\u{0}\(font.baseFont)"
                case let .embedded(choice): choice.postScriptName
                }
            }
        }

        let fallback: PDFFontFallback
        private var setters: [String: PDFTextSetter?] = [:]
        private var nearest: [String: PDFFontEmbedder.Choice?] = [:]

        init(fallback: PDFFontFallback) { self.fallback = fallback }

        func asked(_ change: PDFStyleChange) -> Face? {
            change.font.map(Face.embedded) ?? change.reusing.map(Face.existing)
        }

        mutating func setter(for face: Face) -> PDFTextSetter? {
            if let known = setters[face.key] { return known }
            let made: PDFTextSetter? = switch face {
            case let .existing(font): PDFTextSetter(font: nil, original: font)
            case let .embedded(choice): PDFTextSetter(font: choice, original: PDFFontInfo())
            }
            setters[face.key] = made
            return made
        }

        /// Which characters have to be set in another face, and which one.
        ///
        /// Only what is missing, where the stand-in is the same face from
        /// somewhere else: nobody can tell. Where it is only something like it,
        /// the whole of the word, because a word half in one face and half in
        /// another is the one thing everybody can tell.
        mutating func standIns(
            for elements: [PDFStyledText.Element], runs: [PDFTextRun],
            sources: [PDFCharacterSource], text: String
        ) throws -> [Int: Face] {
            var out: [Int: Face] = [:]
            for (index, element) in elements.enumerated() where !element.character.isWhitespace {
                guard out[index] == nil else { continue }
                let font = runs[element.run].font
                let asked = asked(element.change)
                if asked == nil, let source = element.source, isWhole(index, source, elements, sources) { continue }
                let face = asked ?? .existing(font)
                if setter(for: face)?.canSet(String(element.character)) == true { continue }
                guard let found = standIn(for: element.character, in: font, asked: asked) else {
                    throw PDFTextRewriter.RewriteError.cannotEncode(text, font: font.baseFont)
                }
                guard !found.isSame else {
                    out[index] = found.face
                    continue
                }
                // Set like it, and not only by the same operator: a browser
                // draws a word one letter at a time.
                func belongs(_ other: Int) -> Bool {
                    elements.indices.contains(other) && !elements[other].character.isWhitespace
                        && elements[other].change == element.change
                        && (elements[other].run == element.run
                            || runs[elements[other].run].looksLike(runs[element.run]))
                }
                var from = index, to = index
                while belongs(from - 1) { from -= 1 }
                while belongs(to + 1) { to += 1 }
                for other in from ... to
                where other == index || setter(for: found.face)?.canSet(String(elements[other].character)) == true {
                    out[other] = found.face
                }
            }
            return out
        }

        /// Whether a character still has its glyph: it is the page's own, and
        /// so is the rest of any ligature it is part of.
        private func isWhole(
            _ index: Int, _ source: Int, _ elements: [PDFStyledText.Element], _ sources: [PDFCharacterSource]
        ) -> Bool {
            let own = sources[source]
            guard own.parts > 1 else { return !own.glyphs.isEmpty }
            let first = index - own.part
            return first >= 0 && first + own.parts <= elements.count && (0 ..< own.parts).allSatisfy {
                elements[first + $0].source == source - own.part + $0
                    && elements[first + $0].change == elements[index].change
            }
        }

        private mutating func standIn(
            for character: Character, in font: PDFFontInfo, asked: Face?
        ) -> (face: Face, isSame: Bool)? {
            let text = String(character)
            for other in fallback.inDocument
            where other.displayName == font.displayName && other.resourceName != font.resourceName {
                if setter(for: .existing(other))?.canSet(text) == true { return (.existing(other), true) }
            }
            guard !fallback.installed.isEmpty else { return nil }

            if nearest[font.baseFont] == nil {
                nearest[font.baseFont] = PDFFontEmbedder.closestMatch(to: font, among: fallback.installed)
            }
            if let choice = nearest[font.baseFont] ?? nil, setter(for: .embedded(choice))?.canSet(text) == true {
                let same = PDFFontMetrics.systemName(for: font.baseFont) == choice.postScriptName
                return (.embedded(choice), same && asked == nil)
            }

            // A script the nearest face doesn't cover. The system knows one
            // that does.
            let base = CTFontCreateWithName(
                PDFFontMetrics.systemName(for: font.baseFont) as CFString, 12, nil
            )
            let covering = CTFontCreateForString(base, text as CFString, CFRange(location: 0, length: text.utf16.count))
            let name = CTFontCopyPostScriptName(covering) as String
            if let choice = fallback.installed.first(where: { $0.postScriptName == name }),
               setter(for: .embedded(choice))?.canSet(text) == true {
                return (.embedded(choice), false)
            }
            return nil
        }
    }
}
