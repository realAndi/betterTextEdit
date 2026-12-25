import Foundation

/// What a PDF carries that isn't on its pages, and taking it out before the
/// file goes to somebody else.
enum PDFSanitizer {
    struct Kinds: OptionSet, Hashable, Sendable {
        let rawValue: Int

        /// Who made it, with what, when, and what they called it.
        static let properties = Kinds(rawValue: 1 << 0)
        static let attachments = Kinds(rawValue: 1 << 1)
        static let comments = Kinds(rawValue: 1 << 2)
        /// JavaScript, and anything else that runs on its own.
        static let scripts = Kinds(rawValue: 1 << 3)
        /// Layers that are switched off, with what's drawn on them.
        static let hiddenLayers = Kinds(rawValue: 1 << 4)
        /// What drawing programs keep in a file for themselves, and thumbnails.
        static let privateData = Kinds(rawValue: 1 << 5)
        static let earlierVersions = Kinds(rawValue: 1 << 6)

        static let all: [Kinds] = [
            .properties, .attachments, .comments, .scripts, .hiddenLayers, .privateData, .earlierVersions,
        ]

        var title: String {
            switch self {
            case .properties: "Author, title and other properties"
            case .attachments: "Attached files"
            case .comments: "Comments and markup"
            case .scripts: "Scripts and automatic actions"
            case .hiddenLayers: "Hidden layers"
            case .privateData: "Thumbnails and data left by other apps"
            case .earlierVersions: "Earlier versions of the document"
            default: ""
            }
        }
    }

    // MARK: - Looking

    /// How many of each kind there are. Kinds there are none of are left out.
    static func found(in file: PDFFile) -> [Kinds: Int] {
        var found: [Kinds: Int] = [:]
        let catalog = file.catalog

        let info = (file.resolve(file.trailer["Info"]).dictionaryValue ?? [:]).filter { !file.resolve($0.value).isNull }
        let stated = info.count + (catalog["Metadata"] == nil ? 0 : 1)
        if stated > 0 { found[.properties] = stated }

        let names = file.resolve(catalog["Names"]).dictionaryValue ?? [:]
        var attachments = leaves(of: names["EmbeddedFiles"], in: file)
        var scripts = leaves(of: names["JavaScript"], in: file) + (catalog["AA"] == nil ? 0 : 1)
        if isAutomatic(catalog["OpenAction"], in: file) { scripts += 1 }
        var comments = 0, privateData = catalog["PieceInfo"] == nil ? 0 : 1
        for page in file.pageReferences {
            let entries = file.resolve(page).dictionaryValue ?? [:]
            privateData += ["Thumb", "PieceInfo", "Metadata"].filter { entries[$0] != nil }.count
            if entries["AA"] != nil { scripts += 1 }
            for annotation in file.resolve(entries["Annots"]).asArray.compactMap({ file.resolve($0).dictionaryValue }) {
                switch annotation["Subtype"]?.nameValue {
                case "FileAttachment": attachments += 1
                case "Link", "Widget", "Popup", nil: break
                default: comments += 1
                }
                if annotation["AA"] != nil || isAutomatic(annotation["A"], in: file) { scripts += 1 }
            }
        }
        found[.attachments] = attachments
        found[.scripts] = scripts
        found[.comments] = comments
        found[.privateData] = privateData
        found[.hiddenLayers] = hiddenLayers(in: file).count
        found[.earlierVersions] = max(versions(of: file) - 1, 0)
        return found.filter { $0.value > 0 }
    }

    private static func leaves(of tree: PDFValue?, in file: PDFFile, depth: Int = 0) -> Int {
        guard depth < 32, let node = file.resolve(tree).dictionaryValue else { return 0 }
        return file.resolve(node["Names"]).asArray.count / 2
            + file.resolve(node["Kids"]).asArray.reduce(0) { $0 + leaves(of: $1, in: file, depth: depth + 1) }
    }

    /// Whether an action does something of its own accord, rather than going to
    /// a page or a website when it's clicked.
    private static func isAutomatic(_ action: PDFValue?, in file: PDFFile) -> Bool {
        guard let kind = file.resolve(file.resolve(action).dictionaryValue?["S"]).nameValue else { return false }
        return !["GoTo", "GoToR", "URI", "Named", "Thread", "Hide", "ResetForm"].contains(kind)
    }

    /// Saves since the file was made. A file optimised for the web is written
    /// in two parts the first time, which look like two but aren't.
    private static func versions(of file: PDFFile) -> Int {
        let marker = Array("%%EOF".utf8)
        var count = 0, from = 0
        while let found = PDFObjectParser.search(file.bytes, for: marker, from: from) {
            count += 1
            from = found + marker.count
        }
        let isLinearized = PDFObjectParser.search(Array(file.bytes.prefix(1024)), for: Array("/Linearized".utf8), from: 0) != nil
        return max(count - (isLinearized ? 1 : 0), 1)
    }

    private static func hiddenLayers(in file: PDFFile) -> Set<Int> {
        let layers = file.resolve(file.catalog["OCProperties"]).dictionaryValue ?? [:]
        let settings = file.resolve(layers["D"]).dictionaryValue ?? [:]
        func numbers(_ value: PDFValue?) -> Set<Int> {
            Set(file.resolve(value).asArray.compactMap { $0.referenceValue?.number })
        }
        if file.resolve(settings["BaseState"]).nameValue == "OFF" { return numbers(layers["OCGs"]).subtracting(numbers(settings["ON"])) }
        return numbers(settings["OFF"])
    }

    // MARK: - Removing

    /// The document without the kinds given.
    ///
    /// Always written afresh, with no earlier version inside it — or everything
    /// taken out would be a step back away.
    static func clean(_ file: PDFFile, of kinds: Kinds) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        let hidden = kinds.contains(.hiddenLayers) ? hiddenLayers(in: file) : []

        for page in file.pageReferences {
            guard let number = page.referenceValue?.number, var entries = file.resolve(page).dictionaryValue else { continue }
            if kinds.contains(.privateData) { for key in ["Thumb", "PieceInfo", "Metadata"] { entries.removeValue(forKey: key) } }
            if kinds.contains(.scripts) { entries.removeValue(forKey: "AA") }
            if let annotations = entries["Annots"] {
                let kept = file.resolve(annotations).asArray.compactMap { cleaned($0, of: kinds, hidden: hidden, in: file, into: &writer) }
                entries["Annots"] = kept.isEmpty ? nil : .array(kept)
            }
            if !hidden.isEmpty { removeLayers(hidden, from: &entries, page: page, in: file, into: &writer) }
            writer.set(number, to: .dictionary(entries))
        }

        writer.updateCatalog { catalog in
            var names = file.resolve(catalog["Names"]).dictionaryValue ?? [:]
            if kinds.contains(.attachments) {
                names.removeValue(forKey: "EmbeddedFiles")
                catalog.removeValue(forKey: "Collection")
                catalog.removeValue(forKey: "AF")
            }
            if kinds.contains(.scripts) {
                names.removeValue(forKey: "JavaScript")
                catalog.removeValue(forKey: "AA")
                if isAutomatic(catalog["OpenAction"], in: file) { catalog.removeValue(forKey: "OpenAction") }
            }
            catalog["Names"] = names.isEmpty ? nil : .dictionary(names)
            if kinds.contains(.properties) { catalog.removeValue(forKey: "Metadata") }
            if kinds.contains(.privateData) { catalog.removeValue(forKey: "PieceInfo") }
            if !hidden.isEmpty, var layers = file.resolve(catalog["OCProperties"]).dictionaryValue {
                func without(_ value: PDFValue?) -> PDFValue {
                    .array(file.resolve(value).asArray.filter { !($0.referenceValue.map { hidden.contains($0.number) } ?? false) })
                }
                layers["OCGs"] = without(layers["OCGs"])
                // What's left is on show, which is what a layer is unless
                // something says otherwise.
                layers["D"] = .dictionary(["Order": layers["OCGs"] ?? .array([])])
                layers.removeValue(forKey: "Configs")
                catalog["OCProperties"] = .dictionary(layers)
            }
        }
        if kinds.contains(.properties) { writer.set(trailer: "Info", to: .null) }
        return try PDFDocumentRewriter.rewrite(PDFFile(revision: writer.build(), of: file))
    }

    private static func cleaned(
        _ entry: PDFValue, of kinds: Kinds, hidden: Set<Int>, in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) -> PDFValue? {
        guard var annotation = file.resolve(entry).dictionaryValue else { return nil }
        switch annotation["Subtype"]?.nameValue {
        case "FileAttachment": if kinds.contains(.attachments) { return nil }
        case "Link", "Widget": break
        case "Popup": if kinds.contains(.comments) { return nil }
        default: if kinds.contains(.comments) { return nil }
        }
        if let layer = annotation["OC"]?.referenceValue?.number, hidden.contains(layer) { return nil }
        guard kinds.contains(.scripts) else { return entry }
        let before = annotation
        annotation.removeValue(forKey: "AA")
        if isAutomatic(annotation["A"], in: file) { annotation.removeValue(forKey: "A") }
        guard annotation != before else { return entry }
        guard let number = entry.referenceValue?.number else { return .dictionary(annotation) }
        writer.set(number, to: .dictionary(annotation))
        return entry
    }

    // MARK: - Layers

    /// Takes out what a page draws on layers that are switched off: everything
    /// between the operators that open and close one, and any picture or form
    /// that says it belongs to one.
    private static func removeLayers(
        _ hidden: Set<Int>, from page: inout [String: PDFValue], page reference: PDFValue, in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) {
        var resources = file.inherited("Resources", forPage: reference).dictionaryValue ?? [:]
        guard let content = file.contentBytes(forPage: reference) else { return }
        let left = withoutLayers([UInt8](content), hidden: hidden, resources: &resources, in: file, into: &writer, depth: 0)
        page["Contents"] = writer.add(.stream(PDFObjectWriter.stream(left)))
        page["Resources"] = .dictionary(resources)
    }

    private static func withoutLayers(
        _ bytes: [UInt8], hidden: Set<Int>, resources: inout [String: PDFValue], in file: PDFFile,
        into writer: inout PDFIncrementalWriter, depth: Int
    ) -> Data {
        var properties = file.resolve(resources["Properties"]).dictionaryValue ?? [:]
        var objects = file.resolve(resources["XObject"]).dictionaryValue ?? [:]
        func isHidden(_ value: PDFValue?) -> Bool {
            guard let value else { return false }
            if let number = value.referenceValue?.number, hidden.contains(number) { return true }
            // A layer can also be named through a set it's one of.
            guard let set = file.resolve(value).dictionaryValue, set["Type"]?.nameValue == "OCMD" else { return false }
            let members = set["OCGs"].map { $0.referenceValue == nil ? $0.asArray : (hidden.contains($0.referenceValue!.number) ? [$0] : file.resolve($0).asArray) } ?? []
            return !members.isEmpty && members.allSatisfy { $0.referenceValue.map { hidden.contains($0.number) } ?? false }
        }

        var out = Data()
        /// One for each marked section that's open: whether it began a hidden
        /// one.
        var sections: [Bool] = []
        for operation in PDFContentStream.parse(bytes) {
            let isInside = sections.contains(true)
            switch operation.name {
            case "BMC", "BDC":
                let begins = operation.name == "BDC" && operation.operands.first?.nameValue == "OC"
                    && isHidden(operation.operands.last?.nameValue.flatMap { properties[$0] })
                sections.append(begins)
                if isInside || begins { continue }
            case "EMC":
                let ended = sections.popLast() ?? false
                if ended || sections.contains(true) { continue }
            // Readers skip a hidden section whole, colours and all, so what comes
            // after it was drawn as if it weren't there. Only what has to balance
            // is kept.
            case "q", "Q", "BT", "ET":
                break
            case "Do":
                if isInside || isHidden(objects[operation.operands.last?.nameValue ?? ""].flatMap { file.resolve($0).dictionaryValue?["OC"] }) { continue }
            default:
                if isInside { continue }
            }
            out.append(contentsOf: bytes[operation.range])
            out.append(0x0A)
        }

        let drawn = Set(PDFContentStream.parse([UInt8](out)).filter { $0.name == "Do" }.compactMap { $0.operands.last?.nameValue })
        objects = objects.filter { drawn.contains($0.key) }
        for (name, entry) in objects where depth < 12 {
            guard case var .stream(form) = file.resolve(entry), form.dictionary["Subtype"]?.nameValue == "Form",
                  var inner = file.resolve(form.dictionary["Resources"]).dictionaryValue, let body = file.decode(form)
            else { continue }
            let left = withoutLayers([UInt8](body), hidden: hidden, resources: &inner, in: file, into: &writer, depth: depth + 1)
            for key in ["Filter", "DecodeParms", "Length"] { form.dictionary.removeValue(forKey: key) }
            form.dictionary["Resources"] = .dictionary(inner)
            objects[name] = writer.add(.stream(PDFObjectWriter.stream(left, extra: form.dictionary)))
        }
        properties = properties.filter { !isHidden($0.value) }
        resources["Properties"] = properties.isEmpty ? nil : .dictionary(properties)
        resources["XObject"] = objects.isEmpty ? nil : .dictionary(objects)
        return out
    }
}
