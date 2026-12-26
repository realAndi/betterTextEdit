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

    /// What the operator does before it shows anything, spelled as operators of
    /// its own.
    ///
    /// Empty for `Tj` and `TJ`. `'` moves to the next line first and `"` sets
    /// the spacing as well, and both of those outlast the operator — so
    /// whatever replaces one has to go on doing them, or every line below it
    /// moves up.
    var preamble = ""
    /// The operators that set the colours the run is painted in, exactly as the
    /// page wrote them.
    ///
    /// `color` says what the fill looks like; this says what it *is*. Putting a
    /// spot colour or a pattern back as the RGB it resembles changes what a
    /// press prints and what everything after the run is painted in.
    var fillOperators = "0 g"
    var strokeOperators = "0 G"
    /// The colour glyphs are outlined in, and the width of the outline in the
    /// units the run was drawn in.
    var strokeColor = PDFColor.black
    var lineWidth: CGFloat = 1
    /// How much of the page shows through the fill and the outline: 1 is none.
    var fillOpacity: CGFloat = 1
    var strokeOpacity: CGFloat = 1
    /// Which of the page's clips it is seen through, outermost first.
    var clips: [Int] = []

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

    /// Whether the glyphs are outlined, which is painted in the other colour.
    /// Nearly always a word processor thickening a face it has no bold of.
    var isStroked: Bool { [1, 2, 5, 6].contains(renderMode) }

    /// The run's own text space to the page's, without the pen.
    var pageMatrix: CGAffineTransform { lineMatrix.concatenating(ctm) }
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

    /// The colour as an operator: `rg` to fill with it, `RG` to outline.
    func operators(_ name: String) -> String {
        [red, green, blue].map(PDFObjectWriter.number).joined(separator: " ") + " " + name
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
    /// The lines and boxes that could be there for the sake of some words.
    var marks: [PDFPageMark] = []
    /// Everything else that is drawn: pictures, curves, upright lines. What
    /// they are isn't looked into, only that something is there.
    var graphics: [PDFPageShape] = []
    /// The windows anything on the page is seen through.
    var clips: [PDFPageShape] = []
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
            state: State(), depth: 0
        )
        return reader.result
    }

    // MARK: The machine

    /// Where the operators that set a colour are, in the bytes being read.
    private struct Paint {
        var space: PDFColorSpace?
        var spaceRange: Range<Int>?
        var valueRange: Range<Int>?
        /// What to say for a colour set before these bytes began — by the page,
        /// for a form drawn on it — whose own names may mean nothing here.
        var inherited: String?

        func operators(in bytes: [UInt8], initially: String) -> String {
            let ranges = [spaceRange, valueRange].compactMap { $0 }
            guard !ranges.isEmpty else { return inherited ?? initially }
            return ranges.map { String(decoding: bytes[$0], as: UTF8.self) }.joined(separator: " ")
        }
    }

    private struct State {
        var ctm = CGAffineTransform.identity
        var fill = PDFColor.black
        var fillSource = Paint()
        var stroke = PDFColor.black
        var strokeSource = Paint()
        var lineWidth: CGFloat = 1
        var fillOpacity: CGFloat = 1
        var strokeOpacity: CGFloat = 1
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
        var clips: [Int] = []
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
            state initial: State,
            depth: Int
        ) {
            guard depth < 12, budget > 0 else { return }

            let fonts = loadFonts(from: resources)
            result.fonts[container, default: [:]].merge(fonts) { current, _ in current }

            let operations = PDFContentStream.parse(bytes)
            budget -= operations.count

            var state = initial
            var stack: [State] = []
            var spaces: [String: PDFColorSpace] = [:]
            func space(_ operation: PDFOperation) -> PDFColorSpace? {
                guard let name = operation.operands.last?.nameValue else { return nil }
                if let cached = spaces[name] { return cached }
                let table = file.resolve(resources["ColorSpace"] ?? .null).dictionaryValue ?? [:]
                let found = PDFColorSpace.read(table[name] ?? .name(name), in: file)
                spaces[name] = found
                return found
            }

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
            var shapes: [(points: [CGPoint], range: Range<Int>, isStraight: Bool)] = []
            var pathStart: Int?
            func trace(_ operation: PDFOperation, _ point: CGPoint? = nil, isStraight: Bool = true) {
                guard let last = shapes.indices.last else { return }
                if let point { shapes[last].points.append(point) }
                shapes[last].range = shapes[last].range.lowerBound ..< operation.range.upperBound
                shapes[last].isStraight = shapes[last].isStraight && isStraight
            }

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
                         offsetInLine: &offsetInLine, container: container, bytes: bytes,
                         operation: operation, index: index)
                case "TJ":
                    guard let items = operation.operands.last?.arrayValue else { break }
                    show(items, state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container, bytes: bytes,
                         operation: operation, index: index)
                case "'":
                    tlm = CGAffineTransform(translationX: 0, y: -state.leading).concatenating(tlm)
                    tm = tlm
                    offsetInLine = 0
                    guard let text = operation.operands.last?.stringBytes else { break }
                    show([.string(text)], state: state, tm: &tm, tlm: tlm,
                         offsetInLine: &offsetInLine, container: container, bytes: bytes,
                         operation: operation, index: index, preamble: "T*")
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
                         offsetInLine: &offsetInLine, container: container, bytes: bytes,
                         operation: operation, index: index,
                         preamble: PDFObjectWriter.number(state.wordSpacing) + " Tw "
                             + PDFObjectWriter.number(state.characterSpacing) + " Tc T*")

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
                    let point = CGPoint(x: numbers[0], y: numbers[1]).applying(state.ctm)
                    pathStart = pathStart ?? operation.range.lowerBound
                    if operation.name == "m" {
                        shapes.append(([point], operation.range, true))
                    } else {
                        trace(operation, point)
                    }
                case "c":
                    trace(operation, isStraight: false)
                    guard numbers.count >= 6 else { break }
                    // The control points contain the curve, so their box does.
                    for index in stride(from: 0, to: 6, by: 2) {
                        path = path.union(dot(numbers[index], numbers[index + 1], state.ctm))
                    }
                case "v", "y":
                    trace(operation, isStraight: false)
                    guard numbers.count >= 4 else { break }
                    for index in stride(from: 0, to: 4, by: 2) {
                        path = path.union(dot(numbers[index], numbers[index + 1], state.ctm))
                    }
                case "re":
                    guard numbers.count >= 4 else { break }
                    let box = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
                    path = path.union(box.applying(state.ctm))
                    pathStart = pathStart ?? operation.range.lowerBound
                    shapes.append((
                        [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                         CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
                            .map { $0.applying(state.ctm) },
                        operation.range, true
                    ))
                case "h":
                    trace(operation)

                case "W", "W*":
                    // The clip is not set here. It comes into force after the
                    // painting operator that ends the path, which is what lets
                    // `... re W n` clip without also drawing a rectangle.
                    clipping = true

                case "n", "f", "F", "f*", "S", "s", "B", "B*", "b", "b*":
                    if clipping, !path.isNull {
                        state.bounds = state.bounds.map { $0.intersection(path) } ?? path
                        // One that paints as well can't be moved without moving
                        // what it paints.
                        let isPlain = operation.name == "n"
                        state.clips.append(result.clips.count)
                        result.clips.append(PDFPageShape(
                            bounds: path, container: container,
                            range: isPlain ? pathStart.map { $0 ..< operation.range.upperBound } : nil, ctm: state.ctm
                        ))
                    }
                    let start = pathStart
                    pathStart = nil
                    if !clipping, operation.name != "n", !path.isNull,
                       !mark(shapes, painting: operation.name, state: state, container: container) {
                        result.graphics.append(PDFPageShape(
                            bounds: path, container: container,
                            range: start.map { $0 ..< operation.range.upperBound }, ctm: state.ctm, clips: state.clips
                        ))
                    }
                    clipping = false
                    path = .null
                    shapes.removeAll(keepingCapacity: true)

                case "g":
                    state.fill = .gray(numbers.first ?? 0)
                    state.fillSource = Paint(valueRange: operation.range)
                case "rg":
                    guard numbers.count >= 3 else { break }
                    state.fill = PDFColor(red: numbers[0], green: numbers[1], blue: numbers[2])
                    state.fillSource = Paint(valueRange: operation.range)
                case "k":
                    guard numbers.count >= 4 else { break }
                    state.fill = .cmyk(numbers[0], numbers[1], numbers[2], numbers[3])
                    state.fillSource = Paint(valueRange: operation.range)
                case "cs":
                    // A new space resets the colour to its initial value.
                    let space = space(operation)
                    state.fill = space?.initial ?? .black
                    state.fillSource = Paint(space: space, spaceRange: operation.range)
                case "sc", "scn":
                    if let colour = state.fillSource.space?.color(numbers) ?? PDFColor.components(numbers) {
                        state.fill = colour
                    }
                    state.fillSource.valueRange = operation.range
                case "G", "RG", "K":
                    if let colour = PDFColor.components(numbers) { state.stroke = colour }
                    state.strokeSource = Paint(valueRange: operation.range)
                case "CS":
                    let space = space(operation)
                    state.stroke = space?.initial ?? .black
                    state.strokeSource = Paint(space: space, spaceRange: operation.range)
                case "SC", "SCN":
                    if let colour = state.strokeSource.space?.color(numbers) ?? PDFColor.components(numbers) {
                        state.stroke = colour
                    }
                    state.strokeSource.valueRange = operation.range
                case "w":
                    state.lineWidth = numbers.first ?? state.lineWidth
                case "gs":
                    guard let name = operation.operands.last?.nameValue else { break }
                    let table = file.resolve(resources["ExtGState"] ?? .null).dictionaryValue ?? [:]
                    let entry = file.resolve(table[name]).dictionaryValue ?? [:]
                    if let value = file.resolve(entry["ca"]).doubleValue { state.fillOpacity = CGFloat(value) }
                    if let value = file.resolve(entry["CA"]).doubleValue { state.strokeOpacity = CGFloat(value) }
                    if let value = file.resolve(entry["LW"]).doubleValue { state.lineWidth = CGFloat(value) }

                case PDFContentStream.inlineImage:
                    picture(operation, in: container, state: state)
                case "sh":
                    result.graphics.append(PDFPageShape(
                        bounds: state.bounds ?? result.mediaBox, container: container,
                        range: operation.range, ctm: state.ctm, clips: state.clips
                    ))

                case "Do":
                    guard let name = operation.operands.last?.nameValue else { break }
                    if isPicture(name, in: resources) {
                        picture(operation, in: container, state: state)
                        break
                    }
                    draw(form: name, resources: resources, state: state, depth: depth)

                default:
                    break
                }

                if budget <= 0 { break }
            }
        }

        /// Notes the shapes just painted, if they could be underlines, lines
        /// through something, or tints: level boxes filled and level lines
        /// stroked, and nothing else among them.
        private mutating func mark(
            _ shapes: [(points: [CGPoint], range: Range<Int>, isStraight: Bool)],
            painting: String, state: State, container: PDFContentContainer
        ) -> Bool {
            let isFill = ["f", "F", "f*"].contains(painting), isStroke = painting == "S"
            guard isFill || isStroke else { return false }
            var found: [PDFPageMark] = []
            for shape in shapes {
                guard shape.isStraight else { return false }
                let xs = shape.points.map(\.x), ys = shape.points.map(\.y)
                guard let left = xs.min(), let right = xs.max(), let low = ys.min(), let high = ys.max(),
                      right - left > 0.5
                else { return false }
                if isStroke {
                    guard shape.points.count == 2, high - low < 0.01 else { return false }
                } else {
                    let atCorners = shape.points.allSatisfy {
                        (abs($0.x - left) < 0.01 || abs($0.x - right) < 0.01)
                            && (abs($0.y - low) < 0.01 || abs($0.y - high) < 0.01)
                    }
                    guard atCorners, (4 ... 5).contains(shape.points.count), high > low else { return false }
                }
                found.append(PDFPageMark(
                    shape: isFill ? .box : .rule,
                    bounds: CGRect(x: left, y: low, width: right - left, height: isFill ? high - low : 0),
                    container: container, range: shape.range, ctm: state.ctm,
                    color: isFill ? state.fill : state.stroke, lineWidth: state.lineWidth, clips: state.clips
                ))
            }
            result.marks += found
            return !found.isEmpty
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
            bytes source: [UInt8],
            operation: PDFOperation,
            index: Int,
            preamble: String = ""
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
            let gaps = wordGaps(in: items, font: font, state: state)
            var shown = 0
            // The space the writer made by moving the pen rather than by
            // showing one, put back as a character that draws nothing.
            func open(_ gap: CGFloat) {
                let start = CGAffineTransform(translationX: -gap, y: state.rise)
                    .concatenating(tm).concatenating(state.ctm)
                origins.append(CGPoint(x: start.tx, y: start.ty))
                glyphs.append(.gap)
                text += " "
            }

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
                    if let gap = gaps[shown] { open(gap) }
                    shown += 1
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
            if let gap = gaps[shown] { open(gap) }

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
                operationIndex: index,
                preamble: preamble,
                fillOperators: state.fillSource.operators(in: source, initially: "0 g"),
                strokeOperators: state.strokeSource.operators(in: source, initially: "0 G"),
                strokeColor: state.stroke,
                lineWidth: state.lineWidth,
                fillOpacity: state.fillOpacity,
                strokeOpacity: state.strokeOpacity,
                clips: state.clips
            ))
        }

        /// How far the pen has to jump between two glyphs to have left a space
        /// between two words, as a fraction of the size. The same distance the
        /// line reader calls a space between two runs.
        private static let wordGap: CGFloat = 0.16

        /// Which glyphs of one `TJ` have a word gap in front of them, and how
        /// wide it is in text space. A gap after the last glyph is keyed by how
        /// many glyphs there are.
        ///
        /// TeX never shows a space. It moves the pen by a third of an em and
        /// carries on, so everything it sets reads as one unbroken word unless
        /// the jump is taken for what it is.
        private func wordGaps(in items: [PDFValue], font: PDFFontInfo, state: State) -> [Int: CGFloat] {
            guard items.count > 1 else { return [:] }
            var out: [Int: CGFloat] = [:]
            var shown = 0, joins = 0
            var pending: CGFloat = 0
            var previousIsSpace = true

            for item in items {
                if let adjustment = item.doubleValue, item.stringBytes == nil {
                    pending -= CGFloat(adjustment) / 1000
                    continue
                }
                guard let bytes = item.stringBytes else { continue }
                for glyph in font.decode(bytes) {
                    let isSpace = !glyph.text.isEmpty && glyph.text.allSatisfy(\.isWhitespace)
                    if shown > 0 { joins += 1 }
                    if pending > Self.wordGap, !previousIsSpace, !isSpace {
                        out[shown] = pending * state.fontSize * state.horizontalScale
                    }
                    pending = 0
                    previousIsSpace = isSpace
                    shown += 1
                }
            }
            // Type spread out letter by letter jumps before every letter, and
            // none of those is the end of a word.
            if joins >= 3, out.count * 3 > joins * 2 { return [:] }
            if pending > Self.wordGap, !previousIsSpace {
                out[shown] = pending * state.fontSize * state.horizontalScale
            }
            return out
        }

        /// A picture fills the unit square of whatever it is drawn in.
        private mutating func picture(_ operation: PDFOperation, in container: PDFContentContainer, state: State) {
            result.graphics.append(PDFPageShape(
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1).applying(state.ctm), container: container,
                range: operation.range, ctm: state.ctm, clips: state.clips
            ))
        }

        private func isPicture(_ name: String, in resources: [String: PDFValue]) -> Bool {
            let xobjects = file.resolve(resources["XObject"] ?? .null).dictionaryValue ?? [:]
            return file.resolve(xobjects[name]).streamValue?.dictionary["Subtype"]?.nameValue == "Image"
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
            var clips = state.clips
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
                clips.append(result.clips.count)
                result.clips.append(PDFPageShape(bounds: box, container: .form(number), range: nil, ctm: ctm))
            }

            // A form without its own resources inherits the ones in force.
            let resolved = file.resolve(stream.dictionary["Resources"] ?? .null).dictionaryValue ?? resources

            // And it starts in the state it was drawn in, colour included.
            var start = state
            start.ctm = ctm
            start.bounds = inner
            start.clips = clips
            let fill = state.fill
            start.fillSource = Paint(inherited: fill == .black ? nil : fill.operators("rg"))
            let stroke = state.stroke
            start.strokeSource = Paint(inherited: stroke == .black ? nil : stroke.operators("RG"))

            run(
                bytes: bytes, container: .form(number), resources: resolved,
                state: start, depth: depth + 1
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
