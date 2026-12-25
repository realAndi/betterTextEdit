import CoreGraphics
import CoreText
import Foundation

/// One change the user made to a run of text on a page.
struct PDFTextEdit {
    var run: PDFTextRun
    var replacement: String
    /// The font to set it in. Nil asks to keep the original, which works only
    /// when the font already in the file has a glyph for everything typed.
    var font: PDFFontEmbedder.Choice?
    /// Another face the file already carries, to set the text in instead of
    /// the run's own. Nothing is embedded for one of these: the resource is
    /// already named where these operators are, which is what made it
    /// offerable in the first place.
    var reusing: PDFFontInfo?
    var size: CGFloat?
    var color: PDFColor?

    /// Whether this edit would actually alter the page.
    ///
    /// An unchanged run is left exactly as the file wrote it — which preserves
    /// the per-pair kerning the original author chose, something a rewrite from
    /// font metrics alone can never put back.
    var changesAnything: Bool {
        replacement != run.text
            || (font != nil)
            || (reusing != nil)
            || (size.map { abs($0 - run.declaredSize) > 0.0001 } ?? false)
            || (color.map { $0 != run.color } ?? false)
    }
}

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

    /// Rewrites a whole paragraph: the anchor run takes every line of it, and
    /// the runs that used to draw the rest are blanked.
    ///
    /// The positioning operators between them are left exactly where they are
    /// and still run. That is deliberate, and it is what keeps the rest of the
    /// page still: the anchor's replacement ends by restating the line matrix
    /// it found, so the `Td` that moved to the second line moves from the same
    /// place it always did, and so does everything after the block.
    /// One page's worth of changes.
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
                let key = try note(plan.anchor.container, on: number, in: edit.model)
                splices[key, default: []].append((
                    plan.anchor.range,
                    try session.operators(for: plan, page: number, into: &writer)
                ))
                for run in plan.emptied {
                    let blanked = try note(run.container, on: number, in: edit.model)
                    splices[blanked, default: []].append((
                        run.range, try session.blank(run, page: number, into: &writer)
                    ))
                }
            }

            for run in edit.insertions.flatMap(\.replacing) + edit.removing {
                let blanked = try note(run.container, on: number, in: edit.model)
                splices[blanked, default: []].append((
                    run.range, try session.blank(run, page: number, into: &writer)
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
                bytes.replaceSubrange(splice.range, with: splice.bytes)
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
        for stream in appended {
            try PDFContentAppender.append(
                stream.body, toPage: session.value(of: stream.page), in: file, into: &writer
            )
        }

        try session.installFonts(into: &writer)
        return Result(data: try writer.build(), editedRuns: edited)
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

        /// Blanking a run, which is what happens to the operators a paragraph
        /// has moved out of.
        mutating func blank(
            _ run: PDFTextRun,
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) throws -> [UInt8] {
            try operators(
                for: PDFTextEdit(run: run, replacement: "", font: nil, size: nil, color: nil),
                page: page, into: &writer
            )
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

        /// Builds the bytes that replace the anchor of a reflowed paragraph —
        /// every line of it, each set from a matrix of its own.
        ///
        /// A line that moved has to be *placed*, and the only operator that
        /// places one absolutely is `Tm`. That is also the operator this file
        /// otherwise goes out of its way to avoid, because it sets the line
        /// matrix as well as the text matrix, and the line matrix is what every
        /// later `Td` and `T*` moves from. So the last thing written is the
        /// anchor's own line matrix, restated exactly, followed by the advance
        /// that leaves the pen where the original run left it. After that pair
        /// the page's state is indistinguishable from the state it was in
        /// before, and the operators below the block are none the wiser.
        mutating func operators(
            for plan: PDFReflowPlan, page: Int, into writer: inout PDFIncrementalWriter
        ) throws -> [UInt8] {
            let run = plan.anchor

            // One line, still on its own baseline, is not a reflow — it is the
            // edit this file has always made, and it is made the same way:
            // no repositioning at all, just a different operand.
            if plan.isInPlace, let only = plan.placements.first {
                let edit = PDFTextEdit(
                    run: run, replacement: only.text, font: plan.font,
                    reusing: plan.reusing, size: plan.size, color: plan.color
                )
                return try operators(for: edit, page: page, into: &writer)
            }

            let size = plan.size ?? run.declaredSize
            let face = plan.reusing ?? run.font
            guard let setter = PDFTextSetter(font: plan.font, original: face) else {
                throw RewriteError.unsupportedFont(plan.font?.displayName ?? face.baseFont)
            }

            var settings: [PDFTextSetter.Setting] = []
            for placement in plan.placements {
                guard let setting = setter.set(placement.text) else {
                    throw RewriteError.cannotEncode(placement.text, font: setter.displayName)
                }
                settings.append(setting)
            }

            var resourceName: String?
            if let choice = plan.font, setter.isEmbedding {
                var mapping: [CGGlyph: String] = [:]
                for setting in settings { mapping.merge(setting.mapping) { current, _ in current } }
                resourceName = register(choice, glyphs: mapping, for: run.container, page: page)
            } else if let reused = plan.reusing {
                // Nothing to embed and nothing to carry across — the name is
                // already in scope here. All that is needed is to say it, and
                // to say the run's own again afterwards.
                resourceName = reused.resourceName
            }

            var out = ""

            if let resourceName {
                out += "\(PDFObjectWriter.escaped(name: resourceName)) \(PDFObjectWriter.number(size)) Tf\n"
            } else if plan.size != nil {
                out += "\(PDFObjectWriter.escaped(name: run.font.resourceName)) "
                    + "\(PDFObjectWriter.number(size)) Tf\n"
            }

            if let colour = plan.color {
                out += "\(PDFObjectWriter.number(colour.red)) \(PDFObjectWriter.number(colour.green)) "
                    + "\(PDFObjectWriter.number(colour.blue)) rg\n"
            }

            for (placement, setting) in zip(plan.placements, settings) {
                out += matrix(placement.lineMatrix) + " Tm\n"
                out += "\(literal(setting.bytes)) Tj\n"
            }

            // Put the state back for everything downstream. The font goes back
            // before the pen does, because the adjustment that moves the pen is
            // measured in thousandths of whatever size is in force when it runs.
            if resourceName != nil || plan.size != nil {
                out += "\(PDFObjectWriter.escaped(name: run.font.resourceName)) "
                    + "\(PDFObjectWriter.number(run.declaredSize)) Tf\n"
            }
            if let colour = plan.color, colour != run.color {
                out += "\(PDFObjectWriter.number(run.color.red)) \(PDFObjectWriter.number(run.color.green)) "
                    + "\(PDFObjectWriter.number(run.color.blue)) rg\n"
            }

            out += matrix(run.lineMatrix) + " Tm\n"
            let shift = run.offsetInLine + run.textAdvance
            let scale = run.declaredSize * run.horizontalScale
            if abs(shift) > 0.0001, scale != 0 {
                out += "[\(PDFObjectWriter.number(-shift * 1000 / scale))] TJ\n"
            }

            return Array(out.utf8)
        }

        private func matrix(_ transform: CGAffineTransform) -> String {
            [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
                .map(PDFObjectWriter.number)
                .joined(separator: " ")
        }

        /// Builds the bytes that replace one show-text operator.
        mutating func operators(
            for edit: PDFTextEdit, page: Int, into writer: inout PDFIncrementalWriter
        ) throws -> [UInt8] {
            let run = edit.run
            let size = edit.size ?? run.declaredSize
            var out = ""

            let encoded: Data
            let newWidth: CGFloat // in thousandths of the size, summed over glyphs
            let glyphCount: Int
            let wordSpaces: Int
            var resourceName: String?

            let face = edit.reusing ?? run.font
            if edit.font == nil, let reused = reencode(edit.replacement, in: face) {
                // A font already in the file has everything typed. Where it is
                // the run's own, this is the invisible edit: nothing embedded,
                // nothing substituted, and a reader cannot tell the line was
                // ever touched. Where it is another of the page's, the only
                // trace is the `Tf` naming it.
                encoded = reused.bytes
                newWidth = reused.width
                glyphCount = reused.glyphCount
                wordSpaces = reused.wordSpaces
                if edit.reusing != nil { resourceName = face.resourceName }
            } else {
                guard let choice = edit.font else {
                    throw RewriteError.cannotEncode(edit.replacement, font: face.baseFont)
                }
                let font = CTFontCreateWithName(choice.postScriptName as CFString, 1000, nil)
                guard PDFFontEmbedder.canEmbed(font) else {
                    throw RewriteError.unsupportedFont(choice.displayName)
                }
                guard let result = PDFFontEmbedder.encode(edit.replacement, in: font) else {
                    throw RewriteError.cannotEncode(edit.replacement, font: choice.displayName)
                }
                encoded = result.bytes
                newWidth = result.width
                glyphCount = result.glyphs.count
                // Identity-H codes are two bytes, and word spacing applies to
                // the single-byte code 32 and to nothing else.
                wordSpaces = 0
                resourceName = register(choice, glyphs: result.mapping, for: run.container, page: page)
            }

            // Font and size, if either changed.
            if let resourceName {
                out += "\(PDFObjectWriter.escaped(name: resourceName)) \(PDFObjectWriter.number(size)) Tf\n"
            } else if edit.size != nil {
                out += "\(PDFObjectWriter.escaped(name: run.font.resourceName)) \(PDFObjectWriter.number(size)) Tf\n"
            }

            if let colour = edit.color {
                out += "\(PDFObjectWriter.number(colour.red)) \(PDFObjectWriter.number(colour.green)) "
                    + "\(PDFObjectWriter.number(colour.blue)) rg\n"
            }

            out += "\(literal(encoded)) Tj\n"

            // Put the state back for everything downstream.
            if resourceName != nil || edit.size != nil {
                out += "\(PDFObjectWriter.escaped(name: run.font.resourceName)) "
                    + "\(PDFObjectWriter.number(run.declaredSize)) Tf\n"
            }
            if let colour = edit.color, colour != run.color {
                out += "\(PDFObjectWriter.number(run.color.red)) \(PDFObjectWriter.number(run.color.green)) "
                    + "\(PDFObjectWriter.number(run.color.blue)) rg\n"
            }

            // And put the pen back. `TJ` with a bare number moves it without
            // touching the line matrix, which is the distinction that matters:
            // a `Td` or `Tm` here would also move where the *next line* starts,
            // and the damage would only show up further down the page.
            let advance = advanceInTextSpace(
                widths: newWidth, glyphCount: glyphCount, wordSpaces: wordSpaces,
                size: size, run: run
            )
            let target = run.textAdvance
            let scale = run.declaredSize * run.horizontalScale
            if abs(target - advance) > 0.0001, scale != 0 {
                let adjustment = -(target - advance) * 1000 / scale
                out += "[\(PDFObjectWriter.number(adjustment))] TJ\n"
            }

            return Array(out.utf8)
        }

        /// The advance a run of glyphs produces, in text space.
        /// The advance a run of glyphs produces, in text space — the same sum
        /// the reader accumulates, so the two can be compared directly.
        private func advanceInTextSpace(
            widths: CGFloat, glyphCount: Int, wordSpaces: Int, size: CGFloat, run: PDFTextRun
        ) -> CGFloat {
            (widths / 1000 * size
                + run.characterSpacing * CGFloat(glyphCount)
                + run.wordSpacing * CGFloat(wordSpaces)) * run.horizontalScale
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
            addFonts([name: entry], to: .page, page: destination, into: &writer)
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
                addFonts(additions, to: key.container, page: key.page, into: &writer)
            }
        }

        /// Threads a new `/Font` entry into whichever object actually holds the
        /// resource dictionary.
        ///
        /// `/Resources` can be direct on the page, indirect, or inherited from
        /// a `/Pages` node several levels up — and `/Font` inside it can be
        /// direct or indirect again. Each combination rewrites a different
        /// object, and writing to the wrong one either loses the font or edits
        /// a dictionary shared with pages that never asked for it.
        private mutating func addFonts(
            _ fonts: [String: PDFValue],
            to container: PDFContentContainer,
            page: Int,
            into writer: inout PDFIncrementalWriter
        ) {
            guard !fonts.isEmpty else { return }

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
                    guard let dictionary = file.resolve(node).dictionaryValue else { break }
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

            // /Font inside it, same question again.
            let fontValue = resources["Font"] ?? .null
            if let fontNumber = fontValue.referenceValue?.number {
                var table = currentDictionary(fontNumber)
                table.merge(fonts) { _, new in new }
                writer.set(fontNumber, to: .dictionary(table))
            } else {
                var table = fontValue.dictionaryValue ?? [:]
                table.merge(fonts) { _, new in new }
                resources["Font"] = .dictionary(table)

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

    // MARK: - Re-encoding in the font that is already there

    struct Reencoded {
        var bytes: Data
        /// Summed advance, in thousandths of the font size.
        var width: CGFloat
        var glyphCount: Int
        /// Single-byte code 32s, the only thing word spacing applies to.
        var wordSpaces: Int
    }

    /// Finds codes for text in a font the file already carries.
    ///
    /// Nil means the font can't say it, and the user has to pick one that can.
    /// That happens constantly and is not a defect: fonts in a PDF are almost
    /// always *subsets*, carrying glyphs only for the characters the page
    /// already used. A page reading "Invoice" has no `z`.
    static func reencode(_ text: String, in font: PDFFontInfo) -> Reencoded? {
        guard let setter = PDFTextSetter(font: nil, original: font),
              let setting = setter.set(text)
        else { return nil }
        return Reencoded(
            bytes: setting.bytes,
            width: setting.width,
            glyphCount: setting.glyphCount,
            wordSpaces: setting.wordSpaces
        )
    }
}
