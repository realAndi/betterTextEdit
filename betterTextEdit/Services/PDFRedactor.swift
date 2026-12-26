import CoreGraphics
import Foundation
import ImageIO

/// Redaction: taking what's under a mark out of the file, and only then drawing
/// the black box.
///
/// The famous way to get this wrong is to draw the box and leave the words
/// underneath, where a copy and paste finds them. So nothing here hides
/// anything. Within the marked areas:
///
/// - Text is taken out a character at a time, with the gap it leaves held open
///   so nothing else on the line moves — including the invisible text a scan
///   carries so it can be searched.
/// - Pictures have those pixels painted over, in the picture. One that can't be
///   decoded is taken out whole.
/// - Lines and shapes are cut away where they cross the mark, since a chart, or
///   text turned into outlines, says as much as words do.
/// - Comments, links and form fields that touch it go entirely.
///
/// The page's other copies of itself go as well: thumbnails, the text kept for
/// screen readers, and the private data drawing programs leave behind.
///
/// Then the whole file is written afresh. An edit saved the usual way keeps
/// every earlier version inside the file, which for this one edit would undo
/// the point of it.
enum PDFRedactor {
    enum RedactionError: LocalizedError {
        case nothingMarked
        case stillThere(page: Int)

        var errorDescription: String? {
            switch self {
            case .nothingMarked: "Nothing is marked for redaction."
            case let .stillThere(page): "Something on page \(page + 1) couldn’t be removed, so nothing was changed."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .nothingMarked: nil
            case .stillThere: "Export that page as an image and use that instead."
            }
        }
    }

    /// Redacts areas, given by page index in each page's own coordinates.
    static func redact(_ areas: [Int: [CGRect]], in file: PDFFile, color: PDFColor = .black) throws -> Data {
        let areas = areas.mapValues { $0.map(\.standardized).filter { $0.width > 0 && $0.height > 0 } }.filter { !$0.value.isEmpty }
        guard !areas.isEmpty else { throw RedactionError.nothingMarked }

        var writer = PDFIncrementalWriter(file: file)
        var replaced = Set<Int>()
        for index in areas.keys.sorted() {
            guard let page = file.pageReference(at: index), let number = page.referenceValue?.number else { continue }
            var redactor = PageRedactor(file: file, areas: areas[index] ?? [])
            writer.set(number, to: .dictionary(redactor.page(page, color: color, into: &writer)))
            replaced.formUnion(redactor.replaced)
        }
        forget(replaced, in: file, into: &writer)
        // The structure tree repeats a document's text for screen readers, and
        // says which words were where. There is no taking part of it out safely.
        writer.updateCatalog { catalog in
            catalog.removeValue(forKey: "StructTreeRoot")
            catalog.removeValue(forKey: "MarkInfo")
        }

        let result = try PDFDocumentRewriter.rewrite(PDFFile(revision: writer.build(), of: file))
        try check(PDFFile(revision: result, of: file), against: areas)
        return result
    }

    /// Lets go of the originals of pictures and forms that were replaced.
    ///
    /// A page names what it draws in its resources, and very often every page
    /// of a document shares one list of them — so the original of a picture
    /// redacted on page three can still be named by pages one, two and four,
    /// none of which draw it, and by the tree the pages hang from. Named is
    /// enough to stay in the file. A page that really does draw it keeps it:
    /// it's on show there, and wasn't what was marked.
    private static func forget(_ replaced: Set<Int>, in file: PDFFile, into writer: inout PDFIncrementalWriter) {
        guard !replaced.isEmpty else { return }
        for page in file.pageReferences {
            guard let number = page.referenceValue?.number, var dictionary = writer.current(page).dictionaryValue else { continue }
            var resources = writer.current(dictionary["Resources"] ?? file.inheritedAsWritten("Resources", forPage: page) ?? .null)
                .dictionaryValue ?? [:]
            var objects = writer.current(resources["XObject"] ?? .null).dictionaryValue ?? [:]
            let suspect = objects.filter { $0.value.referenceValue.map { replaced.contains($0.number) } ?? false }
            if !suspect.isEmpty {
                let content = writer.current(dictionary["Contents"] ?? .null).asArray.reduce(into: Data()) { all, piece in
                    guard let stream = writer.current(piece).streamValue, let body = file.decode(stream) else { return }
                    all.append(body)
                    all.append(0x0A)
                }
                let drawn = Set(PDFContentStream.parse([UInt8](content)).filter { $0.name == "Do" }.compactMap { $0.operands.last?.nameValue })
                for name in suspect.keys where !drawn.contains(name) { objects.removeValue(forKey: name) }
                resources["XObject"] = .dictionary(objects)
            }
            // Every page says its own from here, so the tree needn't.
            dictionary["Resources"] = .dictionary(resources)
            writer.set(number, to: .dictionary(dictionary))

            var node = dictionary["Parent"]
            for _ in 0 ..< 64 {
                guard let number = node?.referenceValue?.number, var branch = writer.current(node ?? .null).dictionaryValue else { break }
                node = branch["Parent"]
                if branch.removeValue(forKey: "Resources") != nil { writer.set(number, to: .dictionary(branch)) }
            }
        }
    }

    /// Reads the finished file the way anyone looking for the words would, and
    /// refuses to hand it over if any are still there.
    private static func check(_ file: PDFFile, against areas: [Int: [CGRect]]) throws {
        for (index, areas) in areas {
            guard let page = file.pageReference(at: index) else { continue }
            for run in PDFTextReader.read(page: page, in: file).runs {
                for (glyph, origin) in zip(run.glyphs, run.glyphOrigins) where !glyph.text.allSatisfy(\.isWhitespace) {
                    let box = GlyphBox.box(of: glyph, at: origin, in: run)
                    if areas.contains(where: { GlyphBox.isCovered(box, by: $0) }) { throw RedactionError.stillThere(page: index) }
                }
            }
        }
    }
}

// MARK: - Which characters a mark covers

private enum GlyphBox {
    /// The part of a character's cell that holds its ink, near enough. Its full
    /// height reaches into the lines above and below, and a mark drawn around
    /// one line would take a sliver of each of its neighbours with it.
    static func box(width: CGFloat, font: PDFFontInfo, in render: CGAffineTransform) -> CGRect {
        let bottom = font.descent * 0.35, top = max(font.ascent * 0.72, 0.4)
        return CGRect(x: 0, y: bottom, width: max(width / 1000, 0.02), height: top - bottom).applying(render)
    }

    static func box(of glyph: PDFFontInfo.Glyph, at origin: CGPoint, in run: PDFTextRun) -> CGRect {
        var render = run.transform
        render.tx = origin.x
        render.ty = origin.y
        return box(width: glyph.width, font: run.font, in: render)
    }

    /// Covered at all counts, past the hair's breadth by which neighbouring
    /// characters always touch.
    static func isCovered(_ box: CGRect, by area: CGRect) -> Bool {
        let shared = box.intersection(area)
        guard !shared.isNull else { return false }
        return shared.width > min(0.6, box.width * 0.2) && shared.height > min(0.6, box.height * 0.2)
    }
}

// MARK: - One page

private struct PageRedactor {
    let file: PDFFile
    /// In the page's coordinates.
    let areas: [CGRect]

    /// Pictures and forms this page now draws a redacted copy of.
    private(set) var replaced: Set<Int> = []
    private var openForms: Set<Int> = []

    init(file: PDFFile, areas: [CGRect]) {
        self.file = file
        self.areas = areas
    }

    mutating func page(_ page: PDFValue, color: PDFColor, into writer: inout PDFIncrementalWriter) -> [String: PDFValue] {
        var dictionary = file.resolve(page).dictionaryValue ?? [:]
        for key in ["Thumb", "PieceInfo", "Metadata", "StructParents"] { dictionary.removeValue(forKey: key) }

        var resources = file.inherited("Resources", forPage: page).dictionaryValue ?? [:]
        var content = Data("q\n".utf8)
        content.append(redacted(
            [UInt8](file.contentBytes(forPage: page) ?? Data()), resources: &resources, ctm: .identity, depth: 0, into: &writer
        ))
        content.append(Data("Q\nq \(Self.number(color.red)) \(Self.number(color.green)) \(Self.number(color.blue)) rg\n".utf8))
        for area in areas {
            content.append(Data("\(Self.numbers([area.minX, area.minY, area.width, area.height])) re f\n".utf8))
        }
        content.append(Data("Q\n".utf8))

        dictionary["Contents"] = writer.add(.stream(PDFObjectWriter.stream(content)))
        dictionary["Resources"] = .dictionary(resources)
        redactAnnotations(on: &dictionary, into: &writer)
        return dictionary
    }

    // MARK: Annotations

    private func redactAnnotations(on page: inout [String: PDFValue], into writer: inout PDFIncrementalWriter) {
        let entries = file.resolve(page["Annots"]).asArray
        guard !entries.isEmpty else { return }

        var dropped = Set<Int>()
        func isTouched(_ entry: PDFValue) -> Bool {
            let rect = PDFFormReader.rect(file.resolve(entry).dictionaryValue?["Rect"], in: file)
            return areas.contains { $0.intersects(rect.insetBy(dx: min(0.5, rect.width / 4), dy: min(0.5, rect.height / 4))) }
        }
        for entry in entries where isTouched(entry) {
            if let number = entry.referenceValue?.number { dropped.insert(number) }
        }
        let kept = entries.filter { entry in
            guard !isTouched(entry) else { return false }
            // The pop-up of a comment that's gone, or a reply to one, would
            // still say what it said.
            let annotation = file.resolve(entry).dictionaryValue ?? [:]
            return !["Parent", "IRT"].contains { annotation[$0]?.referenceValue.map { dropped.contains($0.number) } ?? false }
        }
        guard kept.count < entries.count else { return }
        page["Annots"] = kept.isEmpty ? nil : .array(kept)

        // A field with its box gone has nothing left to show its value, and
        // still has the value.
        guard var form = file.resolve(file.catalog["AcroForm"]).dictionaryValue else { return }
        let gone = PDFFormReader.read(file).filter { field in
            field.widgets.contains { $0.number.map { dropped.contains($0) } ?? false }
        }
        guard !gone.isEmpty else { return }
        let goneNames = Set(gone.map(\.name))
        let fields = file.resolve(form["Fields"]).asArray
        form["Fields"] = .array(fields.compactMap { pruned($0, prefix: "", dropping: goneNames, into: &writer) })
        writer.updateCatalog(entry: "AcroForm", to: form)
    }

    /// A branch of the form without the fields named, or `nil` if that's all
    /// of it.
    private func pruned(
        _ node: PDFValue, prefix: String, dropping names: Set<String>, into writer: inout PDFIncrementalWriter, depth: Int = 0
    ) -> PDFValue? {
        guard depth < 32, var field = file.resolve(node).dictionaryValue else { return node }
        let partial = file.resolve(field["T"]).stringBytes.map(PDFMetadata.string(from:)) ?? ""
        let name = partial.isEmpty ? prefix : (prefix.isEmpty ? partial : "\(prefix).\(partial)")
        if names.contains(name) { return nil }
        let kids = file.resolve(field["Kids"]).asArray
        guard !kids.isEmpty else { return node }
        let left = kids.compactMap { pruned($0, prefix: name, dropping: names, into: &writer, depth: depth + 1) }
        guard left.count < kids.count else { return node }
        guard !left.isEmpty else { return nil }
        field["Kids"] = .array(left)
        guard let number = node.referenceValue?.number else { return .dictionary(field) }
        writer.set(number, to: .dictionary(field))
        return node
    }

    // MARK: Content

    private struct State {
        var ctm: CGAffineTransform
        var font: PDFFontInfo?
        var fontSize: CGFloat = 0
        var characterSpacing: CGFloat = 0
        var wordSpacing: CGFloat = 0
        var horizontalScale: CGFloat = 1
        var leading: CGFloat = 0
        var rise: CGFloat = 0
        var lineWidth: CGFloat = 1
        var cap = CGLineCap.butt
        var join = CGLineJoin.miter
    }

    /// Copies a content stream, operator by operator, leaving out what the
    /// marks cover. An operator with nothing covered goes across byte for byte.
    private mutating func redacted(
        _ bytes: [UInt8], resources: inout [String: PDFValue], ctm: CGAffineTransform, depth: Int,
        into writer: inout PDFIncrementalWriter
    ) -> Data {
        var fonts: [String: PDFFontInfo] = [:]
        for (name, value) in file.resolve(resources["Font"]).dictionaryValue ?? [:] {
            fonts[name] = PDFFontLoader.load(value, named: name, from: file)
        }

        var out = Data()
        var state = State(ctm: ctm)
        var stack: [State] = []
        var textMatrix = CGAffineTransform.identity, lineMatrix = CGAffineTransform.identity
        var path = CGMutablePath()
        /// The bytes that built the path, to be copied if none of it is covered.
        var pathBytes = Data()
        var isClipping: String?

        func keep(_ operation: PDFOperation) {
            out.append(contentsOf: bytes[operation.range])
            out.append(0x0A)
        }
        func emit(_ text: String) { out.append(Data((text + "\n").utf8)) }

        for operation in PDFContentStream.parse(bytes) {
            let numbers = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
            func matrix() -> CGAffineTransform {
                CGAffineTransform(a: numbers[0], b: numbers[1], c: numbers[2], d: numbers[3], tx: numbers[4], ty: numbers[5])
            }
            func newLine(_ x: CGFloat, _ y: CGFloat) {
                lineMatrix = CGAffineTransform(translationX: x, y: y).concatenating(lineMatrix)
                textMatrix = lineMatrix
            }

            switch operation.name {
            case "q": stack.append(state); keep(operation)
            case "Q":
                // One too many would end the state this page is wrapped in.
                guard let previous = stack.popLast() else { continue }
                state = previous
                keep(operation)
            case "cm":
                if numbers.count >= 6 { state.ctm = matrix().concatenating(state.ctm) }
                keep(operation)
            case "w": state.lineWidth = numbers.first ?? 1; keep(operation)
            case "J": state.cap = CGLineCap(rawValue: Int32(numbers.first ?? 0)) ?? .butt; keep(operation)
            case "j": state.join = CGLineJoin(rawValue: Int32(numbers.first ?? 0)) ?? .miter; keep(operation)

            // MARK: Text state
            case "BT":
                textMatrix = .identity
                lineMatrix = .identity
                keep(operation)
            case "Tf":
                state.font = fonts[operation.operands.first?.nameValue ?? ""]
                state.fontSize = numbers.last ?? state.fontSize
                keep(operation)
            case "gs":
                // Which can set a font and a line's width along with the rest.
                let settings = file.resolve(file.resolve(resources["ExtGState"]).dictionaryValue?[operation.operands.first?.nameValue ?? ""])
                    .dictionaryValue ?? [:]
                if let width = file.resolve(settings["LW"]).doubleValue { state.lineWidth = CGFloat(width) }
                let font = file.resolve(settings["Font"]).asArray
                if font.count == 2 {
                    state.font = PDFFontLoader.load(font[0], named: "", from: file)
                    state.fontSize = CGFloat(file.resolve(font[1]).doubleValue ?? 0)
                }
                keep(operation)
            case "Tc": state.characterSpacing = numbers.first ?? 0; keep(operation)
            case "Tw": state.wordSpacing = numbers.first ?? 0; keep(operation)
            case "Tz": state.horizontalScale = (numbers.first ?? 100) / 100; keep(operation)
            case "TL": state.leading = numbers.first ?? 0; keep(operation)
            case "Ts": state.rise = numbers.first ?? 0; keep(operation)
            case "Td":
                if numbers.count >= 2 { newLine(numbers[0], numbers[1]) }
                keep(operation)
            case "TD":
                if numbers.count >= 2 {
                    state.leading = -numbers[1]
                    newLine(numbers[0], numbers[1])
                }
                keep(operation)
            case "Tm":
                if numbers.count >= 6 {
                    lineMatrix = matrix()
                    textMatrix = lineMatrix
                }
                keep(operation)
            case "T*": newLine(0, -state.leading); keep(operation)

            // MARK: Showing text
            case "Tj", "TJ", "'", "\"":
                var move = ""
                if operation.name == "\"", numbers.count >= 2 {
                    state.wordSpacing = numbers[0]
                    state.characterSpacing = numbers[1]
                    move = "\(Self.number(numbers[0])) Tw \(Self.number(numbers[1])) Tc "
                }
                if operation.name == "'" || operation.name == "\"" {
                    newLine(0, -state.leading)
                    move += "T* "
                }
                let items = operation.operands.last?.arrayValue ?? operation.operands.last.map { [$0] } ?? []
                if let replacement = show(items, state: state, textMatrix: &textMatrix) {
                    emit(move + replacement)
                } else {
                    keep(operation)
                }

            // MARK: Paths
            case "m": if numbers.count >= 2 { path.move(to: CGPoint(x: numbers[0], y: numbers[1])) }
                pathBytes.append(contentsOf: bytes[operation.range]); pathBytes.append(0x0A)
            case "l": if numbers.count >= 2, !path.isEmpty { path.addLine(to: CGPoint(x: numbers[0], y: numbers[1])) }
                pathBytes.append(contentsOf: bytes[operation.range]); pathBytes.append(0x0A)
            case "c", "v", "y":
                if !path.isEmpty {
                    if operation.name == "c", numbers.count >= 6 {
                        path.addCurve(to: CGPoint(x: numbers[4], y: numbers[5]), control1: CGPoint(x: numbers[0], y: numbers[1]),
                                      control2: CGPoint(x: numbers[2], y: numbers[3]))
                    } else if operation.name == "v", numbers.count >= 4 {
                        path.addCurve(to: CGPoint(x: numbers[2], y: numbers[3]), control1: path.currentPoint,
                                      control2: CGPoint(x: numbers[0], y: numbers[1]))
                    } else if numbers.count >= 4 {
                        let end = CGPoint(x: numbers[2], y: numbers[3])
                        path.addCurve(to: end, control1: CGPoint(x: numbers[0], y: numbers[1]), control2: end)
                    }
                }
                pathBytes.append(contentsOf: bytes[operation.range]); pathBytes.append(0x0A)
            case "re":
                if numbers.count >= 4 { path.addRect(CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])) }
                pathBytes.append(contentsOf: bytes[operation.range]); pathBytes.append(0x0A)
            case "h":
                if !path.isEmpty { path.closeSubpath() }
                pathBytes.append(contentsOf: bytes[operation.range]); pathBytes.append(0x0A)
            case "W", "W*": isClipping = operation.name
            case "f", "F", "f*", "S", "s", "B", "B*", "b", "b*", "n":
                if ["s", "b", "b*"].contains(operation.name), !path.isEmpty { path.closeSubpath() }
                if let painted = painted(path, by: operation.name, state: state) {
                    emit(painted)
                    // Clipping shapes what's drawn next without drawing
                    // anything, and has to go on doing it.
                    if let isClipping { out.append(pathBytes); emit("\(isClipping) n") }
                } else {
                    out.append(pathBytes)
                    if let isClipping { emit(isClipping) }
                    keep(operation)
                }
                path = CGMutablePath()
                pathBytes.removeAll()
                isClipping = nil

            // MARK: Pictures and forms
            case PDFContentStream.inlineImage:
                // Small by nature, so it goes whole.
                if !covers(CGRect(x: 0, y: 0, width: 1, height: 1).applying(state.ctm)) { keep(operation) }
            case "Do":
                guard let name = operation.operands.last?.nameValue else { keep(operation); continue }
                switch object(named: name, in: &resources, ctm: state.ctm, depth: depth, into: &writer) {
                case .untouched: keep(operation)
                case .removed: break
                case let .replaced(new): emit("\(PDFObjectWriter.escaped(name: new)) Do")
                }

            // MARK: Marked content
            case "BDC", "DP":
                // Its properties can carry the text itself, for a reader to use
                // in place of what's drawn.
                guard let tag = operation.operands.first?.nameValue, let properties = operation.operands.last else { keep(operation); continue }
                if case let .name(name) = properties {
                    let named = file.resolve(file.resolve(resources["Properties"]).dictionaryValue?[name]).dictionaryValue ?? [:]
                    // A layer's name is what decides whether it's shown.
                    if named["Type"]?.nameValue == "OCG" || named["Type"]?.nameValue == "OCMD" { keep(operation); continue }
                }
                emit("\(PDFObjectWriter.escaped(name: tag)) \(operation.name == "BDC" ? "BMC" : "MP")")
            default:
                keep(operation)
            }
        }
        for _ in stack { emit("Q") }
        return out
    }

    // MARK: Text

    /// The operator to show a string with, less the characters that are
    /// covered; `nil` when none are.
    ///
    /// What's taken out leaves a gap of its own width, as the adjustments
    /// between letters that `TJ` is for, so everything after it stays put.
    private func show(_ items: [PDFValue], state: State, textMatrix: inout CGAffineTransform) -> String? {
        guard state.fontSize != 0 else { return nil }
        guard let font = state.font else {
            // Nothing says how wide this is or where it ends. If there's any
            // chance it runs under a mark, it goes.
            let start = CGPoint(x: textMatrix.tx, y: textMatrix.ty).applying(state.ctm)
            let isNear = areas.contains { $0.insetBy(dx: -abs(state.fontSize), dy: -abs(state.fontSize)).minY < start.y + abs(state.fontSize)
                && $0.maxY > start.y - abs(state.fontSize) }
            return isNear ? "[] TJ" : nil
        }

        var pieces: [String] = []
        var kept = Data()
        /// In thousandths of the type size, the way `TJ` counts, and backwards.
        var gap: CGFloat = 0
        var removed = false
        func flush() {
            if !kept.isEmpty { pieces.append(Self.literal(kept)) }
            kept.removeAll()
        }
        func space() {
            if abs(gap) > 0.001 { pieces.append(Self.number(gap)) }
            gap = 0
        }

        for item in items {
            if let adjustment = item.doubleValue, item.stringBytes == nil {
                flush()
                gap += CGFloat(adjustment)
                textMatrix = CGAffineTransform(
                    translationX: -CGFloat(adjustment) / 1000 * state.fontSize * state.horizontalScale, y: 0
                ).concatenating(textMatrix)
                continue
            }
            guard let bytes = item.stringBytes else { continue }
            for glyph in font.decode(bytes) {
                let render = CGAffineTransform(
                    a: state.fontSize * state.horizontalScale, b: 0, c: 0, d: state.fontSize, tx: 0, ty: state.rise
                ).concatenating(textMatrix).concatenating(state.ctm)
                let box = GlyphBox.box(width: glyph.width, font: font, in: render)
                let spacing = state.characterSpacing + (glyph.isWordSpace ? state.wordSpacing : 0)
                let advance = (glyph.width / 1000 * state.fontSize + spacing) * state.horizontalScale
                textMatrix = CGAffineTransform(translationX: advance, y: 0).concatenating(textMatrix)

                if areas.contains(where: { GlyphBox.isCovered(box, by: $0) }) {
                    flush()
                    gap -= glyph.width + spacing / state.fontSize * 1000
                    removed = true
                } else {
                    space()
                    var code = Data()
                    for index in (0 ..< font.bytesPerCode).reversed() {
                        code.append(UInt8(truncatingIfNeeded: glyph.code >> (8 * UInt32(index))))
                    }
                    kept.append(code)
                }
            }
        }
        guard removed else { return nil }
        flush()
        space()
        return "[\(pieces.joined(separator: " "))] TJ"
    }

    // MARK: Paths

    /// The operators that paint what's left of a path; `nil` when none of it is
    /// covered.
    private func painted(_ path: CGPath, by painter: String, state: State) -> String? {
        guard painter != "n", !path.isEmpty else { return nil }
        let strokes = "SsBb".contains(painter.prefix(1)), fills = painter != "S" && painter != "s"
        let reach = strokes ? state.lineWidth / 2 + 0.1 : 0
        guard covers(path.boundingBoxOfPath.insetBy(dx: -reach, dy: -reach).applying(state.ctm)) else { return nil }
        // Squashed flat, it draws nothing worth cutting up.
        guard abs(state.ctm.a * state.ctm.d - state.ctm.b * state.ctm.c) > 1e-9 else { return "" }

        let marks = CGMutablePath()
        let inverse = state.ctm.inverted()
        for area in areas { marks.addPath(CGPath(rect: area, transform: nil), transform: inverse) }

        var result: [String] = []
        if fills {
            let rule: CGPathFillRule = painter.hasSuffix("*") ? .evenOdd : .winding
            let left = path.subtracting(marks, using: rule)
            // The result of cutting is made of simple outlines, which either
            // rule fills the same.
            if !left.isEmpty { result.append(Self.operators(for: left) + " f*") }
        }
        if strokes {
            let wide = marks.copy(strokingWithWidth: max(state.lineWidth, 0.01), lineCap: .butt, lineJoin: .miter, miterLimit: 10)
            let left = path.lineSubtracting(marks.union(wide))
            if !left.isEmpty { result.append(Self.operators(for: left) + " S") }
        }
        return result.joined(separator: "\n")
    }

    private static func operators(for path: CGPath) -> String {
        var parts: [String] = []
        var current = CGPoint.zero
        path.applyWithBlock { element in
            let points = element.pointee.points
            func text(_ count: Int) -> String { (0 ..< count).map { numbers([points[$0].x, points[$0].y]) }.joined(separator: " ") }
            switch element.pointee.type {
            case .moveToPoint: parts.append("\(text(1)) m"); current = points[0]
            case .addLineToPoint: parts.append("\(text(1)) l"); current = points[0]
            case .addCurveToPoint: parts.append("\(text(3)) c"); current = points[2]
            case .addQuadCurveToPoint:
                // PDF has only cubics; every quadratic is one.
                let control = points[0], end = points[1]
                parts.append(numbers([
                    current.x + (control.x - current.x) * 2 / 3, current.y + (control.y - current.y) * 2 / 3,
                    end.x + (control.x - end.x) * 2 / 3, end.y + (control.y - end.y) * 2 / 3, end.x, end.y,
                ]) + " c")
                current = end
            case .closeSubpath: parts.append("h")
            @unknown default: break
            }
        }
        return parts.joined(separator: " ")
    }

    // MARK: Pictures and forms

    private enum Outcome { case untouched, removed, replaced(String) }

    private mutating func object(
        named name: String, in resources: inout [String: PDFValue], ctm: CGAffineTransform, depth: Int,
        into writer: inout PDFIncrementalWriter
    ) -> Outcome {
        var objects = file.resolve(resources["XObject"]).dictionaryValue ?? [:]
        guard let entry = objects[name], let stream = file.resolve(entry).streamValue else { return .untouched }

        let original = entry.referenceValue?.number
        let replacement: PDFValue
        if stream.dictionary["Subtype"]?.nameValue == "Form" {
            let values = file.resolve(stream.dictionary["Matrix"]).asArray.compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            var inner = ctm
            if values.count >= 6 {
                inner = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
                    .concatenating(ctm)
            }
            guard covers(PDFFormReader.rect(stream.dictionary["BBox"], in: file).applying(inner)) else { return .untouched }
            let number = entry.referenceValue?.number ?? -1
            // A form that can't be read, or that draws itself, can't be
            // redacted, so it can't stay.
            guard depth < 12, openForms.insert(number).inserted, let body = file.decode(stream) else {
                if let original { replaced.insert(original) }
                return .removed
            }
            defer { openForms.remove(number) }

            // A copy, since other pages may draw the same one.
            var dictionary = stream.dictionary
            for key in ["PieceInfo", "Metadata", "StructParent", "StructParents", "Filter", "DecodeParms", "Length"] {
                dictionary.removeValue(forKey: key)
            }
            var own = file.resolve(dictionary["Resources"]).dictionaryValue ?? resources
            let content = redacted([UInt8](body), resources: &own, ctm: inner, depth: depth + 1, into: &writer)
            // Anything it no longer draws, it no longer names.
            if var inside = file.resolve(own["XObject"]).dictionaryValue {
                let drawn = Set(PDFContentStream.parse([UInt8](content)).filter { $0.name == "Do" }.compactMap { $0.operands.last?.nameValue })
                inside = inside.filter { drawn.contains($0.key) }
                own["XObject"] = .dictionary(inside)
            }
            dictionary["Resources"] = .dictionary(own)
            replacement = .stream(PDFObjectWriter.stream(content, extra: dictionary))
        } else {
            let square = CGRect(x: 0, y: 0, width: 1, height: 1)
            guard covers(square.applying(ctm)) else { return .untouched }
            guard let image = PDFPicture(entry, in: file), let covered = image.redacting(areas, drawnBy: ctm, into: &writer)
            else {
                if let original { replaced.insert(original) }
                return .removed
            }
            replacement = covered
        }

        var fresh = "Redacted1"
        var suffix = 1
        while objects[fresh] != nil { suffix += 1; fresh = "Redacted\(suffix)" }
        objects[fresh] = writer.add(replacement)
        resources["XObject"] = .dictionary(objects)
        // The original is still named, by this page and maybe others. See
        // `PDFRedactor.forget`.
        if let original { replaced.insert(original) }
        return .replaced(fresh)
    }

    private func covers(_ box: CGRect) -> Bool {
        areas.contains { area in
            let shared = area.intersection(box)
            return !shared.isNull && (shared.width > 0.05 || shared.height > 0.05)
        }
    }

    // MARK: Spelling

    static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }
    static func numbers(_ values: [CGFloat]) -> String { values.map(number).joined(separator: " ") }

    private static func literal(_ bytes: Data) -> String {
        "<\(bytes.map { String(format: "%02X", $0) }.joined())>"
    }
}
