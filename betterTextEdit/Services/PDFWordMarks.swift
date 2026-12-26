import CoreGraphics
import Foundation

/// A line or a box the page draws, which may be there for the sake of some
/// words.
///
/// There is no underlined text in a PDF. There is text, and somewhere else in
/// the page there is a line that happens to pass beneath it. Nothing says the
/// two have anything to do with each other, so an edit that moves the words and
/// knows only about words leaves the line where it was, under something else.
struct PDFPageMark {
    enum Shape {
        /// Filled: an underline as often as not, or the tint behind a phrase.
        case box
        /// Stroked from one side to the other.
        case rule
    }

    var shape: Shape
    /// In page space. A rule has no height.
    var bounds: CGRect
    var container: PDFContentContainer
    /// The operators that make the shape, and not the one that paints it, which
    /// may be painting others.
    var range: Range<Int>
    var ctm: CGAffineTransform
    var color: PDFColor
    var lineWidth: CGFloat
    /// Which of the page's clips it is seen through, outermost first.
    var clips: [Int] = []

    /// The same shape somewhere else, in the coordinates it was drawn in.
    /// Nowhere is a path with a single point in it, which paints nothing and
    /// still leaves the painting operator something to paint.
    func operators(for boxes: [CGRect]) -> String {
        let number = PDFObjectWriter.number
        let determinant = ctm.a * ctm.d - ctm.b * ctm.c
        let back = abs(determinant) > 1e-12 ? ctm.inverted() : .identity
        guard !boxes.isEmpty else {
            let point = bounds.origin.applying(back)
            return "\(number(point.x)) \(number(point.y)) m"
        }
        return boxes.map { box in
            switch shape {
            case .box:
                let own = box.applying(back)
                return "\(number(own.minX)) \(number(own.minY)) \(number(own.width)) \(number(own.height)) re"
            case .rule:
                let from = CGPoint(x: box.minX, y: box.midY).applying(back)
                let to = CGPoint(x: box.maxX, y: box.midY).applying(back)
                return "\(number(from.x)) \(number(from.y)) m \(number(to.x)) \(number(to.y)) l"
            }
        }.joined(separator: " ")
    }
}

/// Something on the page that can be moved without knowing what it is: a
/// picture, a drawing, or a window the page draws through.
///
/// The windows matter as much as anything. A line under a heading is as often
/// as not a much taller box seen through a slit. Move the box and leave the
/// slit, and there is no line.
struct PDFPageShape {
    var bounds: CGRect
    var container: PDFContentContainer
    /// From the start of its first operator to the end of its last. Nil for
    /// what isn't on the page to be moved, like a form's own edge.
    var range: Range<Int>?
    var ctm: CGAffineTransform
    /// Which of the page's clips it is seen through, outermost first.
    var clips: [Int] = []

    /// What to put before it and after it for it to be drawn somewhere else
    /// and nothing else to have changed.
    func operators(movingBy delta: CGPoint) -> (before: String, after: String)? {
        var linear = ctm
        linear.tx = 0
        linear.ty = 0
        guard range != nil, abs(linear.a * linear.d - linear.b * linear.c) > 1e-12 else { return nil }
        let own = delta.applying(linear.inverted())
        let number = PDFObjectWriter.number
        return ("1 0 0 1 \(number(own.x)) \(number(own.y)) cm\n", "\n1 0 0 1 \(number(-own.x)) \(number(-own.y)) cm\n")
    }
}

extension PDFParagraphSetter {
    /// Where something drawn over, under or behind some of the paragraph's
    /// words has to go to stay with them.
    ///
    /// Nil where it isn't there for any words of this paragraph's, or where the
    /// words haven't moved. Empty where the words are gone. More than one where
    /// they now run from the end of one line onto the next.
    func following(_ box: CGRect) -> [CGRect]? {
        guard let marked = words(marked: box) else { return nil }
        let block = self.block

        // The words as they are now: what is left of them and whatever was
        // typed on to them, or whatever was typed in their place.
        let left = atoms.indices.filter {
            atoms[$0].kind == .ink && atoms[$0].sources.map { $0.overlaps(marked.characters) } == true
        }
        var now: Range<Int>
        if let first = left.first, let last = left.last {
            now = first ..< last + 1
            while now.lowerBound > 0, isTyped(now.lowerBound - 1) { now = now.lowerBound - 1 ..< now.upperBound }
            while now.upperBound < atoms.count, isTyped(now.upperBound) { now = now.lowerBound ..< now.upperBound + 1 }
        } else {
            let before = atoms.lastIndex { ($0.sources?.upperBound ?? .max) <= marked.characters.lowerBound }
            let after = atoms.firstIndex { ($0.sources?.lowerBound ?? -1) >= marked.characters.upperBound }
            let from = before.map { $0 + 1 } ?? 0
            now = from ..< max(from, after ?? atoms.count)
        }

        var out: [(from: CGPoint, to: CGPoint)] = []
        for line in lines {
            let shared = line.ink.clamped(to: now)
            guard let first = shared.first(where: { atoms[$0].kind == .ink }),
                  let last = shared.last(where: { atoms[$0].kind == .ink })
            else { continue }
            let pens = pens(of: line)
            let end = pens[last - line.atoms.lowerBound] + atoms[last].advance
            out.append((
                CGPoint(x: pens[first - line.atoms.lowerBound], y: line.y).applying(block.textToPage),
                CGPoint(x: end, y: line.y).applying(block.textToPage)
            ))
        }
        guard let first = out.first, let last = out.last else { return [] }

        let same = out.count == 1 && abs(first.from.x - marked.from.x) < 0.02
            && abs(last.to.x - marked.to.x) < 0.02 && abs(first.from.y - marked.from.y) < 0.02
        guard !same else { return nil }

        return out.enumerated().map { index, stretch in
            // As far past the words on either side as it was.
            let from = stretch.from.x + (index == 0 ? box.minX - marked.from.x : 0)
            let to = stretch.to.x + (index == out.count - 1 ? box.maxX - marked.to.x : 0)
            return CGRect(
                x: from, y: stretch.from.y + box.minY - marked.from.y, width: max(0, to - from), height: box.height
            )
        }
    }

    /// Which of the paragraph's characters something was drawn for, and how
    /// high it is above their baseline, as a fraction of their size.
    func marked(_ box: CGRect) -> (characters: Range<Int>, height: CGFloat)? {
        words(marked: box).map { ($0.characters, (box.midY - $0.from.y) / max(block.renderedSize, 0.01)) }
    }

    /// Whether something was drawn for words of this paragraph's.
    func covers(_ box: CGRect) -> Bool { words(marked: box) != nil }

    private func isTyped(_ index: Int) -> Bool { atoms[index].kind == .ink && atoms[index].sources == nil }

    /// The words something was drawn for: ones it starts and stops with.
    ///
    /// That is the whole of the evidence, and it has to be. A rule across a
    /// table, a box round a page and the shading behind a cell all pass under
    /// words as well, and what tells them apart is that they go on past them.
    private func words(marked box: CGRect) -> (characters: Range<Int>, from: CGPoint, to: CGPoint)? {
        let toPage = block.textToPage
        guard toPage.a > 0, toPage.d > 0, abs(toPage.b) < 1e-4 * toPage.a else { return nil }

        for (index, line) in block.lines.enumerated() {
            let em = line.renderedSize
            guard em > 0, let places = inkPlaces(ofLine: index), let any = places.first else { continue }
            let baseline = any.from.y
            guard box.height <= em * 1.9, box.minY >= baseline - em * 0.8, box.maxY <= baseline + em * 1.6,
                  ((box.midY - baseline) / em) > -0.5, ((box.midY - baseline) / em) < 0.95
            else { continue }

            let under = places.filter { ($0.from.x + $0.to.x) / 2 >= box.minX && ($0.from.x + $0.to.x) / 2 <= box.maxX }
            guard let first = under.first, let last = under.last,
                  abs(first.from.x - box.minX) <= em * 0.35, abs(last.to.x - box.maxX) <= em * 0.35
            else { continue }
            return (first.character ..< last.character + 1, first.from, last.to)
        }
        return nil
    }
}

/// The links, highlights and rules a reader keeps apart from the page.
enum PDFWordAnnotations {
    /// Moves the ones that were put on words that have moved.
    ///
    /// `drop` is for the ones on part of a page that is moving as a whole, and
    /// on no words in particular.
    static func follow(
        _ paragraphs: [PDFParagraphSetter], deleting: [PDFParagraphSetter],
        drop: (band: CGRect, by: CGFloat)? = nil,
        onPage page: PDFValue, in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) {
        guard !paragraphs.isEmpty || !deleting.isEmpty,
              var dictionary = writer.current(page).dictionaryValue, let stated = dictionary["Annots"]
        else { return }
        var entries: [PDFValue] = writer.current(stated).asArray
        var added: [PDFValue] = []
        var gone = Set<Int>()
        var isListChanged = false

        for (index, entry) in entries.enumerated() {
            guard var annotation = writer.current(entry).dictionaryValue,
                  let kind = file.resolve(annotation["Subtype"]).nameValue,
                  ["Link", "Highlight", "Underline", "StrikeOut", "Squiggly"].contains(kind)
            else { continue }
            func numbers(_ key: String) -> [CGFloat] {
                file.resolve(annotation[key]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            }
            let quads = stride(from: 0, to: numbers("QuadPoints").count / 8 * 8, by: 8).map { start -> CGRect in
                let own = numbers("QuadPoints")[start ..< start + 8]
                let xs = stride(from: start, to: start + 8, by: 2).map { own[$0] }
                let ys = stride(from: start + 1, to: start + 8, by: 2).map { own[$0] }
                return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            }
            let rect = numbers("Rect")
            guard rect.count == 4 else { continue }
            let whole = CGRect(
                x: min(rect[0], rect[2]), y: min(rect[1], rect[3]),
                width: abs(rect[2] - rect[0]), height: abs(rect[3] - rect[1])
            )

            // A link on a paragraph that has gone is a place to click with
            // nothing there. A comment is something somebody said, and is left.
            if kind == "Link", deleting.contains(where: { $0.covers(whole) }) {
                gone.insert(index)
                continue
            }

            var moved = false
            let boxes = (quads.isEmpty ? [whole] : quads).flatMap { box -> [CGRect] in
                for paragraph in paragraphs {
                    guard let now = paragraph.following(box) else { continue }
                    moved = true
                    return now
                }
                return [box]
            }
            if !moved, let drop, drop.band.contains(CGPoint(x: whole.midX, y: whole.midY)) {
                let down = { (box: CGRect) in box.offsetBy(dx: 0, dy: -drop.by) }
                PDFAnnotationWriter.place(
                    &annotation, over: quads.isEmpty ? [down(whole)] : quads.map(down), from: quads, in: file, into: &writer
                )
                if let number = entry.referenceValue?.number {
                    writer.set(number, to: .dictionary(annotation))
                } else {
                    entries[index] = .dictionary(annotation)
                    isListChanged = true
                }
                continue
            }
            guard moved else { continue }
            guard let first = boxes.first else {
                if kind == "Link" { gone.insert(index) }
                continue
            }

            if kind == "Link", quads.isEmpty {
                // One rectangle to a link, so one link to a line.
                for box in boxes.dropFirst() {
                    var copy = annotation
                    PDFAnnotationWriter.distinguish(&copy)
                    copy["Rect"] = PDFAnnotationWriter.rectangle(box)
                    added.append(writer.add(.dictionary(copy)))
                }
                annotation["Rect"] = PDFAnnotationWriter.rectangle(first)
            } else {
                PDFAnnotationWriter.place(&annotation, over: boxes, from: quads, in: file, into: &writer)
            }
            if let number = entry.referenceValue?.number {
                writer.set(number, to: .dictionary(annotation))
            } else {
                entries[index] = .dictionary(annotation)
                isListChanged = true
            }
        }

        guard isListChanged || !added.isEmpty || !gone.isEmpty else { return }
        let list = PDFValue.array(entries.enumerated().filter { !gone.contains($0.offset) }.map(\.element) + added)
        if let number = stated.referenceValue?.number {
            writer.set(number, to: list)
        } else if let number = page.referenceValue?.number {
            dictionary["Annots"] = list
            writer.set(number, to: .dictionary(dictionary))
        }
    }
}
