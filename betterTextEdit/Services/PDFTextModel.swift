import CoreGraphics
import Foundation

/// Where a run's operators live, so an edit knows which object to rewrite.
enum PDFContentContainer: Hashable {
    /// The page's own content, however many stream objects it is spread across.
    case page
    /// A form XObject, by object number. Text drawn through a form is common —
    /// macOS's own PDF printing puts every page inside one — so a reader that
    /// only looks at the page's own stream finds nothing on a great many files.
    case form(Int)
}

/// One run of glyphs, drawn by a single show-text operator, placed on the page.
struct PDFTextRun: Identifiable {
    let id = UUID()

    var text: String
    var glyphs: [PDFFontInfo.Glyph]
    var font: PDFFontInfo

    /// The size named by `Tf`, before any matrix scales it.
    var declaredSize: CGFloat
    /// The em height the glyphs actually come out at on the page.
    var renderedSize: CGFloat
    /// Baseline rotation, in radians. Zero for the overwhelming majority.
    var angle: CGFloat

    /// Baseline start, in page space (PDF's own coordinates: y up from the
    /// bottom-left of the media box).
    var origin: CGPoint
    /// One per glyph, so a click can be resolved to a character.
    var glyphOrigins: [CGPoint]
    /// The point the baseline ends at, which is where inserted text continues.
    var endpoint: CGPoint

    var bounds: CGRect
    var color: PDFColor
    var renderMode: Int

    var characterSpacing: CGFloat
    var wordSpacing: CGFloat
    var horizontalScale: CGFloat
    var rise: CGFloat

    /// The text matrix in force when the run started, which is what a rewrite
    /// has to re-establish.
    var textMatrix: CGAffineTransform
    /// The *line* matrix in force — where the line this run belongs to began.
    ///
    /// Distinct from `textMatrix`, and the distinction is the whole basis of
    /// reflow. `Td`, `Tm`, and `T*` set both; showing glyphs advances only the
    /// text matrix. So a rewrite that has to put a line somewhere else states a
    /// new line matrix, and one that has to leave the following operators alone
    /// states this one again at the end.
    var lineMatrix: CGAffineTransform
    /// How far along the baseline this run starts from that line's beginning,
    /// in text space. Recoverable from the two matrices, but only by inverting
    /// one of them, and a degenerate matrix makes that a guess.
    var offsetInLine: CGFloat
    /// The leading in force — `TL`. Zero on the many files that move between
    /// lines with an explicit `Td` instead, which is why reflow measures the
    /// gap between real baselines first and falls back on this.
    var leading: CGFloat
    /// The text matrix the run left behind. Replacement text of a different
    /// width has to land the pen here anyway, or everything drawn after it
    /// shifts.
    var endTextMatrix: CGAffineTransform
    /// How far the run moved the pen, in the text space its own matrix
    /// defines — the sum of every glyph advance and every `TJ` adjustment.
    ///
    /// Not the distance between the start and end matrices: a `Tm` that
    /// carries its own scale premultiplies that distance, and an edit that
    /// measured it there would put the pen back in the wrong place by exactly
    /// that factor.
    var textAdvance: CGFloat
    var transform: CGAffineTransform
    /// The transform in force when the run was drawn — everything the page did
    /// to its coordinates before the text matrix got a say.
    ///
    /// `transform` above has this multiplied into it along with the font size,
    /// which is what you want to place a glyph and no use at all for going the
    /// other way. Moving a paragraph means turning a distance the user dragged
    /// on screen into a distance in the text space the file writes in, and that
    /// is `(lineMatrix × ctm)` inverted. Recovering it by unpicking `transform`
    /// works for upright text and quietly fails for anything rotated, so it is
    /// kept rather than reconstructed.
    var ctm: CGAffineTransform
    /// What the run is confined to, in page space, or nil for text nothing is
    /// keeping in.
    ///
    /// A form XObject's `/BBox` clips everything drawn through it, and macOS
    /// puts every page it prints inside a form — so on a great many real files
    /// this is the edge that text cannot be moved past. Crossing it does not
    /// error and does not corrupt: the glyphs are still in the file, still
    /// spelled correctly, and simply are not drawn. Knowing where the edge is
    /// is the whole difference between refusing a move and losing a paragraph.
    var containerBounds: CGRect?

    /// Whether the operator carried `TJ` adjustments between its glyphs.
    ///
    /// Those are the writer's own kerning, chosen per glyph pair. Rewriting the
    /// run re-sets the text from its font's own metrics and cannot reproduce
    /// them, so a run that has them will shift slightly inside its own box even
    /// when the total width is put back exactly.
    var hasKerning: Bool

    var container: PDFContentContainer
    /// Where the show-text operator sits in its container's bytes.
    var range: Range<Int>
    var operationIndex: Int

    /// Whether this run can be rewritten with confidence.
    ///
    /// Invisible text is the OCR layer under a scan, and rewriting it changes
    /// what the file says without changing what it looks like. Text with no
    /// dependable character mapping can be shown but not safely re-encoded.
    var isEditable: Bool {
        isVisible && !text.trimmingCharacters(in: .whitespaces).isEmpty && font.hasReliableUnicode
    }

    /// Mode 3 is the only one that paints nothing and masks nothing — the OCR
    /// layer under a scanned page.
    ///
    /// Modes 4 to 7 add the glyphs to the clipping path, and 7 does *only*
    /// that. It reads like "invisible" and is anything but: the shapes go on to
    /// mask whatever is painted next, which is how every design tool sets type
    /// in a gradient or a photograph. Treating mode 7 as hidden loses the
    /// headline off the front of the document.
    var isVisible: Bool { renderMode != 3 }

    /// Text that shows only by masking what comes after it. Editing works, but
    /// the paint behind it was laid out for the old shape.
    var isClippingMask: Bool { renderMode == 7 }
}

/// A colour, flattened to RGB.
///
/// PDF names colours in whichever space the page set up — grey, RGB, CMYK, an
/// ICC profile, a separation with a tint transform. Editing needs a colour to
/// draw the replacement in and to show in a well; it does not need to preserve
/// the space, because a rewrite states its colour afresh.
/// Codable because a saved decoration preset is a colour and some words, and a
/// preset that could not be written down would be no preset.
struct PDFColor: Equatable, Codable {
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0

    static let black = PDFColor()

    /// Whether two colours are the same to the precision a PDF states them at.
    ///
    /// A colour read out of the file, shown in a well, and read back is not
    /// bit-identical to the one it started as. Treating that round trip as a
    /// change would restate the colour on every commit, turning an edit that
    /// leaves no trace into one that does.
    func matches(_ other: PDFColor) -> Bool {
        abs(red - other.red) < 0.002
            && abs(green - other.green) < 0.002
            && abs(blue - other.blue) < 0.002
    }

    static func gray(_ value: CGFloat) -> PDFColor {
        PDFColor(red: value, green: value, blue: value)
    }

    static func cmyk(_ c: CGFloat, _ m: CGFloat, _ y: CGFloat, _ k: CGFloat) -> PDFColor {
        PDFColor(
            red: max(0, 1 - min(1, c + k)),
            green: max(0, 1 - min(1, m + k)),
            blue: max(0, 1 - min(1, y + k))
        )
    }

    /// Reads however many components an `sc`/`scn` happened to carry.
    static func components(_ values: [CGFloat]) -> PDFColor? {
        switch values.count {
        case 1: gray(values[0])
        case 3: PDFColor(red: values[0], green: values[1], blue: values[2])
        case 4: cmyk(values[0], values[1], values[2], values[3])
        default: nil
        }
    }
}

// MARK: - Reading a page's text

/// Walks a page's operators and works out where every glyph landed.
///
/// This is the graphics-state machine PDF assumes a reader has: a matrix stack,
/// a text matrix that advances as glyphs are shown, and the spacing parameters
/// that decide by how much. Getting it right is what separates "text somewhere
/// on this page" from "this character, at this point, in this font" — and only
/// the second one supports editing.
struct PDFPageText {
    var runs: [PDFTextRun] = []
    /// The bytes each container is made of, keyed the way runs name them.
    var content: [PDFContentContainer: [UInt8]] = [:]
    /// The `/Font` resources reachable from each container.
    var fonts: [PDFContentContainer: [String: PDFFontInfo]] = [:]
    var mediaBox: CGRect = .zero
    /// The part of it a reader shows, which is what the page's own margins are
    /// measured against. The whole media box on the many files that state no
    /// other.
    var cropBox: CGRect = .zero

    var isEmpty: Bool { runs.isEmpty }
}

enum PDFTextReader {
    /// The most operations one page is allowed to contribute before we stop.
    /// A generated map or chart can hold millions, none of them text.
    private static let operationBudget = 2_000_000

    static func read(page: PDFValue, in file: PDFFile) -> PDFPageText {
        var result = PDFPageText()
        result.mediaBox = file.mediaBox(forPage: page)
        result.cropBox = file.cropBox(forPage: page)

        guard let contents = file.contentBytes(forPage: page) else { return result }
        let bytes = [UInt8](contents)
        result.content[.page] = bytes

        let resources = file.inherited("Resources", forPage: page).dictionaryValue ?? [:]

        var reader = Reader(file: file, result: result)
        // Positions come out in the page's own coordinates, unshifted — which
        // is the same space PDFKit reports and accepts, so a run's bounds can
        // go straight to `PDFView.convert(_:from:)` without a correction that
        // would be wrong for exactly the pages that need one.
        // The page's own content is bounded by nothing. Its media box does
        // confine what a reader will show, but text can legitimately sit right
        // up to that edge, and a paragraph moved off the page is a mistake the
        // user can see and undo — unlike one moved out of a form, which simply
        // stops being drawn with no sign that anything happened.
        reader.run(
            bytes: bytes, container: .page, resources: resources,
            ctm: .identity, bounds: nil, depth: 0
        )
        return reader.result
    }

    // MARK: The machine

    private struct State {
        var ctm = CGAffineTransform.identity
        var fill = PDFColor.black
        var fillComponents: [CGFloat] = []
        var font: PDFFontInfo?
        var fontResource = ""
        var fontSize: CGFloat = 0
        var characterSpacing: CGFloat = 0
        var wordSpacing: CGFloat = 0
        var horizontalScale: CGFloat = 1
        var leading: CGFloat = 0
        var rise: CGFloat = 0
        var renderMode = 0
        /// What is drawn under this state is confined to, in page space. Held
        /// on the state rather than beside it so that `q` and `Q` save and
        /// restore it along with everything else, which is what the spec says
        /// happens to a clip.
        var bounds: CGRect?
    }

    private struct Reader {
        let file: PDFFile
        var result: PDFPageText
        var budget = operationBudget
        /// Forms already being drawn, so one that draws itself can't recurse
        /// forever.
        var openForms: Set<Int> = []

        mutating func run(
            bytes: [UInt8],
            container: PDFContentContainer,
            resources: [String: PDFValue],
            ctm: CGAffineTransform,
            bounds: CGRect?,
            depth: Int
        ) {
            guard depth < 12, budget > 0 else { return }

            let fonts = loadFonts(from: resources)
            result.fonts[container, default: [:]].merge(fonts) { current, _ in current }

            let operations = PDFContentStream.parse(bytes)
            budget -= operations.count

            var state = State()
            state.ctm = ctm
            state.bounds = bounds
            var stack: [State] = []

            // The text object's two matrices: `tm` advances as glyphs are
            // shown, `tlm` remembers where the current line started so `T*` can
            // return to it.
            var tm = CGAffineTransform.identity
            var tlm = CGAffineTransform.identity
            /// How far the pen has advanced along the current baseline since
            /// the line began. Reset by every operator that moves the line.
            var offsetInLine: CGFloat = 0
            /// The path being built, as the box that contains it, in page
            /// space — and whether a `W` has asked for it to become the clip.
            var path = CGRect.null
            var clipping = false

            for (index, operation) in operations.enumerated() {
                let numbers = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }

                switch operation.name {
                case "q":
                    stack.append(state)
                case "Q":
                    if let previous = stack.popLast() { state = previous }
                case "cm":
                    guard numbers.count >= 6 else { break }
                    state.ctm = matrix(numbers).concatenating(state.ctm)

                case "BT":
                    tm = .identity
                    tlm = .identity
                    offsetInLine = 0
                case "ET":
                    break

                case "Tf":
                    state.fontResource = operation.operands.first?.nameValue ?? ""
                    state.fontSize = numbers.last ?? state.fontSize
                    state.font = fonts[state.fontResource]
                case "Tc": state.characterSpacing = numbers.first ?? 0
                case "Tw": state.wordSpacing = numbers.first ?? 0
                case "Tz": state.horizontalScale = (numbers.first ?? 100) / 100
                case "TL": state.leading = numbers.first ?? 0
                case "Ts": state.rise = numbers.first ?? 0
                case "Tr": state.renderMode = Int(numbers.first ?? 0)

                case "Td":
                    guard numbers.count >= 2 else { break }
                    tlm = CGAffineTransform(translationX: numbers[0], y: numbers[1]).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0
                case "TD":
                    guard numbers.count >= 2 else { break }
                    state.leading = -numbers[1]
                    tlm = CGAffineTransform(translationX: numbers[0], y: numbers[1]).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0
                case "Tm":
                    guard numbers.count >= 6 else { break }
                    tlm = matrix(numbers)
                    tm = tlm
                    offsetInLine = 0
                case "T*":
                    tlm = CGAffineTransform(translationX: 0, y: -state.leading).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0

                case "Tj":
                    guard let text = operation.operands.last?.stringBytes else { break }
                    show([.string(text)], state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container,
                         operation: operation, index: index)
                case "TJ":
                    guard let items = operation.operands.last?.arrayValue else { break }
                    show(items, state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container,
                         operation: operation, index: index)
                case "'":
                    tlm = CGAffineTransform(translationX: 0, y: -state.leading).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0
                    guard let text = operation.operands.last?.stringBytes else { break }
                    show([.string(text)], state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container,
                         operation: operation, index: index)
                case "\"":
                    // `aw ac string "` sets word and character spacing first.
                    if numbers.count >= 2 {
                        state.wordSpacing = numbers[0]
                        state.characterSpacing = numbers[1]
                    }
                    tlm = CGAffineTransform(translationX: 0, y: -state.leading).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0
                    guard let text = operation.operands.last?.stringBytes else { break }
                    show([.string(text)], state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container,
                         operation: operation, index: index)

                // MARK: The clipping path
                //
                // Only ever its bounding box. A clip is an arbitrary path and
                // reproducing one exactly would mean carrying a path
                // rasteriser through the reader to answer a question with two
                // answers: may this text be moved here, and is this text
                // visible at all. The box is a superset of the real region, so
                // it can say a run is inside one that in truth clips it at the
                // corner — and can never say a run is outside a clip that in
                // fact contains it, which is the direction that would refuse a
                // move that would have worked.
                case "m", "l":
                    guard numbers.count >= 2 else { break }
                    path = path.union(dot(numbers[0], numbers[1], state.ctm))
                case "c":
                    guard numbers.count >= 6 else { break }
                    // The control points contain the curve, so their box does.
                    for index in stride(from: 0, to: 6, by: 2) {
                        path = path.union(dot(numbers[index], numbers[index + 1], state.ctm))
                    }
                case "v", "y":
                    guard numbers.count >= 4 else { break }
                    for index in stride(from: 0, to: 4, by: 2) {
                        path = path.union(dot(numbers[index], numbers[index + 1], state.ctm))
                    }
                case "re":
                    guard numbers.count >= 4 else { break }
                    path = path.union(CGRect(
                        x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]
                    ).applying(state.ctm))
                case "h":
                    break

                case "W", "W*":
                    // The clip is not set here. It comes into force after the
                    // painting operator that ends the path, which is what lets
                    // `... re W n` clip without also drawing a rectangle.
                    clipping = true

                case "n", "f", "F", "f*", "S", "s", "B", "B*", "b", "b*":
                    if clipping, !path.isNull {
                        state.bounds = state.bounds.map { $0.intersection(path) } ?? path
                    }
                    clipping = false
                    path = .null

                case "g": state.fill = .gray(numbers.first ?? 0)
                case "rg":
                    guard numbers.count >= 3 else { break }
                    state.fill = PDFColor(red: numbers[0], green: numbers[1], blue: numbers[2])
                case "k":
                    guard numbers.count >= 4 else { break }
                    state.fill = .cmyk(numbers[0], numbers[1], numbers[2], numbers[3])
                case "cs":
                    // A new space resets the colour to its initial value, which
                    // is black in every space that matters here.
                    state.fill = .black
                case "sc", "scn":
                    if let colour = PDFColor.components(numbers) { state.fill = colour }

                case "Do":
                    guard let name = operation.operands.last?.nameValue else { break }
                    draw(form: name, resources: resources, state: state, depth: depth)

                default:
                    break
                }

                if budget <= 0 { break }
            }
        }

        /// One point of a path, as a box of no size, ready to be unioned in.
        private func dot(_ x: CGFloat, _ y: CGFloat, _ ctm: CGAffineTransform) -> CGRect {
            CGRect(origin: CGPoint(x: x, y: y).applying(ctm), size: .zero)
        }

        // MARK: Showing text

        private mutating func show(
            _ items: [PDFValue],
            state: State,
            tm: inout CGAffineTransform,
            tlm: CGAffineTransform,
            offsetInLine: inout CGFloat,
            container: PDFContentContainer,
            operation: PDFOperation,
            index: Int
        ) {
            guard let font = state.font, state.fontSize != 0 else {
                // Still has to advance nothing — without a font there is no
                // width to advance by.
                return
            }

            var glyphs: [PDFFontInfo.Glyph] = []
            var origins: [CGPoint] = []
            var boxes: [CGRect] = []
            var text = ""
            let startMatrix = tm
            let startOffset = offsetInLine
            var totalAdvance: CGFloat = 0
            var kerned = false

            for item in items {
                if let adjustment = item.doubleValue, item.stringBytes == nil {
                    // A TJ number moves the pen backwards, in thousandths.
                    let shift = -CGFloat(adjustment) / 1000 * state.fontSize * state.horizontalScale
                    if adjustment != 0 { kerned = true }
                    totalAdvance += shift
                    tm = CGAffineTransform(translationX: shift, y: 0).concatenating(tm)
                    continue
                }
                guard let bytes = item.stringBytes else { continue }

                for glyph in font.decode(bytes) {
                    let render = CGAffineTransform(
                        a: state.fontSize * state.horizontalScale, b: 0,
                        c: 0, d: state.fontSize,
                        tx: 0, ty: state.rise
                    ).concatenating(tm).concatenating(state.ctm)

                    origins.append(CGPoint(x: render.tx, y: render.ty))
                    glyphs.append(glyph)
                    text += glyph.text

                    let width = glyph.width / 1000
                    let box = CGRect(
                        x: 0, y: font.descent,
                        width: width, height: font.ascent - font.descent
                    )
                    boxes.append(box.applying(render))

                    // The advance the spec spells out: glyph width scaled by the
                    // font size, plus the spacing parameters, all scaled
                    // horizontally. Word spacing applies to a one-byte code 32
                    // and to nothing else.
                    let advance = (width * state.fontSize
                        + state.characterSpacing
                        + (glyph.isWordSpace ? state.wordSpacing : 0)) * state.horizontalScale
                    totalAdvance += advance
                    tm = CGAffineTransform(translationX: advance, y: 0).concatenating(tm)
                }
            }

            offsetInLine = startOffset + totalAdvance
            guard !glyphs.isEmpty else { return }

            let end = CGAffineTransform(
                a: state.fontSize * state.horizontalScale, b: 0,
                c: 0, d: state.fontSize, tx: 0, ty: state.rise
            ).concatenating(tm).concatenating(state.ctm)
            let endpoint = CGPoint(x: end.tx, y: end.ty)

            let render = CGAffineTransform(
                a: state.fontSize * state.horizontalScale, b: 0,
                c: 0, d: state.fontSize, tx: 0, ty: state.rise
            ).concatenating(startMatrix).concatenating(state.ctm)

            var bounds = boxes.first ?? .zero
            for box in boxes.dropFirst() { bounds = bounds.union(box) }

            result.runs.append(PDFTextRun(
                text: text,
                glyphs: glyphs,
                font: font,
                declaredSize: state.fontSize,
                renderedSize: hypot(render.c, render.d),
                angle: atan2(render.b, render.a),
                origin: origins[0],
                glyphOrigins: origins,
                endpoint: endpoint,
                bounds: bounds,
                color: state.fill,
                renderMode: state.renderMode,
                characterSpacing: state.characterSpacing,
                wordSpacing: state.wordSpacing,
                horizontalScale: state.horizontalScale,
                rise: state.rise,
                textMatrix: startMatrix,
                lineMatrix: tlm,
                offsetInLine: startOffset,
                leading: state.leading,
                endTextMatrix: tm,
                textAdvance: totalAdvance,
                transform: render,
                ctm: state.ctm,
                containerBounds: state.bounds,
                hasKerning: kerned,
                container: container,
                range: operation.range,
                operationIndex: index
            ))
        }

        // MARK: Forms

        private mutating func draw(
            form name: String,
            resources: [String: PDFValue],
            state: State,
            depth: Int
        ) {
            let xobjects = file.resolve(resources["XObject"] ?? .null).dictionaryValue ?? [:]
            guard let entry = xobjects[name] else { return }
            let number = entry.referenceValue?.number

            guard let stream = file.resolve(entry).streamValue,
                  stream.dictionary["Subtype"]?.nameValue == "Form",
                  let body = file.decode(stream)
            else { return }

            // Only a form we can name can be edited, since an edit has to say
            // which object it is rewriting.
            guard let number, openForms.insert(number).inserted else { return }
            defer { openForms.remove(number) }

            let bytes = [UInt8](body)
            result.content[.form(number)] = bytes

            var ctm = state.ctm
            let matrixValues = file.resolve(stream.dictionary["Matrix"] ?? .null)
                .asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            if matrixValues.count >= 6 { ctm = matrix(matrixValues).concatenating(ctm) }

            // The form's own edge, in page space.
            //
            // `/BBox` is stated in the form's coordinates, so it arrives here
            // through the same composed transform its contents do. A matrix
            // that turns or shears the form leaves a rectangle that is no
            // longer a rectangle; `CGRect.applying` answers with the box that
            // contains it, which is the honest approximation — it can only ever
            // say a run is inside when it is near the corner of a rotated box,
            // never that one is outside when it is in.
            //
            // A form inside a form is confined by both.
            var inner = state.bounds
            let boxValues = file.resolve(stream.dictionary["BBox"] ?? .null)
                .asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            if boxValues.count >= 4 {
                let box = CGRect(
                    x: min(boxValues[0], boxValues[2]),
                    y: min(boxValues[1], boxValues[3]),
                    width: abs(boxValues[2] - boxValues[0]),
                    height: abs(boxValues[3] - boxValues[1])
                ).applying(ctm)
                inner = inner.map { $0.intersection(box) } ?? box
            }

            // A form without its own resources inherits the ones in force.
            let resolved = file.resolve(stream.dictionary["Resources"] ?? .null).dictionaryValue ?? resources

            run(
                bytes: bytes, container: .form(number), resources: resolved,
                ctm: ctm, bounds: inner, depth: depth + 1
            )
        }

        private func loadFonts(from resources: [String: PDFValue]) -> [String: PDFFontInfo] {
            let dictionary = file.resolve(resources["Font"] ?? .null).dictionaryValue ?? [:]
            var out: [String: PDFFontInfo] = [:]
            for (name, value) in dictionary {
                out[name] = PDFFontLoader.load(value, named: name, from: file)
            }
            return out
        }
    }

    private static func matrix(_ values: [CGFloat]) -> CGAffineTransform {
        CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
    }
}
