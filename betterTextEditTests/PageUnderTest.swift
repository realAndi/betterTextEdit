import CoreGraphics
import Foundation
import PDFKit

/// A page read exactly the way the editor reads one.
///
/// Every test that touches text goes through this rather than calling the
/// reader directly, so that what is being tested is the path the application
/// actually takes. A test that assembled blocks differently from
/// `PDFEditSession` would pass while the app was broken.
struct PageUnderTest {
    let data: Data
    let file: PDFFile
    let page: PDFValue
    let model: PDFPageText
    let lines: [PDFTextLine]
    let blocks: [PDFTextBlock]

    init?(data: Data, page index: Int) {
        guard let file = try? PDFFile(data: data), !file.isEncrypted,
              let page = file.pageReference(at: index)
        else { return nil }

        self.data = data
        self.file = file
        self.page = page
        model = PDFTextReader.read(page: page, in: file)
        lines = PDFTextLines.group(model.runs.filter(\.isVisible)).filter(\.isEditable)
        blocks = PDFTextBlocks.group(lines)
    }

    /// How many pages the file has, by PDFKit's count — the second opinion that
    /// makes "the parser found the pages" mean something.
    static func pageCount(of data: Data) -> Int {
        PDFDocument(data: data)?.pageCount ?? 0
    }

    /// Every page of a file, skipping any that won't read.
    static func pages(of data: Data) -> [PageUnderTest] {
        (0 ..< pageCount(of: data)).compactMap { PageUnderTest(data: data, page: $0) }
    }

    /// The result of committing an edit, as the session would.
    func applying(
        _ replacement: String,
        to block: PDFTextBlock,
        font: PDFFontEmbedder.Choice? = nil,
        size: CGFloat? = nil,
        color: PDFColor? = nil
    ) throws -> Data? {
        guard let plan = try PDFReflow.plan(
            for: block, replacement: replacement, font: font, size: size, color: color
        ) else { return nil }
        return try PDFTextRewriter.apply(plan, page: page, model: model, file: file).data
    }

    /// A retype as the session commits one: every character set the way it was,
    /// in a column if it outgrew its line, with another face standing in for
    /// the characters the paragraph's own fonts haven't got.
    func retyping(_ text: String, in block: PDFTextBlock) throws -> Data? {
        let styled = PDFStyledText(block).retyped(as: text)
        let fallback = PDFFontFallback(for: block, in: model)
        let frame = PDFReflow.frame(
            for: block, styled: styled, among: blocks, on: model.cropBox, fallback: fallback
        )
        guard let change = try PDFReflow.change(for: block, styled: styled, frame: frame, fallback: fallback)
        else { return nil }
        return try applying(change)
    }

    /// Whichever kind of change it turned out to be, written into the file.
    func applying(_ change: PDFTextChange) throws -> Data {
        var edit = PDFTextRewriter.PageEdit(page: page, model: model)
        switch change {
        case let .rewrite(plan): edit.rewrites = [plan]
        case let .promote(insertion): edit.insertions = [insertion]
        case let .delete(runs): edit.removing = runs
        }
        return try PDFTextRewriter.apply([edit], file: file).data
    }

    /// The result of putting text the document never had on the page, as the
    /// session would: laid out into the frame, appended as a stream of the
    /// page's own, and written in one batch.
    ///
    /// `PDFEditSession.insert` cannot be called from here — it is the view
    /// model, and the tests compile the engine rather than the application —
    /// so this is the same two steps in the same order, and `reopens` is the
    /// check it makes on what comes back before putting it on screen.
    func adding(
        _ text: String,
        in frame: PDFTextFrame,
        font: PDFFontEmbedder.Choice?,
        size: CGFloat,
        color: PDFColor = .black
    ) throws -> Data? {
        guard let plan = try PDFReflow.insertion(
            text: text, frame: frame, size: size, color: color, font: font
        ) else { return nil }
        return try PDFTextRewriter.apply(plan, page: page, model: model, file: file).data
    }

    /// The frame a retype is committed with, as the session works it out: the
    /// one a drag handed in, or the column inferred for a paragraph of one line
    /// that has just outgrown itself or been asked for an alignment.
    ///
    /// The function `PDFEditSession.commit` calls, rather than a copy of what
    /// it does — the session is the view model and is not compiled in here, so
    /// a copy would go on passing after the shipped one had drifted away from
    /// it. Only the page it is asked about is supplied here.
    func frame(
        for block: PDFTextBlock,
        typing replacement: String,
        dragged: PDFTextFrame? = nil
    ) -> PDFTextFrame? {
        PDFReflow.frame(
            for: block, typing: replacement, dragged: dragged, among: blocks, on: model.cropBox
        )
    }

    /// Whether an edited file passes the check `PDFEditSession.adopt` makes
    /// before anything is put on screen: PDFKit opens it, it still has the
    /// pages it had, and the engine can read it again.
    static func reopens(_ data: Data, pages: Int) -> Bool {
        guard let document = PDFDocument(data: data), document.pageCount == pages,
              (try? PDFFile(data: data)) != nil
        else { return false }
        return true
    }

    /// The block a test should pick on: the one with the most lines, because
    /// reflow only has anything to do above one.
    var tallestBlock: PDFTextBlock? {
        blocks.max { $0.lines.count < $1.lines.count }
    }

    /// The page's paragraphs whether or not the editor would offer them.
    ///
    /// A line is only offered when its font states a mapping back from its own
    /// codes, because retyping one that doesn't means writing bytes nobody can
    /// check against what was typed. Deleting a paragraph asks that font for
    /// nothing, so those pages can still take that one edit — and this is the
    /// only way to reach one of them from here.
    var unfilteredBlocks: [PDFTextBlock] {
        PDFTextBlocks.group(PDFTextLines.group(model.runs.filter(\.isVisible)))
    }
}

// MARK: - Building a change a font can actually set

enum Retyping {
    /// A longer version of a paragraph, built only out of words it already
    /// contains.
    ///
    /// Typing something new is how a person edits and the wrong way to write a
    /// test. Fonts in a PDF are nearly always *subsets*, carrying glyphs only
    /// for the characters the page already used — a page reading "Invoice" has
    /// no "z" — so an invented sentence fails on a missing glyph, which is
    /// correct behaviour and has nothing to do with what is being tested.
    /// Reusing the paragraph's own words cannot hit that.
    static func longer(_ text: String) -> String? {
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        guard let index = words.firstIndex(where: { $0.count >= 4 }) else { return nil }
        var out = words.map(String.init)
        out.insert(out[index], at: index)
        return out.joined(separator: " ")
    }

    /// The same paragraph with its last line's characters reversed.
    ///
    /// The point is that it is exactly as wide: a line's advance is the sum of
    /// its glyphs', which does not depend on their order. So the paragraph
    /// rewraps to the same number of lines in the same places, only one line is
    /// rewritten, and anything that moves on the page moved because the rewrite
    /// disturbed it rather than because the text got longer.
    static func lastLineReversed(_ block: PDFTextBlock) -> String? {
        guard let last = block.lines.last?.text else { return nil }
        let trimmed = last.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 3 else { return nil }
        let reversed = String(trimmed.reversed())
        guard reversed != trimmed, let range = block.text.range(of: trimmed, options: .backwards)
        else { return nil }
        return block.text.replacingCharacters(in: range, with: reversed)
    }
}

// MARK: - Looking at the page

/// A page rendered to pixels, for asking what actually changed.
struct RenderedPage {
    let width: Int
    let height: Int
    let scale: CGFloat
    let pixels: [UInt8]

    init?(data: Data, page index: Int, scale: CGFloat = 2) {
        guard let document = PDFDocument(data: data), let page = document.page(at: index)
        else { return nil }

        let box = page.bounds(for: .mediaBox)
        let width = Int((box.width * scale).rounded())
        let height = Int((box.height * scale).rounded())
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        page.draw(with: .mediaBox, to: context)

        guard let raw = context.data else { return nil }
        self.width = width
        self.height = height
        self.scale = scale
        pixels = Array(UnsafeBufferPointer(
            start: raw.bindMemory(to: UInt8.self, capacity: width * height * 4),
            count: width * height * 4
        ))
    }

    /// How many pixels in a region are darker than the paper.
    ///
    /// The question "is this actually drawn" cannot be answered by reading the
    /// text back — text that is clipped away extracts perfectly — so it is
    /// answered by looking at the page.
    func ink(in area: CGRect) -> Int {
        let low = max(0, Int(((CGFloat(height) / scale - area.maxY) * scale).rounded(.down)))
        let high = min(height - 1, Int(((CGFloat(height) / scale - area.minY) * scale).rounded(.up)))
        let left = max(0, Int((area.minX * scale).rounded(.down)))
        let right = min(width - 1, Int((area.maxX * scale).rounded(.up)))
        guard low <= high, left <= right else { return 0 }

        var count = 0
        for y in low ... high {
            for x in left ... right {
                let index = (y * width + x) * 4
                if pixels[index] < 200 || pixels[index + 1] < 200 || pixels[index + 2] < 200 {
                    count += 1
                }
            }
        }
        return count
    }

    /// How many pixels differ from another rendering of the same page, ignoring
    /// everything inside `except` — which is stated in PDF page coordinates,
    /// y up from the bottom left.
    ///
    /// A count rather than a yes-or-no, because "seventeen pixels moved" and
    /// "the bottom half of the page moved" are different bugs and a test that
    /// says only "different" makes you go and find out which.
    func differences(from other: RenderedPage, ignoring except: CGRect) -> Int {
        guard width == other.width, height == other.height else { return width * height }

        // Page space is y-up and the bitmap is y-down, so the excluded band has
        // to be turned over before it means anything here.
        let low = Int(((CGFloat(height) / scale - except.maxY) * scale).rounded(.down)) - 1
        let high = Int(((CGFloat(height) / scale - except.minY) * scale).rounded(.up)) + 1
        let left = Int((except.minX * scale).rounded(.down)) - 1
        let right = Int((except.maxX * scale).rounded(.up)) + 1

        var count = 0
        for y in 0 ..< height {
            let inBand = y >= low && y <= high
            for x in 0 ..< width {
                if inBand, x >= left, x <= right { continue }
                let index = (y * width + x) * 4
                if pixels[index] != other.pixels[index]
                    || pixels[index + 1] != other.pixels[index + 1]
                    || pixels[index + 2] != other.pixels[index + 2] {
                    count += 1
                }
            }
        }
        return count
    }
}
