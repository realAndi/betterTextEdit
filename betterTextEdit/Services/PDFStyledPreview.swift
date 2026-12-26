import AppKit
import CoreGraphics
import Foundation

/// A paragraph on its way into a text view, and on its way back.
///
/// The text view shows fonts and colours. What it carries underneath, one
/// attribute to a character, is which of the paragraph's runs the character is
/// set like and what has been asked to change about it. AppKit already moves
/// attributes the way anyone expects of an editor — typed text takes them from
/// what is beside it, replaced text from what it replaced, undo puts them back
/// — so the styling is right for as long as the attributes are the record, and
/// what is on screen is only drawn from them.
enum PDFStyledPreview {
    static let runKey = NSAttributedString.Key("betterTextEdit.pdfRun")
    static let changeKey = NSAttributedString.Key("betterTextEdit.pdfChange")
    /// How wide a space is that the page made by starting the next word further
    /// along: after a bullet, most often.
    static let gapKey = NSAttributedString.Key("betterTextEdit.pdfGap")
    /// How much further than its own width the page moves on after a character
    /// before the next one, where the two are drawn separately. Kerning, and
    /// the rest of a bullet's gap where part of it is a space.
    static let trailKey = NSAttributedString.Key("betterTextEdit.pdfTrail")
    /// Everything the page knows about a character that isn't its style.
    static let pageKeys = [gapKey, trailKey, markKey]
    /// The line or the tint the page has drawn for a character.
    static let markKey = NSAttributedString.Key("betterTextEdit.pdfMark")

    /// What is drawn under, through or behind some words. The page's own is
    /// out of sight while they are being edited, so the field draws one.
    final class Mark: NSObject {
        enum Kind { case underline, strike, tint }
        let kind: Kind
        let color: PDFColor
        init(kind: Kind, color: PDFColor) {
            self.kind = kind
            self.color = color
        }

        convenience init?(_ mark: PDFPageMark, height: CGFloat, size: CGFloat) {
            guard size > 0 else { return nil }
            let kind: Kind = mark.bounds.height > size * 0.4 ? .tint : height < 0.05 ? .underline : .strike
            self.init(kind: kind, color: mark.color)
        }

        fileprivate var attributes: [NSAttributedString.Key: Any] {
            let ink = NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
            return switch kind {
            case .underline: [.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: ink]
            case .strike: [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: ink]
            case .tint: [.backgroundColor: ink]
            }
        }
    }

    /// Held by reference, because an attribute has to be an object that can say
    /// whether it is equal to another.
    private final class Change: NSObject {
        let value: PDFStyleChange
        init(_ value: PDFStyleChange) { self.value = value }
        override func isEqual(_ object: Any?) -> Bool { (object as? Change)?.value == value }
        override var hash: Int { value.isEmpty ? 0 : 1 }
    }

    // MARK: - Out to the page

    /// The record on its own, with nothing to look at yet. Given the paragraph
    /// it came from, and what the page has drawn for its words, it says how
    /// wide its gaps are and which characters are marked.
    static func text(
        _ styled: PDFStyledText, over block: PDFTextBlock? = nil, looks: Looks? = nil,
        marks: [(characters: Range<Int>, mark: Mark)] = []
    ) -> NSAttributedString {
        let gaps = block?.gaps ?? [:], trails = looks?.trails ?? [:]
        let out = NSMutableAttributedString()
        for element in styled.elements {
            var attributes = record(run: element.run, change: element.change)
            if let source = element.source {
                if let gap = gaps[source] { attributes[gapKey] = gap }
                if let trail = trails[source] { attributes[trailKey] = trail }
                if let mark = marks.first(where: { $0.characters.contains(source) }) { attributes[markKey] = mark.mark }
            }
            out.append(NSAttributedString(string: String(element.character), attributes: attributes))
        }
        return out
    }

    static func record(run: Int, change: PDFStyleChange) -> [NSAttributedString.Key: Any] {
        var out: [NSAttributedString.Key: Any] = [runKey: run]
        if !change.isEmpty { out[changeKey] = Change(change) }
        return out
    }

    /// Dresses the text to match the page at a zoom, going by what it carries.
    static func dress(
        _ storage: NSMutableAttributedString, as block: PDFTextBlock, looks: Looks,
        paragraph: NSParagraphStyle, zoom: CGFloat
    ) {
        let whole = NSRange(location: 0, length: storage.length)
        storage.enumerateAttributes(in: whole) { carried, range, _ in
            let (run, change) = style(in: carried, of: block)
            var attributes = record(run: run, change: change)
            attributes.merge(looks.attributes(run: run, change: change, zoom: zoom)) { _, new in new }
            attributes[.paragraphStyle] = paragraph
            if let mark = carried[markKey] as? Mark {
                attributes[markKey] = mark
                attributes.merge(mark.attributes) { _, new in new }
            }
            let text = (storage.string as NSString).substring(with: range)
            if let gap = carried[gapKey] as? CGFloat, text.allSatisfy(\.isWhitespace), let font = attributes[.font] as? NSFont {
                attributes[gapKey] = gap
                attributes[.kern] = gap * zoom - (text as NSString).size(withAttributes: [.font: font]).width
            } else if let trail = carried[trailKey] as? CGFloat, text.count == 1, change.size == nil, !change.changesFace {
                // One character's, so not for a run of them that has come to
                // share it by being typed after it.
                attributes[trailKey] = trail
                attributes[.kern] = (attributes[.kern] as? CGFloat ?? 0) + trail * zoom
            }
            storage.setAttributes(attributes, range: range)
        }
    }

    static func style(
        in attributes: [NSAttributedString.Key: Any], of block: PDFTextBlock
    ) -> (run: Int, change: PDFStyleChange) {
        let run = attributes[runKey] as? Int ?? block.anchorIndex
        return (
            min(max(0, run), block.runCount - 1),
            (attributes[changeKey] as? Change)?.value ?? PDFStyleChange()
        )
    }

    // MARK: - And back

    static func styled(_ text: NSAttributedString, over block: PDFTextBlock) -> PDFStyledText {
        var typed: [(character: Character, run: Int, change: PDFStyleChange)] = []
        var offset = 0
        for character in text.string {
            let own = style(in: text.attributes(at: offset, effectiveRange: nil), of: block)
            typed.append((character, own.run, own.change))
            offset += character.utf16.count
        }
        return PDFStyledText(typed, over: block)
    }

    /// Characters for a range counted the way AppKit counts.
    static func characters(_ range: NSRange, in text: String) -> Range<Int> {
        guard let own = Range(range, in: text) else { return 0 ..< 0 }
        let start = text.distance(from: text.startIndex, to: own.lowerBound)
        return start ..< start + text.distance(from: own.lowerBound, to: own.upperBound)
    }

    // MARK: - What a run looks like

    /// How each of a paragraph's runs is shown, worked out once when it opens.
    struct Looks {
        private struct Look {
            var fontName: String
            var emphasis: PDFFontEmbedder.Emphasis
            var size: CGFloat
            var color: PDFColor
            var lift: CGFloat
            /// What to add after each letter for the run to come out as wide on
            /// screen as it is on the page, for a letter one point high.
            var spacing: CGFloat
        }

        private let looks: [Look]
        /// The block's `trails`, less what the font on screen does by itself.
        let trails: [Int: CGFloat]

        init(_ block: PDFTextBlock) {
            let installed = PDFFontEmbedder.availableFonts()
            let lifts = block.lifts
            var names: [String: (name: String, emphasis: PDFFontEmbedder.Emphasis)] = [:]
            looks = block.allRuns.enumerated().map { index, run in
                let shown = names[run.font.baseFont] ?? Self.face(for: run.font, among: installed)
                names[run.font.baseFont] = shown
                let name = shown.name

                // The system's copy of a face is not the file's, a justified
                // line is wider than its letters, and TeX moves the pen for a
                // space. Whatever the reason, a run that is wider on screen
                // than on the page breaks somewhere the file won't.
                var spacing: CGFloat = 0
                let count = run.text.count
                if count > 0, run.renderedSize > 0, let font = NSFont(name: name, size: run.renderedSize) {
                    let natural = (run.text as NSString).size(withAttributes: [.font: font]).width
                    let wide = hypot(run.endpoint.x - run.origin.x, run.endpoint.y - run.origin.y)
                    let each = (wide - natural) / CGFloat(count) / run.renderedSize
                    spacing = min(0.4, max(-0.15, each))
                }
                return Look(
                    fontName: name, emphasis: run.isStroked ? .init(isThickened: true) : shown.emphasis, size: run.renderedSize, color: run.color, lift: lifts[index], spacing: spacing
                )
            }
            trails = Self.trails(of: block, in: looks)
        }

        /// A text view kerns a pair of letters whoever drew them, so where the
        /// page has done the same there is nothing to add.
        private static func trails(of block: PDFTextBlock, in looks: [Look]) -> [Int: CGFloat] {
            let text = Array(block.text)
            guard let sources = block.characterSources else { return [:] }
            var out: [Int: CGFloat] = [:]
            for (index, extra) in block.trails {
                let here = looks[sources[index].run], next = looks[sources[index + 1].run]
                var own: CGFloat = 0
                if here.fontName == next.fontName, abs(here.size - next.size) < 0.01,
                   let font = NSFont(name: here.fontName, size: here.size) {
                    func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
                    own = width(String([text[index], text[index + 1]])) - width(String(text[index])) - width(String(text[index + 1]))
                }
                if abs(extra - own) > 0.02 { out[index] = extra - own }
            }
            return out
        }

        private static func face(
            for font: PDFFontInfo, among installed: [PDFFontEmbedder.Choice]
        ) -> (name: String, emphasis: PDFFontEmbedder.Emphasis) {
            let own = PDFFontMetrics.systemName(for: font.baseFont)
            if NSFont(name: own, size: 12) != nil { return (own, .none) }
            guard let match = PDFFontEmbedder.closestMatch(to: font, among: installed) else { return ("Helvetica", .none) }
            return (match.postScriptName, .init(for: font, in: match))
        }

        func attributes(run: Int, change: PDFStyleChange, zoom: CGFloat) -> [NSAttributedString.Key: Any] {
            guard looks.indices.contains(run) else { return [:] }
            let look = looks[run]
            let size = max(1, (change.size ?? look.size) * zoom)
            let name = change.font?.postScriptName
                ?? change.reusing.map { PDFFontMetrics.systemName(for: $0.baseFont) } ?? look.fontName
            let color = change.color ?? look.color

            var out: [NSAttributedString.Key: Any] = [
                .font: NSFont(name: name, size: size) ?? .systemFont(ofSize: size),
                .foregroundColor: NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1),
            ]
            let emphasis = change.changesFace ? change.emphasis : look.emphasis
            // Negative is filled as well as outlined, in hundredths of the size.
            if emphasis.isThickened { out[.strokeWidth] = -PDFFontEmbedder.Emphasis.weight * 100 }
            if emphasis.isSlanted { out[.obliqueness] = PDFFontEmbedder.Emphasis.slant }
            if !change.changesFace, abs(look.spacing) > 0.0001 { out[.kern] = look.spacing * size }
            if abs(look.lift) > 0.01 {
                out[.baselineOffset] = look.lift * zoom * (change.size ?? look.size) / max(look.size, 0.01)
            }
            return out
        }
    }
}

extension PDFTextBlock {
    /// The characters that stand for the distance between two runs, and what
    /// that distance is, in points on the page.
    var gaps: [Int: CGFloat] {
        guard let sources = characterSources else { return [:] }
        let runs = allRuns
        var out: [Int: CGFloat] = [:]
        for (index, source) in sources.enumerated()
        where source.glyphs.isEmpty && !source.isJoint && source.run + 1 < runs.count {
            out[index] = max(0, runs[source.run + 1].origin.x - runs[source.run].endpoint.x)
        }
        return out
    }

    /// What is left over between the end of one run and the start of the next,
    /// by the character before it.
    var trails: [Int: CGFloat] {
        guard let sources = characterSources else { return [:] }
        let runs = allRuns
        var out: [Int: CGFloat] = [:]
        for (index, source) in sources.enumerated() where !source.glyphs.isEmpty && source.run + 1 < runs.count {
            guard source.glyphs.upperBound == runs[source.run].glyphs.count, source.part == source.parts - 1,
                  index + 1 < sources.count, sources[index + 1].run == source.run + 1,
                  sources[index + 1].line == source.line, !sources[index + 1].glyphs.isEmpty
            else { continue }
            let extra = runs[source.run + 1].origin.x - runs[source.run].endpoint.x
            if abs(extra) > 0.01 { out[index] = extra }
        }
        return out
    }

    /// How far each run sits above the line it is in, in points on the page.
    var lifts: [CGFloat] {
        lines.flatMap { line -> [CGFloat] in
            var counts: [(y: CGFloat, count: Int)] = []
            for run in line.runs {
                let count = run.text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
                if let index = counts.firstIndex(where: { abs($0.y - run.origin.y) < 0.01 * max(1, renderedSize) }) {
                    counts[index].count += count
                } else {
                    counts.append((run.origin.y, count))
                }
            }
            let most = counts.map(\.count).max() ?? 0
            let baseline = counts.first { $0.count == most }?.y ?? line.origin.y
            return line.runs.map { abs($0.angle) < 0.02 ? $0.origin.y - baseline : 0 }
        }
    }
}
