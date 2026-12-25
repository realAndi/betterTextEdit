import CoreGraphics
import Foundation

/// Fills in the fields a document already has, and draws what it filled in.
///
/// Two things have to happen for a filled form to be a filled form, and a
/// writer that does one of them produces something worse than nothing. `/V` is
/// what the field *says* — what a submission carries, what a server reads back,
/// what Preview shows in its form panel. The widget's `/AP /N` is what the page
/// *draws*. Set only the first and the answer is invisible on paper; set only
/// the second and the form is blank to every program that asks it a question.
///
/// So every value written here is written twice: into the field, and into a new
/// appearance stream for each of its widgets, built out of the same setter
/// machinery that rewrites a paragraph. `/NeedAppearances` is deliberately not
/// set. It is the file asking the reader to draw the values itself, which is a
/// request Acrobat honours, Preview honours differently, and the readers on
/// phones ignore — and a document that only looks filled in on the machine it
/// was filled in on is not a filled-in document.
enum PDFFormWriter {
    enum FormError: LocalizedError {
        case notFillable(String)
        case signature
        case noSuchState(String)
        case cannotSet(String, font: String)

        var errorDescription: String? {
            switch self {
            case let .notFillable(name):
                "“\(name)” isn’t a field this document lets anyone fill in."
            case .signature:
                "That’s a signature field."
            case let .noSuchState(state):
                "This form has no “\(state)” to turn on."
            case let .cannotSet(text, font):
                "“\(text)” can’t be written in \(font)."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .signature:
                "It holds a digital signature — a hash of the whole file under a certificate — "
                    + "which betterTextEdit shows but doesn’t make. Sign the page instead."
            default:
                nil
            }
        }
    }

    /// What a field is being set to.
    ///
    /// Two cases rather than one string, because the two are different things
    /// in the file and confusing them is how a checkbox ends up holding the
    /// text "Yes" instead of the state `/Yes`.
    enum Value: Equatable {
        /// Typed into a text field, or picked in a choice field — in which case
        /// it is the *export* value, not the words the reader draws.
        case text(String)
        /// A box ticked or a button in a group picked: the state to turn on, or
        /// nil for none of them.
        case state(String?)
    }

    /// How much of the box is left around the value, over and above the border.
    private static let padding: CGFloat = 1

    /// The smallest a value is ever shrunk to for a field that asks to be
    /// auto-sized. Below this it is not text anybody can read, and a box too
    /// small for what was typed is better overflowing than illegible.
    static let minimumSize: CGFloat = 4

    /// Where auto-sizing starts for a field of several lines, before anything
    /// shrinks it. A single line is sized from its own box instead, which is
    /// exact; the multi-line case cannot be, because how many lines there are
    /// depends on the size being chosen.
    private static let automaticStart: CGFloat = 12

    /// The distance between baselines, as a multiple of the size.
    private static let leading: CGFloat = 1.15

    /// The first face a value is set in when the one the form names cannot say
    /// what was typed, and the one named where nothing can.
    private static let fallbackFace = "Helvetica"

    // MARK: - Setting one

    /// Writes a value into a field and hands back the whole file.
    ///
    /// One incremental update covering the field and every widget it is drawn
    /// through — which for a radio group is the whole group, because a group is
    /// one field with many widgets and the `/AS` of every one of them has to
    /// agree about which is on.
    static func set(_ value: Value, on field: PDFFormReader.Field, in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        try write(value, on: field, in: file, into: &writer)
        return try writer.build()
    }

    /// The same without building the file, for a caller batching it with other
    /// changes.
    static func write(
        _ value: Value,
        on field: PDFFormReader.Field,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        guard field.kind != .signature else { throw FormError.signature }
        guard field.isFillable else { throw FormError.notFillable(field.title) }

        switch (field.kind, value) {
        case let (.checkbox, .state(state)), let (.radio, .state(state)):
            try setState(state, on: field, in: file, into: &writer)
        case let (_, .text(text)):
            try setText(text, on: field, in: file, into: &writer)
        default:
            throw FormError.notFillable(field.title)
        }
    }

    /// The dictionary an object stands at, read through what this update has
    /// already written to it.
    ///
    /// Every write here goes through this, because a field and its one widget
    /// are very often the same object: a form with one box per field merges the
    /// two, and writing `/V` and then `/AS` as two separate replacements would
    /// leave the second standing on bytes that never had the first in them.
    private static func current(
        _ number: Int, in file: PDFFile, _ writer: PDFIncrementalWriter
    ) -> [String: PDFValue] {
        (writer.updates[number] ?? file.object(number)).dictionaryValue ?? [:]
    }

    // MARK: - Ticking a box

    /// Turns one state of a button field on and every other off.
    ///
    /// The `/AS` of *every* widget is written, not just the one being turned
    /// on. A radio group is one field with a widget per button, and setting
    /// `/AS` on the one that was picked leaves the one that was picked before
    /// still showing its own on-state — a form with two answers selected, which
    /// is both wrong and invisible to whoever filled it in, since the appearance
    /// they were looking at is the one that is right.
    ///
    /// No appearance is generated. A button's `/AP /N` is a dictionary of ready
    /// appearances — one per state, drawn by whoever built the form — and
    /// picking between them is the whole of what `/AS` is for. Drawing our own
    /// tick over somebody's designed one would replace their form's look with
    /// ours for no gain.
    private static func setState(
        _ state: String?,
        on field: PDFFormReader.Field,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        let wanted = state ?? PDFFormReader.off
        guard wanted == PDFFormReader.off
            || field.widgets.contains(where: { $0.states.contains(wanted) })
        else { throw FormError.noSuchState(wanted) }

        var dictionary = current(field.number, in: file, writer)
        guard !dictionary.isEmpty else { throw FormError.notFillable(field.title) }
        dictionary["V"] = .name(wanted)
        writer.set(field.number, to: .dictionary(dictionary))

        for widget in field.widgets {
            guard let number = widget.number else { continue }
            var annotation = current(number, in: file, writer)
            guard !annotation.isEmpty else { continue }
            annotation["AS"] = .name(widget.states.contains(wanted) ? wanted : PDFFormReader.off)
            writer.set(number, to: .dictionary(annotation))
        }
    }

    // MARK: - Typing into one

    private static func setText(
        _ text: String,
        on field: PDFFormReader.Field,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        let value = field.maxLength.map { String(text.prefix(max($0, 0))) } ?? text

        var dictionary = current(field.number, in: file, writer)
        guard !dictionary.isEmpty else { throw FormError.notFillable(field.title) }
        // Written even when it is empty, unlike a `/Title` or a note's
        // `/Contents`. A cleared field is a real answer — somebody took the
        // value out — and dropping the entry would hand the field back to
        // whatever an ancestor of it states.
        dictionary["V"] = .string(PDFMetadata.bytes(for: value))
        // Which row of a list is picked. `/V` alone leaves a reader matching
        // strings against `/Opt`, and two options that read the same are then
        // indistinguishable.
        if field.kind == .list || field.kind == .combo {
            let index = field.options.firstIndex { $0.export == value }
            dictionary["I"] = index.map { .array([.integer($0)]) }
        }
        writer.set(field.number, to: .dictionary(dictionary))

        // A password field holds the real text and draws something else. What
        // it draws is still text, and still has to be settable in the face the
        // form names.
        let drawn = field.isPassword
            ? String(repeating: "•", count: value.count)
            : field.display(of: value)

        let style = PDFFormReader.style(of: field.appearance)
        var face = try face(for: style, drawing: drawn, multiline: field.isMultiline, in: file)

        var streams: [(number: Int, stream: PDFStream)] = []
        var glyphs: [CGGlyph: String] = [:]
        for widget in field.widgets {
            guard let number = widget.number else { continue }
            let border = borderWidth(ofWidget: number, in: file)
            let ground = ground(widget, border: border, filled: !field.value.isEmpty, in: file)
            // A widget whose rectangle has collapsed has nothing to draw in and
            // is passed over rather than refused. Forms carry hidden and
            // vestigial widgets beside the ones on the page — a field repeated
            // in a footer, a generator's leftover — and the value typed into the
            // box the user can see is not theirs to turn down.
            guard let laid = layout(
                drawn, in: ground.bbox, style: style, field: field, face: face,
                inset: border + padding
            ) else { continue }

            for line in laid.lines { glyphs.merge(line.setting.mapping) { current, _ in current } }
            streams.append((number, appearance(laid, style: style, ground: ground, face: face)))
        }
        // Not one of them could be drawn in — and a fillable field has at least
        // one widget that can be written to, so an empty list here is every one
        // of them refused. The field would state a value nothing on paper
        // shows, which is the half of a filled form nobody can see.
        guard !streams.isEmpty else {
            throw FormError.cannotSet(drawn, font: face.setter.displayName)
        }

        // The face goes into the file once, however many widgets name it: a
        // field repeated in the header of forty pages must not embed forty
        // copies of Helvetica. A field emptied asks for no glyphs at all, and
        // then nothing is embedded and the appearance names no font — but it is
        // still rewritten, or the value that was taken out goes on being drawn.
        if face.isEmbedded, !glyphs.isEmpty {
            guard let chosen = face.choice?.postScriptName,
                  let reference = PDFFontEmbedder.embed(
                      postScriptName: chosen, usedGlyphs: glyphs, into: &writer
                  )
            else { throw FormError.cannotSet(drawn, font: face.setter.displayName) }
            face.reference = reference
        }

        for (number, stream) in streams {
            var annotation = current(number, in: file, writer)
            guard !annotation.isEmpty else { continue }
            var resolved = stream
            resolved.dictionary["Resources"] = resources(of: stream, naming: face.reference, in: file)
            // The appearance dictionary is written into the widget rather than
            // through whatever object held it. An `/AP` named indirectly can be
            // shared, and replacing it would redraw a widget nobody asked
            // about; the entries beside `/N` — the rollover and down
            // appearances a form may carry — are kept.
            var appearances = file.resolve(annotation["AP"] ?? .null).dictionaryValue ?? [:]
            appearances["N"] = writer.add(.stream(resolved))
            annotation["AP"] = .dictionary(appearances)
            writer.set(number, to: .dictionary(annotation))
        }
    }

    // MARK: - The face

    /// The font a value is set in, and everything needed to lay it out.
    private struct Face {
        var setter: PDFTextSetter
        /// What goes into the appearance's `/Resources /Font`. Filled in after
        /// the layout when the face is being embedded, since embedding needs to
        /// know which glyphs were used.
        var reference: PDFValue
        var ascent: CGFloat
        var descent: CGFloat
        /// The installed face being embedded, where the form's own could not
        /// say what was typed. What goes into the file has to be the face the
        /// layout was measured against, whichever one of them that turned out
        /// to be.
        var choice: PDFFontEmbedder.Choice?

        var isEmbedded: Bool { setter.isEmbedding }
    }

    /// Resolves the font a `/DA` names against the form's `/DR`, and falls back
    /// to embedding one where that font cannot say what was typed.
    ///
    /// The fallback is not a rare path. A `/DR` font is very often a subset
    /// carrying only the characters the form's own labels used, and a name
    /// typed into it with a character the form never printed would be written
    /// as a code the subset has no glyph for — which does not fail, it just
    /// silently drops the character off the page. `PDFTextSetter` answers that
    /// question honestly, so the cost of being wrong here is a face embedded in
    /// the file rather than a form with somebody's name spelled short.
    private static func face(
        for style: PDFFormReader.Style, drawing text: String, multiline: Bool, in file: PDFFile
    ) throws -> Face {
        // Line breaks are laid out rather than set, so they are never asked of
        // a font and must not decide which one is used.
        let asked = text.filter { !$0.isNewline }

        let fonts = file.resolve(PDFFormReader.resources(in: file)["Font"] ?? .null)
        var named = PDFFontInfo()
        if !style.font.isEmpty, let stated = fonts.dictionaryValue?[style.font] {
            let info = PDFFontLoader.load(stated, named: style.font, from: file)
            named = info
            if let setter = PDFTextSetter(font: nil, original: info), setter.canSet(asked) {
                return Face(
                    setter: setter, reference: stated,
                    ascent: info.ascent, descent: info.descent, choice: nil
                )
            }
        }

        for choice in fallbacks(resembling: named) {
            guard let setter = PDFTextSetter(font: choice, original: PDFFontInfo()),
                  setter.canSet(asked)
            else { continue }
            // Filled in for real once the glyphs are known; nothing reads it
            // before then.
            let metrics = PDFFontInfo()
            return Face(
                setter: setter, reference: .null,
                ascent: metrics.ascent, descent: metrics.descent, choice: choice
            )
        }
        throw FormError.cannotSet(text, font: fallbackFace)
    }

    /// The installed faces worth trying, in the order they are worth trying in.
    ///
    /// Helvetica first, because it is what forms are designed around and what a
    /// reader regenerating the appearance itself would have drawn. Then the
    /// installed face nearest the one the form names, so a form set in a face
    /// that has the glyphs keeps its own look rather than changing type for one
    /// filled-in box. Then anything at all that can say it: a value in Greek,
    /// Cyrillic or Japanese is one `/V` carries perfectly well and the box can
    /// show, and refusing it while a font on this machine could set it is
    /// refusing for the sake of it.
    ///
    /// The whole list is walked only where the first two failed, which is a
    /// value none of the ordinary faces can spell — and the alternative there is
    /// telling the user their name cannot be typed.
    private static func fallbacks(resembling font: PDFFontInfo) -> [PDFFontEmbedder.Choice] {
        let installed = PDFFontEmbedder.availableFonts()
        var chain = installed.filter { $0.postScriptName == fallbackFace }
        if let nearest = PDFFontEmbedder.closestMatch(to: font, among: installed) {
            chain.append(nearest)
        }
        return chain + installed
    }

    // MARK: - Laying the value out

    /// One line of the value, already set, and where its baseline starts.
    private struct Line {
        let setting: PDFTextSetter.Setting
        let origin: CGPoint
    }

    private struct Laid {
        let size: CGFloat
        let lines: [Line]
        let box: CGRect
    }

    /// Where every line of the value goes inside the appearance's own box.
    ///
    /// Nil when the face cannot set it, which is the same answer the writing
    /// would give — so nothing is ever committed against a layout that could
    /// not then be written.
    private static func layout(
        _ text: String,
        in box: CGRect,
        style: PDFFormReader.Style,
        field: PDFFormReader.Field,
        face: Face,
        inset: CGFloat
    ) -> Laid? {
        let inner = box.insetBy(dx: min(inset, box.width / 3), dy: min(inset, box.height / 3))
        guard inner.width > 0, inner.height > 0 else { return nil }
        if field.isComb {
            return combed(
                text, in: box, within: inner, cells: field.maxLength ?? 0, style: style, face: face
            )
        }

        let strings: [String]
        let size: CGFloat
        if field.isMultiline {
            size = style.isAutomatic
                ? shrunk(text, to: inner, face: face)
                : max(style.size, minimumSize)
            strings = wrapped(text, at: size, within: inner.width, face: face)
        } else {
            // A single-line field draws one line whatever was typed. A newline
            // in one is a value that arrived from somewhere else — a paste, a
            // form filled in by a program — and a reader shows it as a space.
            let single = text.map { $0.isNewline ? " " : $0 }.reduce(into: "") { $0.append($1) }
            strings = [single]
            size = style.isAutomatic
                ? fitted(single, to: inner, face: face)
                : max(style.size, minimumSize)
        }

        var lines: [Line] = []
        // A list box shows its rows from the top; everything else on one line
        // sits in the middle of its box. The vertical middle is the middle of
        // the letters rather than of the em: a line of type is mostly above its
        // baseline, and centring the baseline itself sets the value low.
        var baseline = field.isMultiline || field.kind == .list
            ? inner.maxY - face.ascent * size
            : inner.midY - (face.ascent + face.descent) / 2 * size

        for line in strings {
            guard let setting = face.setter.set(line) else { return nil }
            let width = setting.width / 1000 * size
            let x: CGFloat = switch field.quadding {
            case 1: inner.minX + (inner.width - width) / 2
            case 2: inner.maxX - width
            default: inner.minX
            }
            lines.append(Line(setting: setting, origin: CGPoint(x: x, y: baseline)))
            baseline -= size * leading
        }
        return Laid(size: size, lines: lines, box: box)
    }

    /// Where every character of a comb field's value goes: one per cell,
    /// centred in it, with nothing wrapped and nothing shared.
    ///
    /// The cells divide the *whole* box by `/MaxLen`, border and all, because
    /// that is where the dividing rules of a comb are drawn — by the form's own
    /// appearance, by Acrobat when it regenerates one — and a character centred
    /// in a cell measured from inside the border sits a border's width off the
    /// rule to its left, visibly, in every box on an SSN line. The vertical
    /// middle is measured the way a single line's is, inside the border.
    ///
    /// Nil where the face cannot set a character, which is the same answer the
    /// writing would give. A value longer than the comb has cells for has
    /// already been cut to `/MaxLen` by the caller, so every character here
    /// has a cell.
    private static func combed(
        _ text: String,
        in box: CGRect,
        within inner: CGRect,
        cells: Int,
        style: PDFFormReader.Style,
        face: Face
    ) -> Laid? {
        let single = text.map { $0.isNewline ? " " : $0 }.reduce(into: "") { $0.append($1) }
        // `/MaxLen` is the number of cells whatever was typed into them; the
        // value's own length is only a floor against a field that states none.
        let cell = box.width / CGFloat(max(cells, single.count, 1))

        let size: CGFloat
        if style.isAutomatic {
            // The height of the box, and the width of a cell against the
            // widest character going into one: a cell's worth of "W" has to
            // fit as surely as a cell's worth of "1".
            let widest = single.compactMap { face.setter.width(of: $0) }.max() ?? 0
            let byHeight = inner.height / max(face.ascent - face.descent, 0.1)
            let byCell = widest > 0 ? (cell - 2) * 1000 / widest : byHeight
            size = max(min(byHeight, byCell), minimumSize)
        } else {
            size = max(style.size, minimumSize)
        }

        let baseline = inner.midY - (face.ascent + face.descent) / 2 * size
        var lines: [Line] = []
        for (index, character) in single.enumerated() {
            guard let setting = face.setter.set(String(character)) else { return nil }
            let width = setting.width / 1000 * size
            let x = box.minX + cell * CGFloat(index) + (cell - width) / 2
            lines.append(Line(setting: setting, origin: CGPoint(x: x, y: baseline)))
        }
        return Laid(size: size, lines: lines, box: box)
    }

    /// The size a single line is drawn at when the field asks to be auto-sized.
    ///
    /// Held to whichever of the two limits bites: the height of the box, so the
    /// letters fit between its edges, and its width, so a long value shrinks
    /// rather than running out of the box it was typed into.
    private static func fitted(_ text: String, to inner: CGRect, face: Face) -> CGFloat {
        let span = max(face.ascent - face.descent, 0.1)
        let byHeight = inner.height / span
        guard let width = face.setter.width(of: text), width > 0 else {
            return max(byHeight, minimumSize)
        }
        return max(min(byHeight, inner.width * 1000 / width), minimumSize)
    }

    /// The same for a field of several lines, which cannot be solved directly:
    /// how many lines the value takes depends on the size it is set at, and the
    /// size depends on how many lines there are. So it is stepped down from the
    /// size an unsized field would otherwise be drawn at until the lines fit.
    private static func shrunk(_ text: String, to inner: CGRect, face: Face) -> CGFloat {
        var size = min(automaticStart, inner.height / max(face.ascent - face.descent, 0.1))
        while size > minimumSize {
            let lines = wrapped(text, at: size, within: inner.width, face: face)
            if CGFloat(lines.count) * size * leading <= inner.height { break }
            size -= 0.5
        }
        return max(size, minimumSize)
    }

    /// The value broken to the width of its box.
    ///
    /// Measured with the same setter the bytes are written with, which is the
    /// rule every wrap in this engine follows: a break decided against one
    /// idea of the font and set with another lands in a different place than
    /// the one it was chosen for.
    private static func wrapped(
        _ text: String, at size: CGFloat, within width: CGFloat, face: Face
    ) -> [String] {
        var out: [String] = []
        for paragraph in text.components(separatedBy: .newlines) {
            var line = ""
            for word in paragraph.split(separator: " ", omittingEmptySubsequences: false) {
                let candidate = line.isEmpty ? String(word) : line + " " + word
                let measured = (face.setter.width(of: candidate) ?? 0) / 1000 * size
                if measured <= width || line.isEmpty {
                    line = candidate
                } else {
                    out.append(line)
                    line = String(word)
                }
            }
            out.append(line)
        }
        return out
    }

    // MARK: - What the widget draws

    /// The part of an appearance that is not the value: the box's own
    /// background and border.
    private struct Ground {
        var bbox: CGRect
        /// Carried through from a recovered appearance, where a rotated field
        /// states one. Nothing here writes a matrix of its own.
        var matrix: PDFValue?
        var resources: [String: PDFValue]
        var operators: Data
    }

    /// The form a widget draws in place of itself.
    private static func appearance(
        _ laid: Laid, style: PDFFormReader.Style, ground: Ground, face: Face
    ) -> PDFStream {
        var body = Data("q\n".utf8)
        body.append(ground.operators)
        body.append(Data("Q\n".utf8))

        // `/Tx BMC … EMC` is how every form writer marks the part of an
        // appearance that is the value rather than the box, and what a reader
        // regenerating appearances replaces. An emptied field keeps the marker
        // and puts nothing inside it, which is what an unfilled field's
        // appearance looks like everywhere.
        var text = "/Tx BMC\n"
        if laid.lines.contains(where: { !$0.setting.bytes.isEmpty }) {
            // Clipped to the box, so a value longer than the field was drawn
            // for stops at its edge rather than running across the page.
            let clip = ground.bbox.insetBy(
                dx: min(1, ground.bbox.width / 4), dy: min(1, ground.bbox.height / 4)
            )
            text += "q\n" + rectangle(clip) + "W\nn\n"
            text += "BT\n"
            text += "\(PDFObjectWriter.escaped(name: fontName)) \(number(laid.size)) Tf\n"
            text += fill(style.color)
            for line in laid.lines {
                text += "1 0 0 1 \(number(line.origin.x)) \(number(line.origin.y)) Tm\n"
                text += "<" + line.setting.bytes.map { String(format: "%02X", $0) }.joined() + "> Tj\n"
            }
            text += "ET\nQ\n"
        }
        body.append(Data((text + "EMC\n").utf8))

        var dictionary: [String: PDFValue] = [
            "Type": .name("XObject"),
            "Subtype": .name("Form"),
            "FormType": .integer(1),
            "BBox": rectangle(box: ground.bbox),
            // Kept as the placeholder the caller replaces once the font it
            // names is known.
            "Resources": .dictionary(ground.resources),
        ]
        if let matrix = ground.matrix { dictionary["Matrix"] = matrix }
        return PDFObjectWriter.stream(body, extra: dictionary)
    }

    /// The name the appearance calls its font by.
    ///
    /// Fixed rather than minted, because the dictionary it goes into is one
    /// this writer builds: the only other names in it are whatever a recovered
    /// background used, and `resources(of:naming:in:)` is what keeps the two
    /// from colliding.
    private static let fontName = "BTEFf"

    /// The appearance's resources with the value's font added under a name
    /// nothing else in them answers to.
    private static func resources(
        of stream: PDFStream, naming font: PDFValue, in file: PDFFile
    ) -> PDFValue {
        var resources = stream.dictionary["Resources"]?.dictionaryValue ?? [:]
        // An emptied field draws no text and names no font, but keeps whatever
        // the box it was recovered from was drawn with.
        guard !font.isNull else { return .dictionary(resources) }
        var fonts = file.resolve(resources["Font"] ?? .null).dictionaryValue ?? [:]
        fonts[fontName] = font
        resources["Font"] = .dictionary(fonts)
        return .dictionary(resources)
    }

    /// The background and border a value is drawn over.
    ///
    /// Taken from the appearance the widget already has wherever that can be
    /// read: whoever built the form drew the box, and redrawing it from `/MK`
    /// would replace a designed field with a rectangle. Everything before the
    /// `/Tx BMC` that opens the value is the box, which is the layout every
    /// form writer produces; `valueStart(in:filled:)` is what settles the rest.
    private static func ground(
        _ widget: PDFFormReader.Widget, border: CGFloat, filled: Bool, in file: PDFFile
    ) -> Ground {
        if let recovered = recovered(widget, filled: filled, in: file) { return recovered }

        let box = CGRect(origin: .zero, size: widget.rect.size)
        let annotation = widget.number.flatMap { file.object($0).dictionaryValue } ?? [:]
        var body = ""

        if let appearance = file.resolve(annotation["MK"] ?? .null).dictionaryValue {
            // An `/MK` that states no colours is a field the author wanted
            // drawn on the paper as it stands, and is honoured as written.
            if let background = color(appearance["BG"], in: file) {
                body += fill(background) + rectangle(box) + "f\n"
            }
            if let edge = color(appearance["BC"], in: file), border > 0 {
                body += stroke(edge, width: border)
                    + rectangle(box.insetBy(dx: border / 2, dy: border / 2)) + "S\n"
            }
        } else {
            // Nothing drawn and nothing said about how it should be: a field
            // like this is invisible on the page, and a value written into one
            // would appear to be floating on the paper. The plain look every
            // reader draws for a field with no appearance at all.
            body += fill(PDFColor(red: 1, green: 1, blue: 1)) + rectangle(box) + "f\n"
            body += stroke(.gray(0.5), width: 1) + rectangle(box.insetBy(dx: 0.5, dy: 0.5)) + "S\n"
        }

        return Ground(bbox: box, matrix: nil, resources: [:], operators: Data(body.utf8))
    }

    private static func recovered(
        _ widget: PDFFormReader.Widget, filled: Bool, in file: PDFFile
    ) -> Ground? {
        guard let number = widget.number,
              let annotation = file.object(number).dictionaryValue,
              let stream = file.resolve(
                  file.resolve(annotation["AP"]).dictionaryValue?["N"] ?? .null
              ).streamValue,
              let decoded = file.decode(stream)
        else { return nil }

        // The operators only mean anything under the box they were written
        // for. A `/BBox` of a different shape is one a reader scales onto the
        // rectangle, and a background recovered from it would be drawn at the
        // wrong size behind text laid out at the right one.
        let bbox = PDFFormReader.rect(stream.dictionary["BBox"], in: file)
        guard bbox.width > 0, bbox.height > 0,
              abs(bbox.width - widget.rect.width) < 0.5,
              abs(bbox.height - widget.rect.height) < 0.5
        else { return nil }

        let bytes = [UInt8](decoded)
        guard let start = valueStart(in: bytes, filled: filled) else { return nil }
        return Ground(
            bbox: bbox,
            matrix: stream.dictionary["Matrix"],
            resources: file.resolve(stream.dictionary["Resources"] ?? .null).dictionaryValue ?? [:],
            operators: Data(bytes[0 ..< start])
        )
    }

    /// Where the value begins in an appearance stream, which is where the box
    /// stops. Nil where the two cannot be told apart at all.
    ///
    /// `/Tx BMC` is the answer wherever it is there. Where it is not, what the
    /// field itself holds decides: a field with no value draws no value, so all
    /// of it is the box — including a prompt, a unit or a currency symbol the
    /// designer set as text inside it, which the first-`BT` rule would throw
    /// away the first time anybody typed. A field that arrives already filled
    /// has that value drawn as text like any other, and everything from the
    /// first `BT` has to go with it; the marker this writer leaves behind is
    /// what keeps the box the next time round.
    private static func valueStart(in bytes: [UInt8], filled: Bool) -> Int? {
        let operations = PDFContentStream.parse(bytes)
        if let marked = operations.first(where: {
            ($0.name == "BMC" || $0.name == "BDC") && $0.operands.first?.nameValue == "Tx"
        }) {
            return marked.range.lowerBound
        }
        guard filled else { return bytes.count }
        // A widget whose appearance draws its value without marking it, which
        // is what a form written by hand looks like.
        if let text = operations.first(where: { $0.name == "BT" }) { return text.range.lowerBound }
        // No text at all, and a value the field says it has: it is being drawn
        // through a nested form. Nothing in the stream says which `Do` is the
        // box and which is the value, so the box is rebuilt from `/MK` rather
        // than kept whole — keeping it would draw the old value under the new
        // one, in the file, for good.
        guard operations.contains(where: { $0.name == "Do" }) else { return bytes.count }
        return nil
    }

    /// How thick the border of a widget is drawn, which is also how far in from
    /// the edge its value sits.
    private static func borderWidth(ofWidget number: Int, in file: PDFFile) -> CGFloat {
        let annotation = file.object(number).dictionaryValue ?? [:]
        guard let style = file.resolve(annotation["BS"]).dictionaryValue else { return 1 }
        guard let width = file.resolve(style["W"] ?? .null).doubleValue else { return 1 }
        return max(CGFloat(width), 0)
    }

    // MARK: - Operators

    private static func color(_ value: PDFValue?, in file: PDFFile) -> PDFColor? {
        PDFColor.components(
            file.resolve(value ?? .null).asArray
                .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        )
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }

    private static func rectangle(_ box: CGRect) -> String {
        "\(number(box.minX)) \(number(box.minY)) \(number(box.width)) \(number(box.height)) re\n"
    }

    private static func rectangle(box: CGRect) -> PDFValue {
        .array([
            .real(Double(box.minX)), .real(Double(box.minY)),
            .real(Double(box.maxX)), .real(Double(box.maxY)),
        ])
    }

    private static func fill(_ color: PDFColor) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) rg\n"
    }

    private static func stroke(_ color: PDFColor, width: CGFloat) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) RG\n"
            + "\(number(width)) w\n"
    }
}
