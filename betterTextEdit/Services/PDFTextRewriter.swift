import CoreGraphics
import CoreText
import Foundation

/// Rewrites a page's operators so the text says something else.
///
/// The edit is kept as small as it can be: the show-text operator is replaced
/// and nothing else moves. That matters more than it sounds. A content stream
/// is a program, and the state it carries — the pen, the current line, the
/// colour, the clip — is threaded through every operator after the one being
/// changed. Rewriting a page wholesale means reproducing all of it perfectly;
/// replacing one operator and putting the state back means reproducing only
/// what that operator touched.
///
/// What it touched is the text matrix. Replacement text of a different width
/// leaves the pen somewhere else, and everything drawn afterwards inherits the
/// error — so the last thing emitted is an adjustment that puts the pen exactly
/// where the original text would have left it.
enum PDFTextRewriter {
    enum RewriteError: LocalizedError {
        case unsupportedFont(String)
        case cannotEncode(String, font: String)
        case noContent
        case conflictingEdits

        var errorDescription: String? {
            switch self {
            case let .unsupportedFont(name):
                "\(name) can’t be embedded in a PDF."
            case let .cannotEncode(text, font):
                "“\(text)” can’t be written in \(font)."
            case .noContent:
                "This page’s contents couldn’t be read."
            case .conflictingEdits:
                "Two of those changes are to the same text."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .unsupportedFont:
                "Its licence doesn’t allow embedding. Pick another font."
            case .cannotEncode:
                "The font has no glyph for one of the characters. Pick another font."
            case .noContent, .conflictingEdits:
                nil
            }
        }
    }

    struct Result {
        var data: Data
        var editedRuns: Int
    }

    // MARK: - Applying a reflowed paragraph

    /// One page's worth of changes.
    ///
    /// The positioning operators between a paragraph's runs are left exactly
    /// where they are and still run. That is deliberate, and it is what keeps
    /// the rest of the page still: whatever replaces a run ends by restating the
    /// line matrix it found, so the `Td` that moved to the second line moves
    /// from the same place it always did, and so does everything after it.
    struct PageEdit {
        var page: PDFValue
        var model: PDFPageText
        /// Paragraphs rewritten where their operators stand.
        var rewrites: [PDFReflowPlan] = []
        /// Paragraphs the page draws itself — new text, or text lifted out of
        /// something that was clipping it.
        var insertions: [PDFInsertionPlan] = []
        /// Runs to blank on this page. A paragraph moved to another page is
        /// removed here and inserted there, and the two halves belong to
        /// different pages' models — which is why erasing is stated separately
        /// rather than carried on the insertion that replaces it. It is also
        /// the whole of a deletion, which is that erasure with nothing on the
        /// other side of it.
        var removing: [PDFTextRun] = []
        /// Part of the page going up or down with everything on it. Its
        /// paragraphs are among the rewrites; this is for the rest.
        var flow: PDFPageFlow?

        init(
            page: PDFValue,
            model: PDFPageText,
            rewrites: [PDFReflowPlan] = [],
            insertions: [PDFInsertionPlan] = [],
            removing: [PDFTextRun] = []
        ) {
            self.page = page
            self.model = model
            self.rewrites = rewrites
            self.insertions = insertions
            self.removing = removing
        }

        var isEmpty: Bool { rewrites.isEmpty && insertions.isEmpty && removing.isEmpty }
    }

    /// What a splice is spliced into.
    ///
    /// A page's content belongs to that page. A form's belongs to the form, and
    /// to every page that draws through it — so it is keyed by itself, and two
    /// pages editing the same form meet in one place rather than each rewriting
    /// it from the bytes it started as.
    private struct Target: Hashable {
        var page: Int
        var container: PDFContentContainer

        init(_ container: PDFContentContainer, on page: Int) {
            self.container = container
            if case .form = container {
                self.page = 0
            } else {
                self.page = page
            }
        }
    }

    /// Rewrites and adds text across as many pages as one save needs.
    ///
    /// A page at a time would be a page at a time: each pass builds a file and
    /// the next would have to start again from it, so a font used on two pages
    /// would be embedded twice and each page would append its own revision.
    /// Taking every page together means one embedding, one revision, and — the
    /// reason this exists — the ability to take a paragraph off one page and
    /// put it on another in a single write, which is two edits that must both
    /// happen or neither.
    static func apply(_ edits: [PageEdit], file: PDFFile) throws -> Result {
        guard edits.contains(where: { !$0.isEmpty }) else {
            throw PDFIncrementalWriter.WriteError.nothingToWrite
        }

        var writer = PDFIncrementalWriter(file: file)

        var pages: [Int: (value: PDFValue, model: PDFPageText)] = [:]
        for edit in edits {
            guard let number = edit.page.referenceValue?.number else { throw RewriteError.noContent }
            pages[number] = (edit.page, edit.model)
        }
        var session = Session(file: file, pages: pages)

        var splices: [Target: [(range: Range<Int>, bytes: [UInt8])]] = [:]
        var bodies: [Target: [UInt8]] = [:]
        var owners: [Target: Int] = [:]
        var appended: [(page: Int, body: Data)] = []

        func note(_ container: PDFContentContainer, on page: Int, in model: PDFPageText) throws -> Target {
            let key = Target(container, on: page)
            if bodies[key] == nil {
                guard let bytes = model.content[container] else { throw RewriteError.noContent }
                bodies[key] = bytes
                owners[key] = page
            }
            return key
        }

        for edit in edits {
            guard let number = edit.page.referenceValue?.number else { continue }

            for plan in edit.rewrites {
                var order: [PDFTextRun] = []
                var pieces: [UUID: [PDFTextPiece]] = [:]
                for piece in plan.pieces {
                    if pieces[piece.run.id] == nil { order.append(piece.run) }
                    pieces[piece.run.id, default: []].append(piece)
                }
                for run in order + plan.emptied {
                    let key = try note(run.container, on: number, in: edit.model)
                    splices[key, default: []].append((
                        run.range, session.operators(for: run, drawing: pieces[run.id] ?? [], page: number)
                    ))
                }
            }

            if let flow = edit.flow {
                for shape in flow.clips.map({ edit.model.clips[$0] }) + flow.graphics.map({ edit.model.graphics[$0] }) {
                    guard let range = shape.range, let around = shape.operators(movingBy: CGPoint(x: 0, y: -flow.drop))
                    else { continue }
                    let key = try note(shape.container, on: number, in: edit.model)
                    splices[key, default: []].append((range.lowerBound ..< range.lowerBound, Array(around.before.utf8)))
                    splices[key, default: []].append((range.upperBound ..< range.upperBound, Array(around.after.utf8)))
                }
            }

            // And what was drawn for the sake of the words that moved.
            let moving = edit.rewrites.map(\.setter) + edit.insertions.compactMap(\.setter)
            let deleting = Self.paragraphs(of: edit.removing)
            for (index, mark) in edit.model.marks.enumerated() {
                let boxes: [CGRect]
                if deleting.contains(where: { $0.block.container == mark.container && $0.covers(mark.bounds) }) {
                    boxes = []
                } else if let paragraph = moving.first(where: {
                    $0.block.container == mark.container && $0.following(mark.bounds) != nil
                }) {
                    // One lifted onto the page takes its marks up with it.
                    let isLifted = edit.insertions.contains { $0.setter?.block.id == paragraph.block.id }
                    boxes = isLifted ? [] : paragraph.following(mark.bounds) ?? []
                } else if let flow = edit.flow, flow.marks.contains(index) {
                    boxes = [mark.bounds.offsetBy(dx: 0, dy: -flow.drop)]
                } else {
                    continue
                }
                let key = try note(mark.container, on: number, in: edit.model)
                splices[key, default: []].append((mark.range, Array(mark.operators(for: boxes).utf8)))
            }

            for run in edit.insertions.flatMap(\.replacing) + edit.removing {
                let blanked = try note(run.container, on: number, in: edit.model)
                splices[blanked, default: []].append((
                    run.range, session.operators(for: run, drawing: [], page: number)
                ))
            }
        }

        // The containers, spliced and written back.
        var edited = 0
        for (key, list) in splices {
            guard var bytes = bodies[key], let page = owners[key] else { throw RewriteError.noContent }

            // Back to front, so an earlier splice can't move the bytes a later
            // one is aimed at.
            let ordered = list.sorted { $0.range.lowerBound > $1.range.lowerBound }

            // Two paragraphs must never claim the same operator. They cannot
            // normally: a page's lines are partitioned between its paragraphs,
            // and a run belongs to exactly one line. So an overlap here is not
            // a case to merge — it is evidence that something upstream handed
            // over the same block twice, and writing anyway would splice one
            // edit into the middle of another and produce bytes that are not a
            // content stream at all.
            for (later, earlier) in zip(ordered, ordered.dropFirst())
            where earlier.range.upperBound > later.range.lowerBound {
                throw RewriteError.conflictingEdits
            }

            for splice in ordered {
                guard splice.range.upperBound <= bytes.count else { continue }
                // Writers leave out every space they can: `T*[(x)]TJ`. A
                // bracket ends the operator before it and a number doesn't, so
                // `T*` followed by a matrix is one long word nobody knows, and
                // the text after it is drawn wherever the pen happens to be.
                var replacement = splice.bytes
                if splice.range.lowerBound > 0, !PDFLexer.isWhitespace(bytes[splice.range.lowerBound - 1]) {
                    replacement.insert(0x0A, at: 0)
                }
                if splice.range.upperBound < bytes.count, !PDFLexer.isWhitespace(bytes[splice.range.upperBound]) {
                    replacement.append(0x0A)
                }
                bytes.replaceSubrange(splice.range, with: replacement)
                edited += 1
            }
            try session.write(bytes: bytes, for: key.container, page: page, into: &writer)
        }

        // Then the streams the pages draw themselves, which have to be built
        // after the writes above: a page whose content was just rebuilt is in
        // the writer now, and appending has to see it as it stands rather than
        // as the file has it.
        for edit in edits {
            guard let number = edit.page.referenceValue?.number else { continue }
            for insertion in edit.insertions {
                appended.append((number, try session.body(for: insertion, page: number, into: &writer)))
                edited += insertion.lines.count
            }
        }
        for edit in edits {
            PDFWordAnnotations.follow(
                edit.rewrites.map(\.setter) + edit.insertions.compactMap(\.setter),
                deleting: paragraphs(of: edit.removing), drop: edit.flow.map { ($0.band, $0.drop) },
                onPage: edit.page, in: file, into: &writer
            )
        }
        for stream in appended {
            try PDFContentAppender.append(
                stream.body, toPage: session.value(of: stream.page), in: file, into: &writer
            )
        }

        try session.installFonts(into: &writer)
        return Result(data: try writer.build(), editedRuns: edited)
    }

    /// The paragraphs some runs were, for asking what else was theirs.
    private static func paragraphs(of runs: [PDFTextRun]) -> [PDFParagraphSetter] {
        guard !runs.isEmpty else { return [] }
        return PDFTextBlocks.group(PDFTextLines.group(runs)).compactMap {
            try? PDFParagraphSetter(PDFStyledText($0), in: $0)
        }
    }

    // MARK: - One page at a time

    /// Several paragraphs on one page.
    static func apply(
        _ plans: [PDFReflowPlan],
        page: PDFValue,
        model: PDFPageText,
        file: PDFFile
    ) throws -> Result {
        try apply([PageEdit(page: page, model: model, rewrites: plans)], file: file)
    }

    /// One paragraph, which is the common case and reads better for it.
    static func apply(
        _ plan: PDFReflowPlan,
        page: PDFValue,
        model: PDFPageText,
        file: PDFFile
    ) throws -> Result {
        try apply([PageEdit(page: page, model: model, rewrites: [plan])], file: file)
    }

    /// A paragraph the page draws itself.
    static func apply(
        _ insertion: PDFInsertionPlan,
        page: PDFValue,
        model: PDFPageText,
        file: PDFFile
    ) throws -> Result {
        try apply([PageEdit(page: page, model: model, insertions: [insertion])], file: file)
    }

    /// A paragraph taken off the page, which is every run of it blanked and no
    /// replacement anywhere.
    static func apply(
        removing runs: [PDFTextRun],
        page: PDFValue,
        model: PDFPageText,
        file: PDFFile
    ) throws -> Result {
        try apply([PageEdit(page: page, model: model, removing: runs)], file: file)
    }


    // MARK: - One edit's worth of operators

    private struct Session {
        let file: PDFFile
        /// Every page this save touches, by object number, with what was read
        /// from each.
        ///
        /// A form is named by its own object number and belongs to no page in
        /// particular. A page's content and its resources belong to exactly
        /// one, and `PDFContentContainer.page` does not say which — it used to
        /// mean "the page", because there was only ever one. Holding them all
        /// is what lets a paragraph be taken off one page and put on another.
        let pages: [Int: (value: PDFValue, model: PDFPageText)]

        func value(of page: Int) -> PDFValue { pages[page]?.value ?? .null }
        func model(of page: Int) -> PDFPageText { pages[page]?.model ?? PDFPageText() }

        /// Fonts added during this save, by PostScript name, with the glyphs
        /// each one has been asked for so `/W` and `/ToUnicode` stay honest.
        var newFonts: [String: (resource: String, glyphs: [CGGlyph: String])] = [:]
        /// Which resource dictionaries each font has to be reachable from. A
        /// face used on two pages is embedded once and named in both.
        var needing: Set<FontPlacement> = []
        var nextResourceIndex = 1

        struct FontPlacement: Hashable {
            var page: Int
            var container: PDFContentContainer
            var font: String
        }

        /// The content stream for a paragraph the page draws itself.
        ///
        /// Markedly simpler than a rewrite's emission, and for one reason:
        /// nothing here has to be put back. There is no text matrix to
        /// reproduce, no colour or font to restore for the operators that
        /// follow, and no pen to leave where it was found — it opens with `q`,
        /// states what it needs in page coordinates, and closes with `Q`.
        ///
        /// What it does not get is a clean slate. A page's content streams are
        /// one program however many objects they are spread across, so this one
        /// begins in whatever state the last of them left: `q` saves the text
        /// state, it does not neutralise it, and `BT` resets only the two
        /// matrices. So the state the layout assumed is stated outright. The
        /// case that makes it a correctness matter rather than a tidy one is
        /// `3 Tr` — invisible text, which is what an OCR layer leaves set behind
        /// every scan — under which all of this would be written into the file,
        /// spelled correctly, and never drawn.
        mutating func body(
            for insertion: PDFInsertionPlan,
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) throws -> Data {
            guard insertion.pieces.isEmpty else {
                let marks = insertion.setter.map { setter in
                    model(of: page).marks.filter { $0.container == setter.block.container }.flatMap { mark in
                        (setter.following(mark.bounds) ?? []).map { (mark, $0) }
                    }
                } ?? []
                return body(for: insertion.pieces, marked: marks, page: page, into: &writer)
            }

            let resourceName: String
            let setter: PDFTextSetter

            if let choice = insertion.font {
                guard let made = PDFTextSetter(font: choice, original: insertion.reusing ?? PDFFontInfo())
                else { throw RewriteError.unsupportedFont(choice.displayName) }
                setter = made
                var mapping: [CGGlyph: String] = [:]
                for line in insertion.lines {
                    guard let setting = setter.set(line.text) else {
                        throw RewriteError.cannotEncode(line.text, font: setter.displayName)
                    }
                    mapping.merge(setting.mapping) { current, _ in current }
                }
                resourceName = register(choice, glyphs: mapping, for: .page, page: page)
            } else {
                guard let original = insertion.reusing,
                      let made = PDFTextSetter(font: nil, original: original)
                else { throw RewriteError.noContent }
                setter = made
                resourceName = carry(
                    original, from: insertion.reusingFrom ?? .page,
                    onPage: insertion.reusingFromPage ?? page, to: page, into: &writer
                )
            }

            var out = "q\nBT\n"
            // Spacing, scale and rise would widen or shift every line laid out
            // above; render mode 3 would draw none of them at all. All five are
            // graphics state, and outlive the `ET` of whatever set them.
            out += "0 Tc 0 Tw 100 Tz 0 Ts 0 Tr\n"
            out += "\(PDFObjectWriter.escaped(name: resourceName)) "
                + "\(PDFObjectWriter.number(insertion.size)) Tf\n"
            out += "\(PDFObjectWriter.number(insertion.color.red)) "
                + "\(PDFObjectWriter.number(insertion.color.green)) "
                + "\(PDFObjectWriter.number(insertion.color.blue)) rg\n"

            for line in insertion.lines {
                guard let setting = setter.set(line.text) else {
                    throw RewriteError.cannotEncode(line.text, font: setter.displayName)
                }
                // The size is in the `Tf`, so the matrix is a plain move: page
                // coordinates in, glyphs at that size out.
                out += "1 0 0 1 \(PDFObjectWriter.number(line.origin.x)) "
                    + "\(PDFObjectWriter.number(line.origin.y)) Tm\n"
                out += "<" + setting.bytes.map { String(format: "%02X", $0) }.joined() + "> Tj\n"
            }
            out += "ET\nQ\n"
            return Data(out.utf8)
        }

        /// A paragraph lifted out of what it was drawn in, with everything it
        /// was set in stated over again.
        ///
        /// The one place where a run's surroundings have to be described rather
        /// than relied on, because it leaves them behind. Its colour goes by
        /// what it looks like: the name of a colour space, like the name of a
        /// font, means what the form's own resources say it means.
        private mutating func body(
            for pieces: [PDFTextPiece],
            marked marks: [(mark: PDFPageMark, box: CGRect)],
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) -> Data {
            var carried: [String: String] = [:]
            var faded: [String: String] = [:]
            var out = "q\n"
            for (mark, box) in marks {
                let number = PDFObjectWriter.number
                switch mark.shape {
                case .box:
                    out += mark.color.operators("rg") + " \(number(box.minX)) \(number(box.minY)) "
                        + "\(number(box.width)) \(number(box.height)) re f\n"
                case .rule:
                    let scale = sqrt(abs(mark.ctm.a * mark.ctm.d - mark.ctm.b * mark.ctm.c))
                    out += mark.color.operators("RG") + " \(number(mark.lineWidth * scale)) w "
                        + "\(number(box.minX)) \(number(box.midY)) m \(number(box.maxX)) \(number(box.midY)) l S\n"
                }
            }
            out += "BT\n"
            for piece in pieces {
                let run = piece.run
                if run.fillOpacity != 1 || run.strokeOpacity != 1 || !faded.isEmpty {
                    let ca = PDFObjectWriter.number(run.fillOpacity), CA = PDFObjectWriter.number(run.strokeOpacity)
                    let key = ca + " " + CA
                    if faded[key] == nil {
                        let name = unclaimedName(in: .page, page: page)
                        addResources([name: .dictionary([
                            "Type": .name("ExtGState"),
                            "ca": .real(Double(run.fillOpacity)), "CA": .real(Double(run.strokeOpacity)),
                        ])], under: "ExtGState", to: .page, page: page, into: &writer)
                        faded[key] = name
                    }
                    out += "\(PDFObjectWriter.escaped(name: faded[key] ?? "")) gs\n"
                }
                let name: String
                if let choice = piece.font {
                    name = register(choice, glyphs: piece.mapping, for: .page, page: page)
                } else {
                    let font = piece.reusing ?? run.font
                    name = carried[font.resourceName]
                        ?? carry(font, from: run.container, onPage: page, to: page, into: &writer)
                    carried[font.resourceName] = name
                }
                let number = PDFObjectWriter.number
                out += "\(number(run.characterSpacing)) Tc \(number(run.wordSpacing)) Tw "
                    + "\(number(run.horizontalScale * 100)) Tz \(number(piece.rise)) Ts \(run.renderMode) Tr\n"
                let onPage = run.container == .page
                out += (piece.color.map { $0.operators("rg") }
                    ?? (onPage ? run.fillOperators : run.color.operators("rg"))) + "\n"
                if run.isStroked {
                    // The outline is as wide as the coordinates it was drawn
                    // in made it, and those are left behind.
                    let scale = sqrt(abs(run.ctm.a * run.ctm.d - run.ctm.b * run.ctm.c))
                    out += (piece.color?.operators("RG") ?? run.strokeColor.operators("RG"))
                        + " \(number(run.lineWidth * scale)) w\n"
                }
                if piece.emphasis.isThickened { out += thickening(piece, scaledBy: .identity) + "\n" }
                out += "\(PDFObjectWriter.escaped(name: name)) \(number(piece.size)) Tf\n"
                out += matrix(piece.matrix.concatenating(run.ctm)) + " Tm\n"
                out += show(piece) + "\n"
            }
            return Data((out + "ET\nQ\n").utf8)
        }

        /// The operators that stand where a run's own did: what is drawn there
        /// now, and then the page's state as the run would have left it.
        ///
        /// A stretch that starts where the run started needs no positioning at
        /// all. Any other has to be *placed*, and the only operator that places
        /// text absolutely is `Tm`. That is also the operator this file
        /// otherwise goes out of its way to avoid, because it sets the line
        /// matrix as well as the text matrix, and the line matrix is what every
        /// later `Td` and `T*` moves from. So the last thing written is the
        /// run's own line matrix, restated exactly, followed by the advance that
        /// leaves the pen where the run left it. After that pair the page's
        /// state is indistinguishable from the state it was in before, and the
        /// operators that follow are none the wiser.
        ///
        /// Nothing drawn makes it a blank, which is the same thing with nothing
        /// in the middle.
        mutating func operators(for run: PDFTextRun, drawing pieces: [PDFTextPiece], page: Int) -> [UInt8] {
            let own = (font: run.font.resourceName, size: run.declaredSize)
            var out = run.preamble.isEmpty ? "" : run.preamble + "\n"
            var font = own
            var rise = run.rise
            var color: PDFColor?
            var isThick = false
            let inPlace = pieces.isEmpty || pieces.count == 1 && pieces[0].lead != nil

            func state(_ wanted: (font: String, size: CGFloat)) {
                guard wanted.font != font.font || abs(wanted.size - font.size) > 0.00001 else { return }
                out += "\(PDFObjectWriter.escaped(name: wanted.font)) \(PDFObjectWriter.number(wanted.size)) Tf\n"
                font = wanted
            }
            func state(rise wanted: CGFloat) {
                guard abs(wanted - rise) > 0.00001 else { return }
                out += PDFObjectWriter.number(wanted) + " Ts\n"
                rise = wanted
            }
            func state(_ wanted: PDFColor?) {
                guard wanted != color else { return }
                out += (wanted?.operators("rg") ?? run.fillOperators) + "\n"
                // The outline is the other colour, and on type thickened by
                // outlining it is most of what is seen.
                if run.isStroked { out += (wanted?.operators("RG") ?? run.strokeOperators) + "\n" }
                color = wanted
            }
            func state(thick wanted: Bool, for piece: PDFTextPiece?) {
                guard wanted || isThick else { return }
                if let piece, wanted {
                    out += thickening(piece, scaledBy: run.ctm) + "\n"
                } else {
                    out += "\(run.renderMode) Tr \(PDFObjectWriter.number(run.lineWidth)) w \(run.strokeOperators)\n"
                }
                isThick = wanted
            }

            for piece in pieces {
                let name: String
                if let choice = piece.font {
                    name = register(choice, glyphs: piece.mapping, for: run.container, page: page)
                } else {
                    name = piece.reusing?.resourceName ?? own.font
                }
                state((name, piece.size))
                state(rise: piece.rise)
                state(piece.color)
                state(thick: piece.emphasis.isThickened, for: piece)
                if !inPlace { out += matrix(piece.matrix) + " Tm\n" }
                out += show(piece, after: inPlace ? piece.lead ?? 0 : 0) + "\n"
            }

            // The font goes back before the pen does, because the adjustment
            // that moves the pen is measured in thousandths of whatever size is
            // in force when it runs.
            state(own)
            state(rise: run.rise)
            state(nil)
            state(thick: false, for: nil)

            // `TJ` with a bare number moves the pen without touching the line
            // matrix, which is the distinction that matters: a `Td` or `Tm` in
            // its place would also move where the *next line* starts, and the
            // damage would only show up further down the page.
            var shift = run.textAdvance
            if inPlace {
                if let piece = pieces.first, let last = piece.glyphs.last {
                    shift -= (piece.lead ?? 0) + last.offset + last.advance
                }
            } else {
                out += matrix(run.lineMatrix) + " Tm\n"
                shift += run.offsetInLine
            }
            let scale = run.declaredSize * run.horizontalScale
            if abs(shift) > 0.0001, scale != 0 {
                out += "[\(PDFObjectWriter.number(-shift * 1000 / scale))] TJ\n"
            }
            return Array(out.utf8)
        }

        /// Outlines letters in the colour they are filled with, which is what
        /// makes a bold of a face that hasn't got one.
        private func thickening(_ piece: PDFTextPiece, scaledBy matrix: CGAffineTransform) -> String {
            let scale = max(sqrt(abs(matrix.a * matrix.d - matrix.b * matrix.c)), 0.0001)
            let width = piece.renderedSize * PDFFontEmbedder.Emphasis.weight / scale
            return "2 Tr \(PDFObjectWriter.number(width)) w " + (piece.color ?? piece.run.color).operators("RG")
        }

        /// A piece's glyphs, with the pen moved between them wherever showing
        /// one doesn't leave it where the next one goes.
        private func show(_ piece: PDFTextPiece, after lead: CGFloat = 0) -> String {
            let scale = piece.size * piece.run.horizontalScale
            var items: [String] = []
            var pending = Data()
            var pen = -lead
            func flush() {
                if !pending.isEmpty { items.append(literal(pending)) }
                pending = Data()
            }
            for glyph in piece.glyphs {
                let short = scale == 0 ? 0 : (glyph.offset - pen) * 1000 / scale
                // Measured against where the pen really is, so what is too
                // small to state is carried to the next glyph rather than lost.
                if abs(short) > 0.05 {
                    flush()
                    items.append(PDFObjectWriter.number(-short))
                    pen = glyph.offset
                }
                pending.append(glyph.codes)
                pen += glyph.advance
            }
            flush()
            return items.count == 1 ? "\(items[0]) Tj" : "[\(items.joined(separator: " "))] TJ"
        }

        private func matrix(_ transform: CGAffineTransform) -> String {
            [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
                .map(PDFObjectWriter.number)
                .joined(separator: " ")
        }

        private func literal(_ bytes: Data) -> String {
            "<" + bytes.map { String(format: "%02X", $0) }.joined() + ">"
        }

        // MARK: Fonts

        mutating func register(
            _ choice: PDFFontEmbedder.Choice,
            glyphs: [CGGlyph: String],
            for container: PDFContentContainer,
            page: Int
        ) -> String {
            let name: String
            if var existing = newFonts[choice.postScriptName] {
                existing.glyphs.merge(glyphs) { current, _ in current }
                newFonts[choice.postScriptName] = existing
                name = existing.resource
            } else {
                name = unclaimedName(in: container, page: page)
                newFonts[choice.postScriptName] = (resource: name, glyphs: glyphs)
            }
            needing.insert(FontPlacement(page: page, container: container, font: choice.postScriptName))
            return name
        }

        /// Gives the page a name for a font, wherever that font currently lives.
        ///
        /// A form carries its own `/Resources`, and text drawn through it names
        /// fonts out of those. Move that text onto the page and the name goes
        /// with it into a stream where it resolves against something else
        /// entirely — usually against nothing, which draws no glyphs at all.
        /// So the entry is copied across under a name the page is not already
        /// using, and the copy is a reference to the same font object rather
        /// than a second embedding of it.
        ///
        /// A form with no resources of its own was already using the page's, so
        /// there is nothing to carry and the original name still answers.
        mutating func carry(
            _ info: PDFFontInfo,
            from container: PDFContentContainer,
            onPage source: Int,
            to destination: Int,
            into writer: inout PDFIncrementalWriter
        ) -> String {
            // Already reachable: the text is being drawn by the very page whose
            // resources it was naming.
            if case .page = container, source == destination { return info.resourceName }

            let resources: PDFValue = switch container {
            case let .form(number):
                file.resolve(file.object(number).streamValue?.dictionary["Resources"] ?? .null)
            case .page:
                file.inherited("Resources", forPage: value(of: source))
            }

            guard let fonts = file.resolve(resources.dictionaryValue?["Font"] ?? .null).dictionaryValue,
                  let entry = fonts[info.resourceName]
            else { return info.resourceName }

            let name = unclaimedName(in: .page, page: destination)
            addResources([name: entry], under: "Font", to: .page, page: destination, into: &writer)
            return name
        }

        /// A resource name nothing in this container already answers to.
        ///
        /// The counter alone is not enough, because it starts again at one on
        /// every save while the names it minted last time are still in the
        /// file. Substitute a font into one paragraph, save, then substitute a
        /// different font into another: both saves reach for `/BTE1`, the
        /// second wins the `/Font` table, and the first paragraph's glyph ids
        /// are read against the wrong font program from then on. It does not
        /// error, the page still renders, and the words turn to nonsense —
        /// "Zephyr quickjab vex" comes back as "n iqgh".
        ///
        /// The names already in scope are the ones the reader resolved for this
        /// container, which for a page includes everything it inherits.
        private mutating func unclaimedName(in container: PDFContentContainer, page: Int) -> String {
            var taken = Set(model(of: page).fonts[container].map { Array($0.keys) } ?? [])
            for entry in newFonts.values { taken.insert(entry.resource) }

            while true {
                let candidate = "BTE\(nextResourceIndex)"
                nextResourceIndex += 1
                if !taken.contains(candidate) { return candidate }
            }
        }

        /// Writes the embedded fonts and hangs them off every container that
        /// used one.
        mutating func installFonts(into writer: inout PDFIncrementalWriter) throws {
            guard !newFonts.isEmpty else { return }

            var references: [String: PDFValue] = [:]
            for (postScriptName, entry) in newFonts {
                guard let reference = PDFFontEmbedder.embed(
                    postScriptName: postScriptName,
                    usedGlyphs: entry.glyphs,
                    into: &writer
                ) else { throw RewriteError.unsupportedFont(postScriptName) }
                references[postScriptName] = reference
            }

            // Grouped, so a page that gained two faces has its resources
            // rewritten once rather than twice.
            var grouped: [Target: [String: PDFValue]] = [:]
            for placement in needing {
                guard let resource = newFonts[placement.font]?.resource,
                      let reference = references[placement.font]
                else { continue }
                grouped[Target(placement.container, on: placement.page), default: [:]][resource] = reference
            }
            for (key, additions) in grouped {
                addResources(additions, under: "Font", to: key.container, page: key.page, into: &writer)
            }
        }

        /// Threads new entries into whichever object actually holds the resource
        /// dictionary: fonts under `/Font`, and graphics states under their own.
        ///
        /// `/Resources` can be direct on the page, indirect, or inherited from
        /// a `/Pages` node several levels up — and the table inside it can be
        /// direct or indirect again. Each combination rewrites a different
        /// object, and writing to the wrong one either loses the font or edits
        /// a dictionary shared with pages that never asked for it.
        private mutating func addResources(
            _ entries: [String: PDFValue],
            under kind: String,
            to container: PDFContentContainer,
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) {
            guard !entries.isEmpty else { return }

            // Where the resource dictionary lives.
            var ownerNumber: Int?
            var resourcesValue: PDFValue = .null

            switch container {
            case let .form(number):
                ownerNumber = number
                resourcesValue = writer.updates[number]?.dictionaryValue?["Resources"]
                    ?? file.object(number).dictionaryValue?["Resources"]
                    ?? .null
            case .page:
                var node: PDFValue = value(of: page)
                var depth = 0
                while depth < 64 {
                    // As the writer has it, where it has it. The second entry
                    // of a save would otherwise be added to the file's own
                    // dictionary, and take the place of the first.
                    guard let dictionary = (node.referenceValue.flatMap { writer.updates[$0.number] }
                        ?? file.resolve(node)).dictionaryValue
                    else { break }
                    if let found = dictionary["Resources"], !found.isNull {
                        ownerNumber = node.referenceValue?.number
                        resourcesValue = found
                        break
                    }
                    guard let parent = dictionary["Parent"], !parent.isNull else { break }
                    node = parent
                    depth += 1
                }
                if ownerNumber == nil {
                    // No /Resources anywhere: give the page one of its own.
                    ownerNumber = page
                    resourcesValue = .dictionary([:])
                }
            }
            guard let ownerNumber else { return }

            func currentDictionary(_ number: Int) -> [String: PDFValue] {
                writer.updates[number]?.dictionaryValue ?? file.object(number).dictionaryValue ?? [:]
            }

            // /Resources itself: its own object, or inline in the owner.
            var resourcesNumber: Int?
            var resources: [String: PDFValue]
            if let reference = resourcesValue.referenceValue?.number {
                resourcesNumber = reference
                resources = currentDictionary(reference)
            } else {
                resources = resourcesValue.dictionaryValue ?? [:]
            }

            // The table inside it, same question again.
            let fontValue = resources[kind] ?? .null
            if let fontNumber = fontValue.referenceValue?.number {
                var table = currentDictionary(fontNumber)
                table.merge(entries) { _, new in new }
                writer.set(fontNumber, to: .dictionary(table))
            } else {
                var table = fontValue.dictionaryValue ?? [:]
                table.merge(entries) { _, new in new }
                resources[kind] = .dictionary(table)

                if let resourcesNumber {
                    writer.set(resourcesNumber, to: .dictionary(resources))
                } else {
                    var owner = currentDictionary(ownerNumber)
                    // A form's dictionary belongs to a stream, and rewriting it
                    // as a plain dictionary would throw the bytes away.
                    if case let .form(number) = container, number == ownerNumber {
                        var stream = (writer.updates[number]?.streamValue)
                            ?? file.object(number).streamValue
                            ?? PDFStream(dictionary: owner, raw: Data())
                        stream.dictionary["Resources"] = .dictionary(resources)
                        writer.set(number, to: .stream(stream))
                        return
                    }
                    owner["Resources"] = .dictionary(resources)
                    writer.set(ownerNumber, to: .dictionary(owner))
                }
            }
        }

        // MARK: Writing the container back

        mutating func write(
            bytes: [UInt8],
            for container: PDFContentContainer,
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) throws {
            let body = Data(bytes)

            switch container {
            case .page:
                // The page's content becomes one fresh stream, whatever it was
                // spread across before. Splitting a stream is only ever a way
                // of packaging it, and the pieces are not required to break on
                // operator boundaries, so putting it back as one is both legal
                // and simpler than preserving an arbitrary division.
                // Read through the writer rather than from the file. Nothing
                // currently rewrites a page dictionary before this runs — the
                // order in `apply` puts every content write ahead of every
                // resource one — so this is belt and braces rather than a fix
                // for anything, and no test fails without it. It is here
                // because the alternative reads the file for a page the writer
                // may already have changed, and that is only ever correct by
                // accident of ordering.
                let number = page
                guard var dictionary = (writer.updates[number] ?? file.object(number)).dictionaryValue
                else { throw RewriteError.noContent }
                dictionary["Contents"] = writer.add(.stream(PDFObjectWriter.stream(body)))
                writer.set(number, to: .dictionary(dictionary))

            case let .form(number):
                guard var stream = file.object(number).streamValue else { throw RewriteError.noContent }
                stream.dictionary.removeValue(forKey: "Filter")
                stream.dictionary.removeValue(forKey: "DecodeParms")
                stream.dictionary.removeValue(forKey: "DP")
                let rebuilt = PDFObjectWriter.stream(body, extra: stream.dictionary)
                writer.set(number, to: .stream(rebuilt))
            }
        }
    }
}
