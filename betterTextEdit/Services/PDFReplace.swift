import CoreGraphics
import Foundation

/// Finding a phrase in the text this engine reconstructed, and setting another
/// one in its place.
///
/// The find bar's matches come from PDFKit, which reads a page in order to show
/// it. None of them are used here. A phrase can only be rewritten where it falls
/// inside a paragraph this engine put back together and trusts — one whose font
/// states a dependable mapping back from its own codes, whose geometry it can
/// re-lay, and which can spell what is going in — so the search is run again
/// over the engine's own model of the page, and it is that result which is
/// replaced.
///
/// What cannot be replaced is counted rather than passed over. The text the
/// editor never offers — the OCR layer under a scan, a subset font that says
/// nothing about its own codes — is searched too, and every hit in it is one the
/// caller is told about and told it cannot have. A replace-all that quietly did
/// eleven of fourteen would be worse than one that refused all fourteen: the
/// three left behind are the ones nobody would go looking for.
enum PDFReplace {
    // MARK: - What a search found

    /// Why an occurrence will not be rewritten.
    enum Refusal: Hashable {
        /// It sits in text the editor never offers — a font with no dependable
        /// way back from its own codes, or glyphs that are drawn to nobody.
        /// Rewriting either changes what the file says without changing what it
        /// shows.
        case untrustedText
        /// It runs out of one paragraph and into the next. A rewrite is of one
        /// paragraph, rewrapped to one column; a phrase lying across two has no
        /// single column to be set in.
        case spansBlocks
        /// The paragraph's own font has no glyph for something in the
        /// replacement. Nearly every font in a PDF is a subset carrying only the
        /// characters the page already used, so a page reading "Invoice" has no
        /// "z".
        case cannotSet
        /// Nothing on the page says where it is. An occurrence is named by
        /// where its glyphs landed, and one whose text cannot be walked back to
        /// them cannot be told apart from the others — so the highlight names
        /// nothing, and rewriting some other occurrence instead would edit a
        /// paragraph nobody pointed at.
        case cannotPlace

        /// How it reads when the bar has to say why.
        var reason: String {
            switch self {
            case .untrustedText: "in text that can’t be rewritten"
            case .spansBlocks: "across two paragraphs"
            case .cannotSet: "in a font that has no glyph for it"
            case .cannotPlace: "where the engine couldn’t tell which one is highlighted"
            }
        }
    }

    /// One occurrence of the query on one page.
    struct Occurrence {
        var page: Int
        /// The paragraph the whole of it lies in, and where in that paragraph's
        /// own text. Both nil for one the engine has no paragraph for: text it
        /// does not trust, or a phrase running out of one paragraph into the
        /// next.
        var block: PDFTextBlock?
        var range: Range<String.Index>?
        /// Where its glyphs landed, in the page's own coordinates. Null when the
        /// paragraph's text could not be walked back to the glyphs that drew it,
        /// which leaves it findable but not nameable by position.
        var bounds: CGRect = .null
        /// Why it will not be rewritten, or nil if it will.
        var refusal: Refusal?

        var isReplaceable: Bool { refusal == nil }
    }

    /// What one round of replacing did.
    ///
    /// The counts are the point. `replaced`, `settled` and `refused` together
    /// are every occurrence the engine found, so the caller can say "twelve of
    /// fourteen" and have the two numbers mean something to each other.
    struct Outcome {
        /// The file with the replacements in it, or nil when none were made.
        var data: Data?
        var replaced = 0
        /// The ones that already read as the replacement — a case-insensitive
        /// round whose replacement matches the spelling on the page. Found and
        /// left alone, and no bytes: counted apart from `replaced` so that what
        /// is reported and what the undo stack holds cannot disagree.
        var settled = 0
        /// The ones found and turned down, by why.
        var refused: [Refusal: Int] = [:]

        var refusedCount: Int { refused.values.reduce(0, +) }
        var found: Int { replaced + settled + refusedCount }
    }

    // MARK: - Replacing

    /// Replaces every occurrence the engine trusts, everywhere in the document,
    /// in one write.
    ///
    /// One write rather than one per paragraph or one per page. The rewriter
    /// takes every page's edits together, splices them all against the bytes
    /// they were measured against, and appends a single incremental revision —
    /// which is what makes a replace-all one step back rather than a run of
    /// them, and what stops a font used on four pages being embedded four times.
    static func all(
        of query: String,
        with replacement: String,
        matchingCase: Bool,
        in file: PDFFile
    ) throws -> Outcome {
        var outcome = Outcome()
        guard !query.isEmpty else { return outcome }

        var edits: [PDFTextRewriter.PageEdit] = []
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            let model = PDFTextReader.read(page: page, in: file)
            let reading = reading(of: model)
            let found = occurrences(of: query, on: index, in: reading, matchingCase: matchingCase)

            for occurrence in found {
                guard let refusal = occurrence.refusal else { continue }
                outcome.refused[refusal, default: 0] += 1
            }

            var edit = PDFTextRewriter.PageEdit(page: page, model: model)
            for block in reading.blocks {
                let hits = found.compactMap { $0.block?.id == block.id ? $0.range : nil }
                guard !hits.isEmpty else { continue }

                // Every hit in one paragraph becomes one rewritten string. Four
                // separate rewrites of the same operators would be four splices
                // at the same bytes, which the writer refuses outright — and
                // rightly, since the second would be aimed at bytes the first
                // had moved.
                let text = rewritten(block.text, replacing: hits, with: replacement)
                switch rewrite(block, saying: text, among: reading.blocks, on: model.cropBox) {
                case .refused:
                    outcome.refused[.cannotSet, default: 0] += hits.count
                case .settled:
                    outcome.settled += hits.count
                case let .change(change):
                    outcome.replaced += hits.count
                    add(change, to: &edit)
                }
            }
            if !edit.isEmpty { edits.append(edit) }
        }

        guard !edits.isEmpty else { return outcome }
        outcome.data = try PDFTextRewriter.apply(edits, file: file).data
        return outcome
    }

    /// Replaces the one occurrence nearest a box on a page.
    ///
    /// The box is where the bar has the current match highlighted, in the page's
    /// own coordinates — the one thing PDFKit and this engine agree about.
    /// Naming the occurrence by where it is rather than by which number it is
    /// means the two never have to agree on how many there are or on what counts
    /// as one, and a match this engine cannot place is reported rather than
    /// answered by replacing a different one.
    static func one(
        of query: String,
        with replacement: String,
        matchingCase: Bool,
        near box: CGRect,
        onPage index: Int,
        in file: PDFFile
    ) throws -> Outcome {
        var outcome = Outcome()
        guard !query.isEmpty, let page = file.pageReference(at: index) else { return outcome }

        let model = PDFTextReader.read(page: page, in: file)
        let reading = reading(of: model)
        let found = occurrences(of: query, on: index, in: reading, matchingCase: matchingCase)
        guard let occurrence = nearest(box, among: found) else {
            // Found, and not one of them placeable. One refusal rather than one
            // per occurrence: this is a round about the single match the bar
            // has highlighted.
            if !found.isEmpty { outcome.refused[.cannotPlace, default: 0] = 1 }
            return outcome
        }

        guard occurrence.isReplaceable, let block = occurrence.block, let range = occurrence.range
        else {
            outcome.refused[occurrence.refusal ?? .spansBlocks, default: 0] = 1
            return outcome
        }

        let text = rewritten(block.text, replacing: [range], with: replacement)
        switch rewrite(block, saying: text, among: reading.blocks, on: model.cropBox) {
        case .refused:
            outcome.refused[.cannotSet, default: 0] = 1
        case .settled:
            outcome.settled = 1
        case let .change(change):
            outcome.replaced = 1
            var edit = PDFTextRewriter.PageEdit(page: page, model: model)
            add(change, to: &edit)
            outcome.data = try PDFTextRewriter.apply([edit], file: file).data
        }
        return outcome
    }

    /// What has to happen to a paragraph for it to say something else.
    private enum Rewrite {
        case change(PDFTextChange)
        /// Nothing: the rewrap came back with the lines already on the page,
        /// which is what a replacement reading the same as what it replaced
        /// amounts to.
        case settled
        /// The paragraph's own face cannot spell it.
        case refused
    }

    /// The frame is asked for rather than left alone because a paragraph of one
    /// line was never wrapped to a column: a longer phrase put into one has
    /// nothing to break against and would be set as a single line running off
    /// the page. It is the same question `PDFEditSession.commit` asks, through
    /// the same door, so a replace breaks where a retype would have.
    private static func rewrite(
        _ block: PDFTextBlock,
        saying text: String,
        among blocks: [PDFTextBlock],
        on page: CGRect
    ) -> Rewrite {
        do {
            guard let change = try PDFReflow.change(
                for: block,
                replacement: text,
                frame: PDFReflow.frame(for: block, typing: text, among: blocks, on: page),
                font: nil,
                size: nil,
                color: nil
            ) else { return .settled }
            return .change(change)
        } catch {
            // The face cannot say it. Turned down rather than thrown: a
            // replace-all reports what it did, and stopping at the first
            // awkward paragraph would leave every later one unexamined and
            // uncounted.
            return .refused
        }
    }

    private static func add(_ change: PDFTextChange, to edit: inout PDFTextRewriter.PageEdit) {
        switch change {
        case let .rewrite(plan): edit.rewrites.append(plan)
        case let .promote(insertion): edit.insertions.append(insertion)
        case let .delete(runs): edit.removing.append(contentsOf: runs)
        }
    }

    /// A paragraph's text with every hit in it swapped.
    ///
    /// Back to front, so an earlier splice cannot move a range a later one is
    /// aimed at — the same reason the rewriter splices its bytes that way.
    private static func rewritten(
        _ text: String,
        replacing hits: [Range<String.Index>],
        with replacement: String
    ) -> String {
        var out = text
        for hit in hits.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            out.replaceSubrange(hit, with: replacement)
        }
        return out
    }

    /// The occurrence a highlighted match names: the one whose glyphs overlap it
    /// most, and failing any overlap the one nearest it.
    ///
    /// Nil where none of them was placed at all. The highlight is the only thing
    /// naming which occurrence this is, so a page it cannot be measured against
    /// names none of them — and answering with the first would rewrite an
    /// occurrence the user is not looking at.
    private static func nearest(_ box: CGRect, among found: [Occurrence]) -> Occurrence? {
        let placed = found.filter { !$0.bounds.isNull }
        func overlap(_ occurrence: Occurrence) -> CGFloat {
            let shared = occurrence.bounds.intersection(box)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        if let best = placed.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 { return best }

        func distance(_ occurrence: Occurrence) -> CGFloat {
            hypot(occurrence.bounds.midX - box.midX, occurrence.bounds.midY - box.midY)
        }
        return placed.min { distance($0) < distance($1) }
    }

    // MARK: - Searching one page

    /// Every occurrence of the query on one page, in reading order.
    static func occurrences(
        of query: String,
        on index: Int,
        in model: PDFPageText,
        matchingCase: Bool
    ) -> [Occurrence] {
        occurrences(of: query, on: index, in: reading(of: model), matchingCase: matchingCase)
    }

    private static func occurrences(
        of query: String,
        on index: Int,
        in reading: Reading,
        matchingCase: Bool
    ) -> [Occurrence] {
        let wanted = folded(query)
        var out: [Occurrence] = []

        let paragraphs = scan(reading.blocks)
        for hit in hits(of: wanted, in: paragraphs, matchingCase: matchingCase) {
            let owner = paragraphs.owner[hit.lowerBound]
            // Characters of one paragraph are contiguous and the space between
            // two of them belongs to neither, so agreeing ends is the whole
            // test: nothing can lie between them but the paragraph itself.
            guard owner >= 0, paragraphs.owner[hit.upperBound - 1] == owner else {
                out.append(Occurrence(
                    page: index, bounds: bounds(hit, in: paragraphs), refusal: .spansBlocks
                ))
                continue
            }
            let block = reading.blocks[owner]
            let text = block.text
            out.append(Occurrence(
                page: index,
                block: block,
                range: text.index(text.startIndex, offsetBy: paragraphs.offset[hit.lowerBound])
                    ..< text.index(text.startIndex, offsetBy: paragraphs.offset[hit.upperBound - 1] + 1),
                bounds: bounds(hit, in: paragraphs)
            ))
        }

        let rest = scan(reading.opaque)
        for hit in hits(of: wanted, in: rest, matchingCase: matchingCase) {
            out.append(Occurrence(
                page: index, bounds: bounds(hit, in: rest), refusal: .untrustedText
            ))
        }
        return out
    }

    /// A page split into what the editor offers and what it does not.
    private struct Reading {
        /// Exactly the paragraphs `PDFEditSession` puts on screen, assembled the
        /// same way — so what a replace rewrites is what the user could have
        /// clicked on and retyped by hand.
        var blocks: [PDFTextBlock] = []
        /// Everything else the page says: lines dropped for a font that states
        /// no way back from its own codes, and glyphs painted in a mode that
        /// shows nobody anything. Searched all the same.
        var opaque: [PDFTextLine] = []
    }

    private static func reading(of model: PDFPageText) -> Reading {
        let visible = PDFTextLines.group(model.runs.filter(\.isVisible))
        return Reading(
            blocks: PDFTextBlocks.group(visible.filter(\.isEditable)),
            opaque: visible.filter { !$0.isEditable }
                + PDFTextLines.group(model.runs.filter { !$0.isVisible })
        )
    }

    /// The paragraphs of a page the editor offers, assembled the way it
    /// assembles them.
    ///
    /// The same door a replace goes through rather than a second grouping of
    /// the same lines, so anything else that wants a page's trusted text —
    /// `PDFLinkWriter`, looking for addresses — reads exactly what a replace
    /// would have rewritten. Two groupings that drifted apart would put a link
    /// over words a rewrite would then decline to touch.
    static func blocks(of model: PDFPageText) -> [PDFTextBlock] {
        reading(of: model).blocks
    }

    // MARK: - The page as one run of characters

    /// The page's text laid end to end, with where each character came from and
    /// where it landed.
    ///
    /// Line endings are folded to spaces and paragraphs are joined by one, so a
    /// phrase reads across a break the way it reads on the page — which is what
    /// lets a search find "annual report" that the writer wrapped after
    /// "annual". The folding is length-preserving on purpose: every character
    /// here still points at the character it came from, which is what lets a hit
    /// found in this be spliced into the paragraph's own text.
    private struct Scan {
        var characters: [Character] = []
        /// Which paragraph each character belongs to, or -1 for the space put
        /// between two of them and for text no paragraph was made of.
        var owner: [Int] = []
        /// How far into that paragraph's own text it sits.
        var offset: [Int] = []
        /// Where its glyph was drawn, or nil for a character the page positioned
        /// rather than drew.
        var box: [CGRect?] = []

        mutating func append(_ text: String, owner index: Int, boxes: [CGRect?]) {
            for (position, character) in text.enumerated() {
                characters.append(character.isNewline ? " " : character)
                owner.append(index)
                offset.append(position)
                box.append(position < boxes.count ? boxes[position] : nil)
            }
        }

        mutating func separate() {
            characters.append(" ")
            owner.append(-1)
            offset.append(0)
            box.append(nil)
        }
    }

    private static func scan(_ blocks: [PDFTextBlock]) -> Scan {
        var out = Scan()
        for (index, block) in blocks.enumerated() {
            if index > 0 { out.separate() }
            out.append(block.text, owner: index, boxes: boxes(of: block))
        }
        return out
    }

    private static func scan(_ lines: [PDFTextLine]) -> Scan {
        var out = Scan()
        for (index, line) in lines.enumerated() {
            if index > 0 { out.separate() }
            out.append(line.text, owner: -1, boxes: boxes(of: line) ?? [])
        }
        return out
    }

    private static func folded(_ query: String) -> [Character] {
        query.map { $0.isNewline ? " " : $0 }
    }

    /// Every place the query reads, left to right, without overlaps.
    private static func hits(of query: [Character], in scan: Scan, matchingCase: Bool) -> [Range<Int>] {
        guard !query.isEmpty, scan.characters.count >= query.count else { return [] }
        var out: [Range<Int>] = []
        var start = 0
        while start <= scan.characters.count - query.count {
            guard matches(query, in: scan.characters, at: start, matchingCase: matchingCase) else {
                start += 1
                continue
            }
            out.append(start ..< start + query.count)
            start += query.count
        }
        return out
    }

    private static func matches(
        _ query: [Character],
        in text: [Character],
        at start: Int,
        matchingCase: Bool
    ) -> Bool {
        for position in query.indices {
            let here = text[start + position]
            let wanted = query[position]
            if here == wanted { continue }
            guard !matchingCase, here.lowercased() == wanted.lowercased() else { return false }
        }
        return true
    }

    private static func bounds(_ hit: Range<Int>, in scan: Scan) -> CGRect {
        var out = CGRect.null
        for position in hit {
            guard let box = scan.box[position] else { continue }
            out = out.union(box)
        }
        return out
    }

    // MARK: - Back from text to glyphs

    /// Where one character of a paragraph's text was drawn, and by which of its
    /// lines.
    struct Placement {
        /// Nil for a character the page positioned rather than drew: the space
        /// a line reader put back where the writer made a gap, and the one two
        /// lines were joined with.
        var box: CGRect?
        /// Which line drew it, or -1 for the character standing between two of
        /// them, which belongs to neither.
        var line: Int
    }

    /// Where each character of a paragraph's text was drawn.
    ///
    /// Walked rather than worked out again. The text was assembled from the
    /// lines by `PDFTextBlocks`, which decides at every break whether the writer
    /// meant it and puts a space, a line ending, or nothing at all in its place;
    /// consuming the line texts out of the finished paragraph recovers those
    /// decisions instead of making them a second time, so the two cannot drift
    /// apart. Anything that fails to line up gives up rather than guesses — a
    /// box in the wrong place would name the wrong occurrence, and replacing the
    /// wrong occurrence is worse than refusing.
    ///
    /// One entry per `Character` of the paragraph's own text, which is what
    /// makes a range found in that text an index into this. The break that
    /// costs nothing — a word the writer hyphenated across two lines — costs
    /// nothing here either, so an address that wraps at a hyphen is as
    /// contiguous in this as it reads on the page.
    static func placements(of block: PDFTextBlock) -> [Placement] {
        var out: [Placement] = []
        var rest = Substring(block.text)
        for (index, line) in block.lines.enumerated() {
            if index > 0, !rest.hasPrefix(line.text) {
                // One character at most: a space, or a line ending.
                out.append(Placement(box: nil, line: -1))
                rest = rest.dropFirst()
            }
            guard rest.hasPrefix(line.text), let inside = boxes(of: line) else { return [] }
            out.append(contentsOf: inside.map { Placement(box: $0, line: index) })
            rest = rest.dropFirst(line.text.count)
        }
        return rest.isEmpty ? out : []
    }

    private static func boxes(of block: PDFTextBlock) -> [CGRect?] {
        placements(of: block).map(\.box)
    }

    private static func boxes(of line: PDFTextLine) -> [CGRect?]? {
        var out: [CGRect?] = []
        var rest = Substring(line.text)
        for (index, run) in line.runs.enumerated() {
            if index > 0, !rest.hasPrefix(run.text) {
                // The space the line reader put back where the writer made a
                // gap by positioning rather than by spacing.
                out.append(nil)
                rest = rest.dropFirst()
            }
            guard rest.hasPrefix(run.text) else { return nil }
            out.append(contentsOf: boxes(of: run))
            rest = rest.dropFirst(run.text.count)
        }
        return rest.isEmpty ? out : nil
    }

    /// One box per character the run drew. A ligature is one glyph and several
    /// characters, all of which point at the same box.
    private static func boxes(of run: PDFTextRun) -> [CGRect?] {
        var out: [CGRect?] = []
        for (index, glyph) in run.glyphs.enumerated() {
            guard index < run.glyphOrigins.count else { break }
            let start = run.glyphOrigins[index]
            let end = index + 1 < run.glyphOrigins.count ? run.glyphOrigins[index + 1] : run.endpoint
            let box = CGRect(
                x: min(start.x, end.x),
                y: run.bounds.minY,
                width: abs(end.x - start.x),
                height: run.bounds.height
            )
            for _ in glyph.text { out.append(box) }
        }
        return out
    }
}
