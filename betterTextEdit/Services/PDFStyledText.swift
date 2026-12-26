import CoreGraphics
import Foundation

/// What somebody asked to have changed about how some characters look.
///
/// Everything here is nil until it is asked for. What isn't asked for stays the
/// page's own, which is the whole point: retyping a word says nothing about its
/// font, its size or its colour, so it must not change any of them.
struct PDFStyleChange: Equatable {
    /// An installed face to embed.
    var font: PDFFontEmbedder.Choice?
    /// What that face has to have done to it, for a word that was bold or
    /// italic in a family that hasn't got one.
    var emphasis = PDFFontEmbedder.Emphasis.none
    /// Another of the file's own faces.
    var reusing: PDFFontInfo?
    /// In points on the page.
    var size: CGFloat?
    var color: PDFColor?

    var isEmpty: Bool { !changesFace && size == nil && color == nil }
    var changesFace: Bool { font != nil || reusing != nil }
    /// Whether the text comes out a different width for it. A colour doesn't.
    var changesMetrics: Bool { changesFace || size != nil }

    static func == (left: PDFStyleChange, right: PDFStyleChange) -> Bool {
        left.font == right.font && left.emphasis == right.emphasis
            && left.size == right.size && left.color == right.color
            && left.reusing?.resourceName == right.reusing?.resourceName
    }
}

/// A paragraph's text, with what each character of it is set like.
///
/// A character is set like one of the paragraph's own runs, and says which. It
/// names the run rather than listing a font and a size and a colour, because a
/// run is drawn in a great deal more than those three: a spot colour, a
/// thickened outline, a slant that is only in the matrix, a tag that tells a
/// screen reader it is a heading. Naming the run keeps all of it, including
/// what nothing here knows how to read.
struct PDFStyledText {
    struct Element {
        var character: Character
        /// Which of the paragraph's runs it is set like.
        var run: Int
        /// Which character of the paragraph as the page has it this is. Nil for
        /// one that was typed.
        var source: Int?
        var change = PDFStyleChange()
    }

    var elements: [Element]

    var string: String { String(elements.map(\.character)) }

    /// The paragraph as the page has it.
    init(_ block: PDFTextBlock) {
        let sources = block.characterSources
        let anchor = block.anchorIndex
        elements = block.text.enumerated().map { index, character in
            Element(character: character, run: sources?[index].run ?? anchor, source: sources == nil ? nil : index)
        }
    }

    /// Text somebody typed into, a character at a time, with the run each one
    /// is set like. Which of them the page already has is worked out here.
    init(_ typed: [(character: Character, run: Int, change: PDFStyleChange)], over block: PDFTextBlock) {
        let original = PDFStyledText(block).elements
        let runs = block.runCount
        elements = typed.map {
            Element(character: $0.character, run: min(max(0, $0.run), runs - 1), source: nil, change: $0.change)
        }
        let matches = Self.matches(from: original, to: elements, minding: true)
        for (index, match) in matches.enumerated() {
            elements[index].source = match.flatMap { original[$0].source }
        }
    }

    // MARK: - Retyping

    /// The paragraph saying something else, and looking the way it did.
    ///
    /// What is still there keeps what it had. What was typed over something
    /// takes after what it replaced — a red word retyped is a red word — and
    /// what was typed in between takes after what comes before it.
    func retyped(as text: String) -> PDFStyledText {
        var typed = text.map { Element(character: $0, run: 0, source: nil) }
        let matches = Self.matches(from: elements, to: typed, minding: false)

        var index = 0
        var previous: Int?
        while index < typed.count {
            if let match = matches[index] {
                typed[index] = elements[match]
                previous = match
                index += 1
                continue
            }
            let start = index
            while index < typed.count, matches[index] == nil { index += 1 }
            let next = index < typed.count ? matches[index] : elements.count
            let removed = (previous.map { $0 + 1 } ?? 0) ..< (next ?? elements.count)
            // The first thing it replaced that anyone could see. A space has a
            // style of its own and it is often the wrong one: the one after a
            // bold word is as likely to be bold as not.
            // Nothing replaced: what comes before, unless that is the end of
            // the line above.
            let before = previous.flatMap { elements[$0].character.isNewline && $0 + 1 < elements.count ? $0 + 1 : $0 }
            let model = removed.first { !elements[$0].character.isWhitespace } ?? before ?? 0
            guard elements.indices.contains(model) else { continue }
            for position in start ..< index {
                typed[position].run = elements[model].run
                typed[position].change = elements[model].change
            }
        }

        var out = self
        out.elements = typed
        return out
    }

    /// Which old element each new one is, for the ones that are still there.
    ///
    /// Compared a word at a time and then a letter at a time inside the words
    /// that differ. Letter by letter from the start would find "the" scattered
    /// through three unrelated words and call the pieces unchanged.
    ///
    /// `minding` the runs as well as the letters, for text that already knows
    /// which run each letter is set like.
    private static func matches(from old: [Element], to new: [Element], minding runs: Bool) -> [Int?] {
        struct Cell: Equatable { var character: Character; var run: Int }
        func cells(_ elements: [Element]) -> [Cell] {
            elements.map { Cell(character: $0.character, run: runs ? $0.run : 0) }
        }
        let was = cells(old), now = cells(new)
        var out = [Int?](repeating: nil, count: new.count)
        var head = 0
        while head < was.count, head < now.count, was[head] == now[head] {
            out[head] = head
            head += 1
        }
        var tail = 0
        while tail < was.count - head, tail < now.count - head,
              was[was.count - 1 - tail] == now[now.count - 1 - tail] {
            out[now.count - 1 - tail] = was.count - 1 - tail
            tail += 1
        }

        let before = words(old, in: head ..< old.count - tail)
        let after = words(new, in: head ..< new.count - tail)
        guard !before.isEmpty, !after.isEmpty else { return out }

        var gone = Set<Int>(), come = Set<Int>()
        for change in after.map({ Array(now[$0]) }).difference(from: before.map { Array(was[$0]) }) {
            switch change {
            case let .remove(offset, _, _): gone.insert(offset)
            case let .insert(offset, _, _): come.insert(offset)
            }
        }

        var left = 0, right = 0
        while left < before.count || right < after.count {
            let leftStart = left, rightStart = right
            while left < before.count, gone.contains(left) { left += 1 }
            while right < after.count, come.contains(right) { right += 1 }
            if left > leftStart, right > rightStart {
                // Words that became other words. Whatever they start and end
                // with in common is still the same letters.
                var from = before[leftStart].lowerBound ..< before[left - 1].upperBound
                var to = after[rightStart].lowerBound ..< after[right - 1].upperBound
                while !from.isEmpty, !to.isEmpty, was[from.lowerBound] == now[to.lowerBound] {
                    out[to.lowerBound] = from.lowerBound
                    from = from.lowerBound + 1 ..< from.upperBound
                    to = to.lowerBound + 1 ..< to.upperBound
                }
                while !from.isEmpty, !to.isEmpty, was[from.upperBound - 1] == now[to.upperBound - 1] {
                    out[to.upperBound - 1] = from.upperBound - 1
                    from = from.lowerBound ..< from.upperBound - 1
                    to = to.lowerBound ..< to.upperBound - 1
                }
            }
            guard left < before.count, right < after.count else { break }
            for (from, to) in zip(before[left], after[right]) { out[to] = from }
            left += 1
            right += 1
        }
        return out
    }

    /// Words, and each space between them, as ranges.
    private static func words(_ elements: [Element], in range: Range<Int>) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = range.lowerBound
        for index in range {
            if elements[index].character.isWhitespace {
                if index > start { out.append(start ..< index) }
                out.append(index ..< index + 1)
                start = index + 1
            }
        }
        if start < range.upperBound { out.append(start ..< range.upperBound) }
        return out
    }

    // MARK: - Restyling

    /// Asks for a different look for some of the characters.
    ///
    /// A paragraph asked for as a whole keeps the differences inside it: made
    /// half as big again, its small print is half as big again too, and set in
    /// another family, its bold words are set in that family's bold. Characters
    /// picked out are given exactly what was asked for, except that a raised
    /// figure stays in proportion to the text it is raised above.
    mutating func restyle(
        _ range: Range<Int>,
        of block: PDFTextBlock,
        font: PDFFontEmbedder.Choice? = nil,
        reusing: PDFFontInfo? = nil,
        size: CGFloat? = nil,
        color: PDFColor? = nil,
        among installed: [PDFFontEmbedder.Choice] = []
    ) {
        let runs = block.allRuns
        let range = range.clamped(to: elements.indices)
        guard !range.isEmpty, !runs.isEmpty else { return }
        let lead = runs[leadingRun(in: range)]
        let whole = range == elements.indices

        for index in range {
            let run = runs[elements[index].run]
            if let font {
                let match = Self.counterpart(of: font, for: run.font, beside: lead.font, among: installed)
                elements[index].change.font = match.choice
                elements[index].change.emphasis = match.emphasis
                elements[index].change.reusing = nil
            }
            if let reusing {
                elements[index].change.reusing = reusing
                elements[index].change.font = nil
                elements[index].change.emphasis = .none
            }
            if let size {
                let inProportion = whole || run.renderedSize < lead.renderedSize * 0.8
                let wanted = inProportion && lead.renderedSize > 0
                    ? size * run.renderedSize / lead.renderedSize : size
                elements[index].change.size = abs(wanted - run.renderedSize) > 0.005 ? wanted : nil
            }
            if let color { elements[index].change.color = color.matches(run.color) ? nil : color }
        }
    }

    /// Puts some characters back in the faces the page had them in.
    mutating func restoreFace(_ range: Range<Int>) {
        for index in range.clamped(to: elements.indices) {
            elements[index].change.font = nil
            elements[index].change.emphasis = .none
            elements[index].change.reusing = nil
        }
    }

    /// The run most of a stretch is set like, which is what a bar that can show
    /// one style shows for it.
    func leadingRun(in range: Range<Int>) -> Int {
        var counts: [Int: Int] = [:]
        for element in elements[range.clamped(to: elements.indices)] where !element.character.isWhitespace {
            counts[element.run, default: 0] += 1
        }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
            ?? elements[range.clamped(to: elements.indices)].first?.run ?? 0
    }

    /// The face of a family that stands where this one stands in its own.
    private static func counterpart(
        of choice: PDFFontEmbedder.Choice,
        for font: PDFFontInfo,
        beside lead: PDFFontInfo,
        among installed: [PDFFontEmbedder.Choice]
    ) -> (choice: PDFFontEmbedder.Choice, emphasis: PDFFontEmbedder.Emphasis) {
        let bold = font.isBold == lead.isBold ? choice.isBold : font.isBold
        let italic = font.isItalic == lead.isItalic ? choice.isItalic : font.isItalic
        guard bold != choice.isBold || italic != choice.isItalic else { return (choice, .none) }
        if let match = PDFFontEmbedder.member(of: choice.familyName, bold: bold, italic: italic, among: installed) {
            return (match, .none)
        }
        return (choice, .init(isThickened: bold && !choice.isBold, isSlanted: italic && !choice.isItalic))
    }
}

// MARK: - From a paragraph's text back to its glyphs

/// Where one character of a paragraph's text came from.
struct PDFCharacterSource {
    /// Which line drew it.
    var line: Int
    /// Which of the paragraph's runs, counted through all of its lines.
    var run: Int
    /// Its glyphs in that run. Empty for a character the page has no glyph
    /// for: the space between two runs, and whatever joins two lines.
    var glyphs: Range<Int>
    /// A ligature is one glyph and several characters. Which of them this is,
    /// and how many there are.
    var part = 0
    var parts = 1
    /// Whether it stands between two lines.
    var isJoint = false
}

extension PDFTextBlock {
    var anchorIndex: Int { allRuns.firstIndex { $0.id == anchor.id } ?? 0 }

    /// One entry per character of `text`, or nil where the text can't be walked
    /// back to the glyphs it was read from.
    ///
    /// Walked rather than recorded on the way in. The text was assembled by
    /// deciding at every gap and every line end whether to put something there,
    /// and consuming the runs out of the finished string recovers those
    /// decisions without making them twice.
    var characterSources: [PDFCharacterSource]? {
        struct Scalar { var line = 0, run = 0; var glyph: Int?; var isJoint = false }
        let text = Array(self.text.unicodeScalars)
        var scalars: [Scalar] = []
        scalars.reserveCapacity(text.count)
        // Glyphs that stand for nothing the file will name. They go wherever
        // the glyph before them goes.
        var silent: [Int: Set<Int>] = [:]

        var runIndex = 0
        for (lineIndex, line) in lines.enumerated() {
            for (position, run) in line.runs.enumerated() {
                defer { runIndex += 1 }
                let own = Array(run.text.unicodeScalars)
                func follows() -> Bool {
                    text.count - scalars.count >= own.count
                        && text[scalars.count ..< scalars.count + own.count].elementsEqual(own)
                }
                if !follows() {
                    guard runIndex > 0, scalars.count < text.count else { return nil }
                    scalars.append(Scalar(
                        line: position > 0 ? lineIndex : lineIndex - 1, run: runIndex - 1,
                        glyph: nil, isJoint: position == 0
                    ))
                    guard follows() else { return nil }
                }
                for (index, glyph) in run.glyphs.enumerated() {
                    if glyph.text.isEmpty { silent[runIndex, default: []].insert(index) }
                    for _ in glyph.text.unicodeScalars {
                        scalars.append(Scalar(line: lineIndex, run: runIndex, glyph: index))
                    }
                }
            }
        }
        guard scalars.count == text.count else { return nil }

        let runs = allRuns
        var out: [PDFCharacterSource] = []
        var offset = 0
        for character in self.text {
            let own = scalars[offset ..< offset + character.unicodeScalars.count]
            offset += own.count
            guard let first = own.first else { return nil }
            guard let glyph = first.glyph else {
                out.append(PDFCharacterSource(line: first.line, run: first.run, glyphs: 0 ..< 0, isJoint: first.isJoint))
                continue
            }
            // A letter and its accent, drawn by two operators. Neither can be
            // rewritten without the other.
            guard own.allSatisfy({ $0.run == first.run }), let last = own.last?.glyph else { return nil }

            var range = glyph ..< last + 1
            let mute = silent[first.run] ?? []
            while mute.contains(range.upperBound) { range = range.lowerBound ..< range.upperBound + 1 }
            if range.lowerBound > 0, (0 ..< range.lowerBound).allSatisfy(mute.contains) { range = 0 ..< range.upperBound }
            range = range.clamped(to: runs[first.run].glyphs.indices)

            if let previous = out.last, previous.run == first.run, previous.glyphs == range {
                let part = previous.part + 1
                for back in 0 ... previous.part { out[out.count - 1 - back].parts = part + 1 }
                out.append(PDFCharacterSource(
                    line: first.line, run: first.run, glyphs: range, part: part, parts: part + 1
                ))
            } else {
                out.append(PDFCharacterSource(line: first.line, run: first.run, glyphs: range))
            }
        }
        return out
    }
}
