import CoreGraphics
import Foundation

/// The interactive form a document already carries, read as fields rather than
/// as annotations.
///
/// A PDF that was *designed* to be filled in says so: the catalog names an
/// `/AcroForm`, and under it a tree of named fields, each with one or more
/// widget annotations saying where on the page it is drawn. That is a different
/// thing from the flat forms `PDFMarkWriter` exists for — those have nowhere to
/// put an answer, and an answer has to be drawn on them. Here there is
/// somewhere, and writing anywhere else would produce a document that looks
/// filled in and reads back empty to every program that asks the form what its
/// fields say.
///
/// What makes reading one work is inheritance. `/FT`, `/Ff`, `/V`, `/DA`, `/Q`
/// and the rest flow down the field tree exactly as `/Resources` and
/// `/MediaBox` flow down the page tree, and a form built by a real tool uses
/// that constantly: one node states `/FT /Btn` and `/Ff` for a radio group and
/// the kids state nothing but their own rectangles. A reader that looks only at
/// the terminal dictionaries sees a document full of fields with no type.
///
/// Read out of the bytes on every ask rather than kept beside them, the same as
/// the comments and the document's properties: every commit replaces the file,
/// and a field held over from the one it replaced names objects this file may
/// no longer reach.
enum PDFFormReader {
    /// What a field asks for.
    ///
    /// The file spells only four types. Which of the four a `/Btn` or a `/Ch`
    /// really is comes out of `/Ff`, and the difference decides everything
    /// about how it is filled in — a checkbox is one widget with two states, a
    /// radio group is one field with a widget per choice, and confusing them is
    /// the classic way to write a form that shows two answers selected at once.
    enum Kind: String, Equatable, Sendable {
        case text
        case checkbox
        case radio
        case combo
        case list
        /// A button that runs an action rather than holding a value. Shown,
        /// never written to: there is nothing in it to write.
        case pushButton
        /// A place for a digital signature, which is a hash of the file's bytes
        /// under a certificate and not a thing this engine makes. Shown
        /// read-only.
        case signature

        /// Whether the value is typed or picked as text.
        var takesText: Bool { self == .text || self == .combo || self == .list }

        /// Whether the value is a state name — a box ticked, a choice in a
        /// group picked.
        var takesState: Bool { self == .checkbox || self == .radio }
    }

    /// One option of a choice field: what the file records, and what it shows.
    ///
    /// `/Opt` holds either plain strings, where the two are the same, or pairs,
    /// where the first is what a form submission carries and the second is what
    /// the reader draws. Showing the export value of a pair would put database
    /// codes in front of somebody filling in a form.
    struct Option: Identifiable, Equatable, Sendable {
        let export: String
        let display: String

        var id: String { export }
    }

    /// One widget annotation of a field: where on the page it is drawn.
    ///
    /// A field is not on a page — its widgets are, and there may be several. A
    /// radio group is one field with one widget per button; a text field
    /// repeated in the header of every page is one field with a widget on each.
    struct Widget: Identifiable, Equatable, Sendable {
        /// The object it is. A widget written straight into a page's `/Annots`
        /// rather than named from it has no number, and nothing can be written
        /// to it — there is no object to replace.
        let number: Int?
        /// The other half of what a reference to it names.
        let generation: Int
        let page: Int
        /// Where it sits in page coordinates.
        let rect: CGRect
        /// The states its `/AP /N` offers, `/Off` excluded — which is where a
        /// button's export values really live. `/Opt` on a radio group is a
        /// convenience some writers add; the appearance dictionary is the only
        /// place the answer is always spelled.
        let states: [String]
        /// Which of them is showing, as `/AS` says.
        let state: String?

        var id: String { number.map { "#\($0)" } ?? "\(page):\(Int(rect.minX)):\(Int(rect.minY))" }

        /// The state this widget turns on when it is picked.
        var onState: String? { states.first }

        var isOn: Bool {
            guard let state else { return false }
            return state != PDFFormReader.off
        }

        /// Whether the file can be written through this one.
        var isAddressable: Bool { number != nil }
    }

    /// One terminal field of the form, with everything inheritance had to say
    /// about it already resolved.
    struct Field: Identifiable, Equatable, Sendable {
        let number: Int
        let generation: Int
        /// The fully qualified name — every ancestor's `/T` joined by dots,
        /// which is what a form submission and every other tool call it.
        let name: String
        /// The name the field states for itself, which is what a person reading
        /// the form sees on it.
        let partialName: String
        /// `/TU`, the text a reader shows as a tooltip. Often the only human
        /// wording a field has: `/T` is frequently `topmostSubform[0].f1_04[0]`.
        let label: String
        let kind: Kind
        /// `/Ff`, resolved through the tree.
        let flags: Int
        /// `/V` as text: what was typed, or the state name a button is on.
        let value: String
        let options: [Option]
        /// `/DA`, the string that says what font, size and colour the value is
        /// drawn in. Resolved through the tree and then through the form's own
        /// default, which is where most files state it exactly once.
        let appearance: String
        /// `/Q`: 0 left, 1 centred, 2 right.
        let quadding: Int
        /// `/MaxLen`, where the field states one.
        let maxLength: Int?
        let widgets: [Widget]

        var id: String { "#\(number)" }

        var isReadOnly: Bool { flags & (1 << 0) != 0 }
        var isRequired: Bool { flags & (1 << 1) != 0 }
        /// `/Ff` bit 13.
        var isMultiline: Bool { kind == .text && flags & (1 << 12) != 0 }
        /// `/Ff` bit 14. The value is real text and is written like any other;
        /// what changes is that the appearance draws dots instead of it.
        var isPassword: Bool { kind == .text && flags & (1 << 13) != 0 }
        /// `/Ff` bit 25: the value is laid out one character per cell across
        /// `/MaxLen` cells.
        var isComb: Bool {
            kind == .text && flags & (1 << 24) != 0 && (maxLength ?? 0) > 0
        }
        /// `/Ff` bit 19: a combo box whose value may be typed rather than only
        /// picked.
        var isEditable: Bool { kind == .combo && flags & (1 << 18) != 0 }

        /// Whether anything here can be written into the file.
        ///
        /// A signature is a promise about bytes rather than a value; a push
        /// button holds nothing; a read-only field is one the author locked;
        /// and a field whose widgets are all written directly into their pages'
        /// arrays has no object to replace.
        var isFillable: Bool {
            guard kind != .signature, kind != .pushButton, !isReadOnly else { return false }
            guard widgets.contains(where: { $0.isAddressable }) else { return false }
            // A button whose widgets offer no state but `/Off` is one nothing
            // can turn on: there is no appearance for an on-state and so no
            // export value for a click to mean.
            guard kind.takesState else { return true }
            return widgets.contains { !$0.states.isEmpty }
        }

        /// The page the field is filled in on, which is the first page any of
        /// its widgets is drawn on.
        var page: Int { widgets.map(\.page).min() ?? 0 }

        /// What to call it on screen: the tooltip the author wrote, or the name
        /// the file gives it.
        var title: String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? (partialName.isEmpty ? name : partialName) : trimmed
        }

        /// The words a reader draws for an export value, which for a choice
        /// field is the display half of whichever option names it.
        func display(of export: String) -> String {
            guard kind.takesText else { return export }
            return options.first { $0.export == export }?.display ?? export
        }

        /// The value as a reader shows it.
        var shown: String { display(of: value) }
    }

    /// The state a button is in when it is in none of its own.
    static let off = "Off"

    // MARK: - Reading

    /// The form's dictionary, or an empty one for a document that carries no
    /// form at all.
    static func acroForm(in file: PDFFile) -> [String: PDFValue] {
        file.resolve(file.catalog["AcroForm"]).dictionaryValue ?? [:]
    }

    /// The form's default resources — `/DR` — which is where the fonts a `/DA`
    /// names are found. Kept as written, references included: the fonts belong
    /// to the document and an appearance that reuses one must name it rather
    /// than copy it.
    static func resources(in file: PDFFile) -> [String: PDFValue] {
        file.resolve(acroForm(in: file)["DR"]).dictionaryValue ?? [:]
    }

    /// Whether the document has an interactive form with anything in it.
    static func hasForm(_ file: PDFFile) -> Bool {
        !file.resolve(acroForm(in: file)["Fields"]).asArray.isEmpty
    }

    /// Every terminal field of the document's form, in the order the tree
    /// states them.
    static func read(_ file: PDFFile) -> [Field] {
        let form = acroForm(in: file)
        let roots = file.resolve(form["Fields"]).asArray
        guard !roots.isEmpty else { return [] }

        let pages = pageIndexes(in: file)
        // The form itself states the defaults for the two entries a file
        // otherwise repeats on every field.
        var inherited = Inherited()
        inherited.appearance = text(form["DA"], in: file)
        inherited.quadding = file.resolve(form["Q"]).intValue

        var out: [Field] = []
        var seen = Set<Int>()
        for root in roots {
            walk(root, inherited: inherited, name: "", depth: 0, pages: pages,
                 in: file, seen: &seen, into: &out)
        }
        return out
    }

    /// One field of the document by object number, as it stands now.
    ///
    /// What the panel holds between commits is a number, not a field: a commit
    /// replaces the file, and everything read out of the one it replaced
    /// describes objects this file may no longer reach.
    static func field(_ number: Int, in file: PDFFile) -> Field? {
        read(file).first { $0.number == number }
    }

    // MARK: - The tree

    /// The attributes that flow down the tree, carried as the walk descends.
    private struct Inherited {
        var type: String?
        var flags: Int?
        var value: PDFValue?
        var appearance: String?
        var quadding: Int?
        var maxLength: Int?
        var options: PDFValue?
    }

    private static func walk(
        _ node: PDFValue,
        inherited: Inherited,
        name: String,
        depth: Int,
        pages: [Int: Int],
        in file: PDFFile,
        seen: inout Set<Int>,
        into out: inout [Field]
    ) {
        // A `/Parent` and a `/Kids` that name each other is a file nothing sane
        // wrote and one that would otherwise be walked until the stack ran out.
        guard depth < 32, out.count < 20_000 else { return }
        if let number = node.referenceValue?.number, !seen.insert(number).inserted { return }
        guard let dictionary = file.resolve(node).dictionaryValue, !dictionary.isEmpty else { return }

        var state = inherited
        if let type = file.resolve(dictionary["FT"]).nameValue { state.type = type }
        if let flags = file.resolve(dictionary["Ff"]).intValue { state.flags = flags }
        if let value = dictionary["V"], !value.isNull { state.value = value }
        if let appearance = text(dictionary["DA"], in: file), !appearance.isEmpty {
            state.appearance = appearance
        }
        if let quadding = file.resolve(dictionary["Q"]).intValue { state.quadding = quadding }
        if let maximum = file.resolve(dictionary["MaxLen"]).intValue { state.maxLength = maximum }
        if let options = dictionary["Opt"], !options.isNull { state.options = options }

        let partial = text(dictionary["T"], in: file) ?? ""
        // The fully qualified name is every `/T` on the way down joined by
        // dots. A node with no `/T` of its own adds nothing to it, which is
        // exactly what makes a widget kid part of its parent rather than a
        // field of its own.
        let qualified = partial.isEmpty ? name : (name.isEmpty ? partial : "\(name).\(partial)")

        let kids = file.resolve(dictionary["Kids"]).asArray
        let children = kids.filter { isField($0, in: file) }
        if !children.isEmpty {
            for kid in children {
                walk(kid, inherited: state, name: qualified, depth: depth + 1, pages: pages,
                     in: file, seen: &seen, into: &out)
            }
            return
        }

        // A terminal field. Its widgets are its kids, or — where the field and
        // its one widget were merged into a single dictionary, which is what
        // nearly every form with one box per field does — itself.
        guard let type = state.type, let number = node.referenceValue?.number else { return }
        let widgetValues = kids.isEmpty ? [node] : kids
        let widgets = widgetValues.compactMap { widget($0, pages: pages, in: file) }

        out.append(Field(
            number: number,
            generation: node.referenceValue?.generation ?? 0,
            name: qualified,
            partialName: partial,
            label: text(dictionary["TU"], in: file) ?? "",
            kind: kind(type: type, flags: state.flags ?? 0),
            flags: state.flags ?? 0,
            value: value(state.value, in: file),
            options: options(state.options, in: file),
            appearance: state.appearance ?? "",
            quadding: state.quadding ?? 0,
            maxLength: state.maxLength,
            widgets: widgets
        ))
    }

    /// Whether a kid of a field node is a field in its own right rather than
    /// one of that field's widgets.
    ///
    /// `/T` is the whole of the distinction the specification draws, and it is
    /// the right one: a name is what makes a field addressable, and a widget
    /// has none. A kid with neither a name nor a rectangle is neither, and is
    /// treated as a field so that a malformed tree is walked rather than
    /// silently truncated at it.
    private static func isField(_ value: PDFValue, in file: PDFFile) -> Bool {
        guard let dictionary = file.resolve(value).dictionaryValue else { return false }
        if dictionary["T"] != nil { return true }
        return dictionary["Subtype"]?.nameValue != "Widget" && dictionary["Rect"] == nil
    }

    private static func widget(_ value: PDFValue, pages: [Int: Int], in file: PDFFile) -> Widget? {
        guard let dictionary = file.resolve(value).dictionaryValue, !dictionary.isEmpty else { return nil }
        let number = value.referenceValue?.number

        // Which page it is on, asked of the pages rather than of the widget.
        // `/P` is optional and a great many writers leave it out, while every
        // widget that is drawn at all is in some page's `/Annots`.
        let page = number.flatMap { pages[$0] }
            ?? dictionary["P"]?.referenceValue.flatMap { pages[$0.number] }
            ?? 0

        return Widget(
            number: number,
            generation: value.referenceValue?.generation ?? 0,
            page: page,
            rect: rect(dictionary["Rect"], in: file),
            states: states(of: dictionary, in: file),
            state: file.resolve(dictionary["AS"]).nameValue
        )
    }

    /// The on-states a widget's normal appearance offers.
    ///
    /// Sorted, so a group read twice hands its buttons back in the same order
    /// and the export value a click writes does not depend on dictionary
    /// ordering. `/Off` is never one: it is the state of being in none of them.
    private static func states(of widget: [String: PDFValue], in file: PDFFile) -> [String] {
        let normal = file.resolve(file.resolve(widget["AP"]).dictionaryValue?["N"] ?? .null)
        guard case let .dictionary(states) = normal else { return [] }
        return states.keys.filter { $0 != off }.sorted()
    }

    /// Where every annotation in the document sits, by object number, so a
    /// widget can be asked which page it is drawn on.
    ///
    /// The page objects themselves are in it too, for the widgets that do state
    /// a `/P`.
    private static func pageIndexes(in file: PDFFile) -> [Int: Int] {
        var out: [Int: Int] = [:]
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            if let number = page.referenceValue?.number { out[number] = index }
            for entry in PDFAnnotationWriter.annotations(ofPage: page, in: file) {
                guard let number = entry.referenceValue?.number else { continue }
                out[number] = index
            }
        }
        return out
    }

    // MARK: - Pieces

    private static func kind(type: String, flags: Int) -> Kind {
        switch type {
        case "Btn":
            if flags & (1 << 16) != 0 { return .pushButton }
            return flags & (1 << 15) != 0 ? .radio : .checkbox
        case "Ch":
            return flags & (1 << 17) != 0 ? .combo : .list
        case "Sig":
            return .signature
        default:
            return .text
        }
    }

    /// `/V` as text, whichever of the three things it is.
    ///
    /// A text field's is a string, a button's is a name, and a choice field's
    /// is either — or an array of them, for a list that allows more than one
    /// selection. Only the first of those is taken: everything that writes back
    /// here writes one value, and showing two while being able to set one would
    /// be a panel that lies about what it is about to do.
    private static func value(_ value: PDFValue?, in file: PDFFile) -> String {
        switch file.resolve(value ?? .null) {
        case let .string(bytes): PDFMetadata.string(from: bytes)
        case let .name(name): name
        case let .array(items): items.first.map { self.value($0, in: file) } ?? ""
        default: ""
        }
    }

    private static func options(_ value: PDFValue?, in file: PDFFile) -> [Option] {
        file.resolve(value ?? .null).asArray.compactMap { entry in
            switch file.resolve(entry) {
            case let .string(bytes):
                let text = PDFMetadata.string(from: bytes)
                return Option(export: text, display: text)
            case let .array(pair):
                guard let first = pair.first else { return nil }
                let export = self.value(first, in: file)
                let display = pair.count > 1 ? self.value(pair[1], in: file) : export
                return Option(export: export, display: display.isEmpty ? export : display)
            default:
                return nil
            }
        }
    }

    private static func text(_ value: PDFValue?, in file: PDFFile) -> String? {
        guard let bytes = file.resolve(value ?? .null).stringBytes else { return nil }
        return PDFMetadata.string(from: bytes)
    }

    static func rect(_ value: PDFValue?, in file: PDFFile) -> CGRect {
        let box = file.resolve(value ?? .null).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        guard box.count == 4 else { return .zero }
        return CGRect(
            x: min(box[0], box[2]), y: min(box[1], box[3]),
            width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
        )
    }

    // MARK: - What a value is drawn in

    /// The font, size and colour a `/DA` string names.
    ///
    /// `/DA` is a fragment of a content stream rather than a structured entry —
    /// `/Helv 9 Tf 0 g` — so it is read with the content-stream parser rather
    /// than picked apart by hand. Anything in it that is not one of the four
    /// operators below is ignored: a `/DA` is allowed to set the line width and
    /// the rendering mode too, and none of that decides where the text goes.
    ///
    /// A size of zero is not a missing size. It means the value is set at
    /// whatever size fits the box it is drawn in, and every reader honours it.
    struct Style: Equatable {
        var font = ""
        var size: CGFloat = 0
        var color = PDFColor.black

        /// Whether the size is to be worked out from the rectangle.
        var isAutomatic: Bool { size <= 0 }
    }

    static func style(of appearance: String) -> Style {
        var style = Style()
        for operation in PDFContentStream.parse(Array(appearance.utf8)) {
            let numbers = operation.operands.compactMap { $0.doubleValue.map { CGFloat($0) } }
            switch operation.name {
            case "Tf":
                guard operation.operands.count >= 2 else { break }
                style.font = operation.operands[operation.operands.count - 2].nameValue ?? style.font
                style.size = numbers.last ?? style.size
            case "g", "rg", "k":
                style.color = PDFColor.components(numbers) ?? style.color
            default:
                break
            }
        }
        return style
    }
}
