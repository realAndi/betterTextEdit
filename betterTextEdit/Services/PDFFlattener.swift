import CoreGraphics
import Foundation

/// Turns what is drawn *beside* a page into what is drawn *on* it.
///
/// Everything this engine writes over a document — a highlight, a note, a
/// signature, a filled-in field — is an annotation: an object hung off the
/// page, carrying a form that says what it looks like, which a reader paints
/// after the page and which the page itself knows nothing about. That is what
/// makes them editable, and it is also what makes them optional. Printing,
/// re-exporting, extracting, uploading to something that reads only page
/// content — every one of those is entitled to drop an annotation, and a
/// filled-in form that arrives at the other end blank is worse than one that
/// was never filled in, because nobody checks.
///
/// Flattening spends the editability to buy the permanence. The appearance
/// each annotation was already being drawn through is invoked from the page's
/// own content instead, and the annotation is taken off the page — so what is
/// on the paper is unchanged and there is nothing left for anything to drop.
///
/// Only what was painted comes off. An annotation that put nothing on the
/// paper — one with no appearance, a degenerate one, one the file says to
/// hide — is left exactly where it was, because taking it off without drawing
/// it is not flattening, it is deleting. The same goes, whatever they carry,
/// for the kinds that are not marks at all: a link, an attachment, a sound, a
/// movie, a 3D model. Painting their icons and dropping them would keep the
/// pushpin and lose the spreadsheet pinned under it. Acrobat's own flatten
/// keeps every one of them, and so does this — see `preserved`.
///
/// The hard part is one matrix, and it is the one every implementer gets wrong
/// once: see `placement(bbox:matrix:in:)`.
enum PDFFlattener {
    /// What a flatten is being asked to take.
    ///
    /// Two, because they are two different decisions. Annotations are somebody
    /// else's marks and flattening them settles a review; fields are the
    /// document's own machinery and flattening those ends the form. A document
    /// can want either without the other — and asking for both is one revision
    /// rather than two, so an undo takes back the whole flatten.
    struct Targets: OptionSet, Sendable {
        let rawValue: Int

        init(rawValue: Int) { self.rawValue = rawValue }

        static let annotations = Targets(rawValue: 1 << 0)
        static let fields = Targets(rawValue: 1 << 1)
    }

    // MARK: - What there is to flatten

    /// Whether the document carries anything of the kinds named that a flatten
    /// would actually change.
    ///
    /// A form counts by its `/Fields` as well as by its widgets: a document
    /// whose fields are all off-page still offers the form to every reader that
    /// opens it, and ending that is the whole of what flattening it means. A
    /// mark counts only if it paints — a page of links, or of marks with no
    /// appearance, is one a flatten would leave exactly as it found it, and
    /// a menu item offered for that is one that does nothing when chosen.
    static func has(_ targets: Targets, in file: PDFFile) -> Bool {
        if targets.contains(.fields), PDFFormReader.hasForm(file) { return true }
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            for entry in PDFAnnotationWriter.annotations(ofPage: page, in: file) {
                guard let dictionary = file.resolve(entry).dictionaryValue, !dictionary.isEmpty,
                      isCandidate(dictionary, for: targets), painting(of: dictionary, in: file) != nil
                else { continue }
                return true
            }
        }
        return false
    }

    // MARK: - Flattening

    /// Draws the annotations named into the pages they stand on, takes them
    /// off, and hands back the whole file.
    ///
    /// One revision however many pages it covers, so a flatten is one step to
    /// undo. No page is added or removed by any of it.
    static func flatten(_ targets: Targets, in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        try write(targets, in: file, into: &writer)
        return try writer.build()
    }

    /// The same without building the file, for a caller batching it with other
    /// changes.
    static func write(
        _ targets: Targets, in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) throws {
        guard !targets.isEmpty else { return }
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            try flatten(targets, onPage: page, in: file, into: &writer)
        }
        if targets.contains(.fields) { clearForm(in: file, into: &writer) }
    }

    /// One appearance, ready to be named and drawn by the page.
    private struct Drawing {
        /// The form XObject, as the reference the page's resources will name.
        /// The annotation's own appearance rather than a copy of it: two
        /// annotations sharing one appearance are entitled to go on sharing it,
        /// and the bytes of a signature are not worth writing twice.
        var form: PDFValue
        var placement: CGAffineTransform
        /// The annotation's `/CA`, where it asks for less than full opacity —
        /// which a highlight does, and which is the difference between a
        /// highlighter and a coat of paint.
        var opacity: CGFloat?
    }

    private static func flatten(
        _ targets: Targets,
        onPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        let entries = PDFAnnotationWriter.annotations(ofPage: page, in: file)
        guard !entries.isEmpty else { return }

        var kept: [PDFValue] = []
        var drawings: [Drawing] = []
        var removed = Set<Int>()

        for entry in entries {
            let dictionary = file.resolve(entry).dictionaryValue ?? [:]
            // Nothing asked for, nothing painted: the annotation stays as it
            // was. An annotation with no usable appearance — none at all, a
            // degenerate one, one the file says to hide — put nothing on the
            // paper, so there is nothing for the page to take over from it,
            // and taking it off anyway would be a deletion nobody asked for.
            guard !dictionary.isEmpty, isCandidate(dictionary, for: targets),
                  let drawing = drawing(of: dictionary, in: file, into: &writer)
            else {
                // A field is the exception. The form it belonged to is on its
                // way out, and a box left behind by one is a control that
                // controls nothing.
                if targets.contains(.fields), isWidget(dictionary) { continue }
                kept.append(entry)
                continue
            }
            drawings.append(drawing)
            if let number = entry.referenceValue?.number { removed.insert(number) }
        }
        // A pop-up is the window of the annotation it names, and goes where
        // that annotation goes: off with a parent that was painted into the
        // page, and left with one that stayed.
        kept = kept.filter { entry in
            guard let dictionary = file.resolve(entry).dictionaryValue,
                  dictionary["Subtype"]?.nameValue == "Popup",
                  let parent = dictionary["Parent"]?.referenceValue?.number
            else { return true }
            return !removed.contains(parent)
        }
        guard kept.count != entries.count else { return }

        if !drawings.isEmpty {
            let forms = try PDFPageResources.add(
                drawings.map(\.form), to: "XObject", ofPage: page, in: file, into: &writer
            )
            let states = try opacityNames(for: drawings, onPage: page, in: file, into: &writer)
            try PDFContentAppender.append(
                operators(drawings, forms: forms, states: states),
                toPage: page, in: file, into: &writer
            )
        }
        rewrite(kept, ofPage: page, in: file, into: &writer)
    }

    /// The graphics states the fading appearances are drawn under, by their
    /// place in the list — and nothing at all for one drawn as it is.
    private static func opacityNames(
        for drawings: [Drawing],
        onPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws -> [Int: String] {
        let fading = drawings.indices.filter { drawings[$0].opacity != nil }
        // `/ca` is what a fill obeys and `/CA` what a stroke does. An
        // annotation states the one number for both, so both are written.
        let names = try PDFPageResources.add(
            fading.map { index in
                let opacity = Double(drawings[index].opacity ?? 1)
                return .dictionary([
                    "Type": .name("ExtGState"),
                    "CA": .real(opacity),
                    "ca": .real(opacity),
                ])
            },
            to: "ExtGState", ofPage: page, in: file, into: &writer
        )
        return Dictionary(uniqueKeysWithValues: zip(fading, names))
    }

    /// The operators that draw the appearances, in the order the page stated
    /// the annotations they came from — which is the order a reader paints
    /// them, and so the order they overlap in.
    private static func operators(
        _ drawings: [Drawing], forms: [String], states: [Int: String]
    ) -> Data {
        var body = ""
        for (index, placed) in zip(drawings, forms).enumerated() {
            let (drawing, form) = placed
            let matrix = drawing.placement
            body += "q\n"
            if let state = states[index] { body += "\(PDFObjectWriter.escaped(name: state)) gs\n" }
            body += "\(number(matrix.a)) \(number(matrix.b)) \(number(matrix.c)) "
                + "\(number(matrix.d)) \(number(matrix.tx)) \(number(matrix.ty)) cm\n"
            body += "\(PDFObjectWriter.escaped(name: form)) Do\nQ\n"
        }
        return Data(body.utf8)
    }

    /// What one annotation contributes to the page, or nothing where it has
    /// nothing to contribute.
    private static func drawing(
        of annotation: [String: PDFValue], in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) -> Drawing? {
        guard let (appearance, stream, placement) = painting(of: annotation, in: file) else { return nil }

        let opacity = file.resolve(annotation["CA"] ?? .null).doubleValue.map { CGFloat($0) }
        return Drawing(
            // A form written into the annotation rather than named from it is
            // against the spec and out there anyway. It cannot be referred to
            // as it stands, so it is given an object of its own to be referred
            // to by.
            form: appearance.referenceValue == nil ? writer.add(.stream(stream)) : appearance,
            placement: placement,
            opacity: opacity.flatMap { $0 < 1 ? max($0, 0) : nil }
        )
    }

    /// The appearance an annotation puts on the paper, and where: nil for one
    /// that puts nothing there, which is the one that stays on the page.
    ///
    /// Bit 2 of `/F` is Hidden and bit 6 NoView: the first is shown by nobody,
    /// the second by nothing on screen. Drawing either into the page would put
    /// it in front of every reader of the document, which is the opposite of
    /// what the file asked for.
    private static func painting(
        of annotation: [String: PDFValue], in file: PDFFile
    ) -> (appearance: PDFValue, stream: PDFStream, placement: CGAffineTransform)? {
        let flags = file.resolve(annotation["F"] ?? .null).intValue ?? 0
        guard flags & 2 == 0, flags & 32 == 0 else { return nil }

        guard let appearance = normalAppearance(of: annotation, in: file),
              let stream = file.resolve(appearance).streamValue,
              let placement = placement(
                  bbox: PDFFormReader.rect(stream.dictionary["BBox"], in: file),
                  matrix: matrix(stream.dictionary["Matrix"], in: file),
                  in: PDFFormReader.rect(annotation["Rect"], in: file)
              )
        else { return nil }
        return (appearance, stream, placement)
    }

    /// The form a reader draws in place of an annotation.
    ///
    /// `/AP /N` is either the form itself or a dictionary of them, one per
    /// state, and then `/AS` says which state the annotation is in — a
    /// checkbox's `/Off` and `/Yes` are two different drawings of one
    /// annotation. `/AS` is required in that case and is left out by real
    /// files anyway; a dictionary holding exactly one form has only one answer,
    /// and anything else is a guess this declines to make.
    private static func normalAppearance(
        of annotation: [String: PDFValue], in file: PDFFile
    ) -> PDFValue? {
        let normal = file.resolve(annotation["AP"] ?? .null).dictionaryValue?["N"] ?? .null
        guard !normal.isNull else { return nil }

        let resolved = file.resolve(normal)
        if resolved.streamValue != nil { return normal }
        guard let states = resolved.dictionaryValue, !states.isEmpty else { return nil }
        if let name = file.resolve(annotation["AS"] ?? .null).nameValue { return states[name] }
        return states.count == 1 ? states.values.first : nil
    }

    // MARK: - Where an appearance goes

    /// The matrix that puts an appearance form inside the rectangle its
    /// annotation stands in.
    ///
    /// This is the algorithm every implementer gets wrong once. A form's
    /// `/Matrix` is applied to everything drawn through it, `/BBox` clips it,
    /// and the box that has to be fitted to `/Rect` is neither of them: it is
    /// the smallest box containing the *transformed* `/BBox`. Map the
    /// untransformed box instead — the obvious reading, and the wrong one — and
    /// a stamp carrying a rotation lands off its own rectangle by however far
    /// the rotation swung its corners, which is a mark that has moved on a page
    /// nobody thinks they edited.
    ///
    /// Scale and translation only. The rotation is already in the form's own
    /// matrix and a reader applies that itself; putting it here as well would
    /// turn the stamp twice.
    ///
    /// Nil for a transformed box with no area — a `/BBox` of nothing, a matrix
    /// that collapses it — and for a rectangle with none, since both come down
    /// to drawing the form at a scale of zero.
    static func placement(
        bbox: CGRect, matrix: CGAffineTransform, in rect: CGRect
    ) -> CGAffineTransform? {
        let box = bounds(of: bbox, under: matrix)
        guard box.width > 0, box.height > 0, rect.width > 0, rect.height > 0 else { return nil }
        let horizontal = rect.width / box.width
        let vertical = rect.height / box.height
        return CGAffineTransform(
            a: horizontal, b: 0, c: 0, d: vertical,
            tx: rect.minX - box.minX * horizontal,
            ty: rect.minY - box.minY * vertical
        )
    }

    /// The smallest box holding a rectangle once a matrix has been applied to
    /// it. A turned rectangle is not a rectangle, so all four corners are
    /// carried across rather than the two that would do for a scale.
    private static func bounds(of box: CGRect, under matrix: CGAffineTransform) -> CGRect {
        let corners = [
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY),
        ].map { $0.applying(matrix) }

        var out = CGRect(origin: corners[0], size: .zero)
        for corner in corners.dropFirst() { out = out.union(CGRect(origin: corner, size: .zero)) }
        return out
    }

    private static func matrix(_ value: PDFValue?, in file: PDFFile) -> CGAffineTransform {
        let numbers = file.resolve(value ?? .null).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        guard numbers.count >= 6 else { return .identity }
        return CGAffineTransform(
            a: numbers[0], b: numbers[1], c: numbers[2],
            d: numbers[3], tx: numbers[4], ty: numbers[5]
        )
    }

    // MARK: - Taking them off

    /// Rewrites a page's `/Annots` as what is left of it.
    ///
    /// The three shapes the writer everywhere else has to know about: the page
    /// may name an array that is an object of its own, hold one directly, or
    /// state none. Rewriting the page in the first case would leave the array
    /// exactly as it was, and the annotations that were just drawn into the
    /// page would still be hanging off it — every one of them then on the paper
    /// twice, which is what a badly flattened highlight looks like.
    ///
    /// Read through the update in progress, since the page has already been
    /// written to in this same revision: its resources name the appearances now,
    /// and its contents draw them.
    private static func rewrite(
        _ kept: [PDFValue],
        ofPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) {
        guard let number = page.referenceValue?.number,
              var dictionary = (writer.updates[number] ?? file.object(number)).dictionaryValue,
              !dictionary.isEmpty
        else { return }

        if case let .reference(existing, _) = dictionary["Annots"] ?? .null,
           (writer.updates[existing] ?? file.object(existing)).arrayValue != nil {
            writer.set(existing, to: .array(kept))
            return
        }
        // A page with nothing left to name states nothing rather than an empty
        // array, which is what a page that never had an annotation looks like.
        if kept.isEmpty {
            dictionary.removeValue(forKey: "Annots")
        } else {
            dictionary["Annots"] = .array(kept)
        }
        writer.set(number, to: .dictionary(dictionary))
    }

    /// Empties the document's form.
    ///
    /// The widgets have already gone from the pages, and a reader that finds
    /// `/Fields` still naming them goes on offering the form: a highlighted
    /// field list, a tab order, a submit button, and — where the fields it
    /// names are no longer on any page — a form nobody can fill in. Emptying
    /// the list is what says the form is over.
    ///
    /// `/XFA` goes with it. It is a second, complete description of the same
    /// form in XML, and a reader that honours one rebuilds every field from it
    /// however empty `/Fields` is — the flatten undone on screen, in the one
    /// reader most likely to be opening a form.
    private static func clearForm(in file: PDFFile, into writer: inout PDFIncrementalWriter) {
        let stated = file.catalog["AcroForm"] ?? .null
        guard var form = file.resolve(stated).dictionaryValue, !form.isEmpty else { return }
        guard !file.resolve(form["Fields"] ?? .null).asArray.isEmpty || form["XFA"] != nil
        else { return }

        form["Fields"] = .array([])
        form.removeValue(forKey: "XFA")

        // The form is very nearly always an object of its own, and replacing it
        // where it is keeps every other reference to it — a field's `/Parent`
        // chain ends at the catalog, not here — spelled as the file spelled it.
        if let number = stated.referenceValue?.number {
            writer.set(number, to: .dictionary(form))
            return
        }
        var catalog = file.catalog
        catalog["AcroForm"] = .dictionary(form)
        if let number = file.trailer["Root"]?.referenceValue?.number {
            writer.set(number, to: .dictionary(catalog))
        } else {
            writer.set(trailer: "Root", to: writer.add(.dictionary(catalog)))
        }
    }

    // MARK: - Pieces

    /// The kinds a flatten leaves on the page whatever they carry.
    ///
    /// None of these is a mark. A link is a region that answers a click, and
    /// painting the appearance it very rarely has would keep the box and lose
    /// the click. The rest carry something the page cannot hold — an embedded
    /// file, a sound, a movie, a 3D model, a rich-media player — and their
    /// icons painted into the page would be icons of nothing, the thing they
    /// opened gone from the file. A pop-up is another annotation's window, and
    /// follows that annotation rather than being flattened on its own.
    static let preserved: Set<String> = [
        "Link", "FileAttachment", "Sound", "Movie", "Screen", "3D", "RichMedia", "Popup",
    ]

    /// Whether an annotation is one the targets ask to flatten at all.
    private static func isCandidate(_ annotation: [String: PDFValue], for targets: Targets) -> Bool {
        if isWidget(annotation) { return targets.contains(.fields) }
        guard targets.contains(.annotations) else { return false }
        return !preserved.contains(annotation["Subtype"]?.nameValue ?? "")
    }

    /// Whether an annotation is a form field's rather than somebody's mark.
    private static func isWidget(_ annotation: [String: PDFValue]) -> Bool {
        annotation["Subtype"]?.nameValue == "Widget"
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }
}
