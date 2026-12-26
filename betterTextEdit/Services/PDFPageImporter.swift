import Foundation

/// Taking pages from one PDF and putting them in another: what combining files,
/// inserting a page, and pulling pages out into a file of their own all are.
///
/// A page is never just itself. It names its fonts and pictures, which name
/// other objects, and all of those come too, renumbered to suit the file
/// they're arriving in. What makes it more than copying is everything that
/// points the *other* way — a link to a page that isn't coming, a form field
/// with one of its boxes left behind, a layer the old document kept hidden.
/// Followed blindly, any of those would either drag the rest of the old
/// document along with one page of it, or arrive broken:
///
/// - A link within the pages taken goes on working. One to a page left behind
///   is dropped, since it has nowhere to go.
/// - A form field comes with the boxes that are on the pages taken, under a
///   new name if the document has a field by the old one already. Two copies of
///   a form stay two forms rather than filling each other in.
/// - A layer that was hidden stays hidden.
/// - A signature's box comes and the signature doesn't: it vouched for a file
///   these pages are no longer in.
enum PDFPageImporter {
    /// Pages to take, in the order they're to go in. One can be taken twice.
    struct Source {
        let file: PDFFile
        var pages: [Int]
        /// What to call them in the bookmarks of a combined document.
        var name = ""

        init(_ file: PDFFile, pages: [Int]? = nil, name: String = "") {
            self.file = file
            self.pages = pages ?? Array(0 ..< file.pageCount)
            self.name = name
        }
    }

    enum ImportError: LocalizedError {
        case nothingToTake
        case locked(String)

        var errorDescription: String? {
            switch self {
            case .nothingToTake: "There are no pages to take."
            case let .locked(name): name.isEmpty ? "That PDF is locked." : "“\(name)” is locked."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .nothingToTake: nil
            case .locked: "It needs its password before pages can be taken from it."
            }
        }
    }

    // MARK: - What it's for

    /// Puts pages from other files into a document, so that the first of them
    /// is page `position`. One revision, however many files.
    static func insert(_ sources: [Source], at position: Int, in file: PDFFile) throws -> Data {
        try insert(sources, at: position, in: file, bookmarks: .none).build()
    }

    /// One new document out of several, each with a bookmark of its own and
    /// whatever bookmarks it came with under that.
    static func combine(_ sources: [Source]) throws -> Data {
        let sources = sources.filter { !$0.pages.isEmpty }
        let joined = try insert(sources, at: 0, in: PDFFile(data: empty), bookmarks: sources.count > 1 ? .perSource : .asTheyWere)
        // Written out whole, so that what's handed back is a plain document and
        // not an empty one with a revision added to it.
        return try PDFDocumentRewriter.rewrite(PDFFile(data: joined.build()))
    }

    /// Some of a document's pages, as a document. Nothing of the others comes
    /// with them.
    static func extract(_ pages: [Int], from file: PDFFile) throws -> Data {
        try combine([Source(file, pages: pages)])
    }

    /// A page with nothing on it but one picture, filling it: something to
    /// have drawn when what's wanted is the picture's pixels. Its transparency
    /// is left off.
    static func sheet(showing picture: PDFValue, size: CGSize, from file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: try PDFFile(data: empty))
        var copier = Copier(file, taking: [])
        var stream = file.resolve(picture)
        if case var .stream(image) = stream {
            for key in ["SMask", "Mask", "OC", "Metadata"] { image.dictionary.removeValue(forKey: key) }
            stream = .stream(image)
        }
        let image = writer.add(copier.taken(stream, into: &writer))
        copier.drain(into: &writer)
        let content = "\(PDFObjectWriter.number(size.width)) 0 0 \(PDFObjectWriter.number(size.height)) 0 0 cm /P Do"
        let page = writer.add(.dictionary([
            "Type": .name("Page"), "Parent": .reference(number: 2, generation: 0),
            "MediaBox": .array([.integer(0), .integer(0), .real(size.width), .real(size.height)]),
            "Resources": .dictionary(["XObject": .dictionary(["P": image])]),
            "Contents": writer.add(.stream(PDFObjectWriter.stream(Data(content.utf8)))),
        ]))
        writer.set(2, to: .dictionary(["Type": .name("Pages"), "Kids": .array([page]), "Count": .integer(1)]))
        return try writer.build()
    }

    // MARK: - Doing it

    private enum Bookmarks { case none, asTheyWere, perSource }

    private static func insert(
        _ sources: [Source], at position: Int, in file: PDFFile, bookmarks: Bookmarks
    ) throws -> PDFIncrementalWriter {
        guard sources.contains(where: { source in source.pages.contains { source.file.pageReference(at: $0) != nil } })
        else { throw ImportError.nothingToTake }
        if let locked = sources.first(where: \.file.isEncrypted) { throw ImportError.locked(locked.name) }

        var writer = PDFIncrementalWriter(file: file)
        let root = PDFPageOperations.root(of: file, into: &writer)
        var pages = file.pageReferences
        var place = min(max(position, 0), pages.count)
        var outline: [Bookmark] = []

        for source in sources {
            var copier = Copier(source.file, taking: source.pages)
            let taken = copier.pages(under: root.reference, into: &writer)
            guard !taken.isEmpty else { continue }
            copier.fields(into: &writer)
            copier.drain(into: &writer)
            // Only once everything has been copied is it known which layers
            // came along.
            copier.layers(into: &writer)
            pages.insert(contentsOf: taken, at: place)
            place += taken.count

            guard bookmarks != .none else { continue }
            let own = copier.bookmarks()
            outline += bookmarks == .perSource
                ? [Bookmark(title: source.name, destination: .array([taken[0], .name("Fit")]), children: own)]
                : own
        }
        try PDFPageOperations.flatten(pages, under: root, into: &writer, of: file)
        write(outline, opening: bookmarks == .perSource, into: &writer)
        return writer
    }

    /// A document with no pages in it, for others to be put into.
    private static let empty: Data = {
        var out = Data("%PDF-1.7\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])
        var offsets: [Int] = []
        for body in ["<</Type /Catalog /Pages 2 0 R>>", "<</Type /Pages /Kids [] /Count 0>>"] {
            offsets.append(out.count)
            out.append(Data("\(offsets.count) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let start = out.count
        out.append(Data("xref\n0 3\n0000000000 65535 f \n".utf8))
        for offset in offsets { out.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        out.append(Data("trailer\n<</Size 3 /Root 1 0 R>>\nstartxref\n\(start)\n%%EOF\n".utf8))
        return out
    }()

    // MARK: - Bookmarks

    private struct Bookmark {
        var title: String
        var destination: PDFValue
        var children: [Bookmark]

        /// Itself and everything under it.
        var count: Int { 1 + children.reduce(0) { $0 + $1.count } }
    }

    private static func write(_ bookmarks: [Bookmark], opening: Bool, into writer: inout PDFIncrementalWriter) {
        guard !bookmarks.isEmpty else { return }
        let root = writer.allocate()

        func write(_ items: [Bookmark], under parent: Int, into writer: inout PDFIncrementalWriter) -> (first: PDFValue, last: PDFValue) {
            let numbers = items.map { _ in writer.allocate() }
            func reference(_ index: Int) -> PDFValue { .reference(number: numbers[index], generation: 0) }
            for (index, item) in items.enumerated() {
                var entry: [String: PDFValue] = [
                    "Title": .string(PDFMetadata.bytes(for: item.title)),
                    "Parent": .reference(number: parent, generation: 0),
                    "Dest": item.destination,
                ]
                if index > 0 { entry["Prev"] = reference(index - 1) }
                if index + 1 < items.count { entry["Next"] = reference(index + 1) }
                if !item.children.isEmpty {
                    let ends = write(item.children, under: numbers[index], into: &writer)
                    entry["First"] = ends.first
                    entry["Last"] = ends.last
                    // Negative is closed, which is how a long table of contents
                    // should arrive.
                    entry["Count"] = .integer(-item.children.count)
                }
                writer.set(numbers[index], to: .dictionary(entry))
            }
            return (reference(0), reference(items.count - 1))
        }

        let ends = write(bookmarks, under: root, into: &writer)
        writer.set(root, to: .dictionary([
            "Type": .name("Outlines"), "First": ends.first, "Last": ends.last, "Count": .integer(bookmarks.count),
        ]))
        writer.updateCatalog { catalog in
            catalog["Outlines"] = .reference(number: root, generation: 0)
            if opening { catalog["PageMode"] = .name("UseOutlines") }
        }
    }

    // MARK: - Copying

    /// Copies objects out of one file and into another, once each.
    private struct Copier {
        let source: PDFFile
        /// The pages taken, as object numbers, in order.
        private let taken: [Int]
        private let takenSet: Set<Int>
        private let everyPage: Set<Int>
        /// Where each object copied so far has gone.
        private var map: [Int: Int] = [:]
        private var waiting: [Int] = []
        /// Objects that go across as something other than what they are.
        private var overrides: [Int: PDFValue] = [:]
        private var roots: [Int] = []
        private lazy var names = namedDestinations()

        init(_ file: PDFFile, taking pages: [Int]) {
            source = file
            taken = pages.compactMap { file.pageReference(at: $0)?.referenceValue?.number }
            takenSet = Set(taken)
            everyPage = Set(file.pageReferences.compactMap { $0.referenceValue?.number })
        }

        // MARK: Pages

        mutating func pages(under parent: PDFValue, into writer: inout PDFIncrementalWriter) -> [PDFValue] {
            // Numbered before anything is copied, so a link from the first page
            // to the last has something to name.
            for number in taken where map[number] == nil { map[number] = writer.allocate() }
            prepareAnnotations()

            var done = Set<Int>()
            var result: [PDFValue] = []
            for number in taken {
                var page = source.object(number).dictionaryValue ?? [:]
                PDFPageOperations.materialize(&page, of: .reference(number: number, generation: 0), in: source)
                // The structure tree and article threads belong to the whole of
                // the document the page was in.
                for key in ["Parent", "StructParents", "B", "Tabs"] { page.removeValue(forKey: key) }

                let again = !done.insert(number).inserted
                // The same page twice can't share one set of annotations: each
                // of those is on a single page.
                if again { page.removeValue(forKey: "Annots") }
                if let annotations = page["Annots"] {
                    var kept: [PDFValue] = []
                    for entry in source.resolve(annotations).asArray where !isDropped(entry) { kept.append(prepared(entry)) }
                    page["Annots"] = .array(kept)
                }
                var copied = page.mapValues { copy($0, into: &writer) }
                copied["Type"] = .name("Page")
                copied["Parent"] = parent
                let target = again ? writer.allocate() : map[number] ?? writer.allocate()
                writer.set(target, to: .dictionary(copied))
                result.append(.reference(number: target, generation: 0))
            }
            return result
        }

        /// One value and whatever it names.
        mutating func taken(_ value: PDFValue, into writer: inout PDFIncrementalWriter) -> PDFValue {
            copy(value, into: &writer)
        }

        private mutating func copy(_ value: PDFValue, into writer: inout PDFIncrementalWriter, depth: Int = 0) -> PDFValue {
            guard depth < 96 else { return .null }
            switch value {
            case let .reference(number, _):
                if let target = map[number] { return .reference(number: target, generation: 0) }
                // A page that isn't coming, or the tree of all of them. This is
                // the edge of what's being taken.
                guard !everyPage.contains(number) else { return .null }
                let object = source.object(number)
                guard !object.isNull, object.dictionaryValue?["Type"]?.nameValue != "Pages" else { return .null }
                let target = writer.allocate()
                map[number] = target
                waiting.append(number)
                return .reference(number: target, generation: 0)
            case let .array(items):
                return .array(items.map { copy($0, into: &writer, depth: depth + 1) })
            case let .dictionary(entries):
                return .dictionary(copied(entries, into: &writer, depth: depth))
            case let .stream(stream):
                var dictionary = copied(stream.dictionary, into: &writer, depth: depth)
                dictionary["Length"] = .integer(stream.raw.count)
                return .stream(PDFStream(dictionary: dictionary, raw: stream.raw))
            default:
                return value
            }
        }

        private mutating func copied(
            _ entries: [String: PDFValue], into writer: inout PDFIncrementalWriter, depth: Int
        ) -> [String: PDFValue] {
            var result: [String: PDFValue] = [:]
            // In a settled order, so the same pages make the same file.
            for key in entries.keys.sorted() where key != "StructParent" && key != "StructParents" {
                result[key] = copy(entries[key] ?? .null, into: &writer, depth: depth + 1)
            }
            return result
        }

        /// Copies everything named so far, and everything that names in turn.
        /// From a list rather than by recursion: a chain of objects can be as
        /// long as the document.
        mutating func drain(into writer: inout PDFIncrementalWriter) {
            while let number = waiting.popLast() {
                guard let target = map[number] else { continue }
                writer.set(target, to: copy(overrides[number] ?? source.object(number), into: &writer))
            }
        }

        // MARK: Links

        /// Points links at pages directly, rather than by names only the old
        /// document knows, and marks the ones that lead nowhere now.
        private mutating func prepareAnnotations() {
            for page in takenSet {
                for entry in source.resolve(source.object(page).dictionaryValue?["Annots"]).asArray {
                    guard let number = entry.referenceValue?.number,
                          let annotation = source.object(number).dictionaryValue,
                          let changed = prepared(annotation)
                    else { continue }
                    overrides[number] = .dictionary(changed)
                }
            }
        }

        private mutating func prepared(_ entry: PDFValue) -> PDFValue {
            guard case let .dictionary(annotation) = entry else { return entry }
            return .dictionary(prepared(annotation) ?? annotation)
        }

        /// `nil` when there's nothing about it to change.
        private mutating func prepared(_ annotation: [String: PDFValue]) -> [String: PDFValue]? {
            guard let destination = destination(of: annotation) else { return nil }
            var annotation = annotation
            annotation.removeValue(forKey: "A")
            annotation["Dest"] = destination
            return annotation
        }

        /// Whether an annotation is a link to somewhere that isn't coming.
        private mutating func isDropped(_ entry: PDFValue) -> Bool {
            guard let annotation = source.resolve(entry).dictionaryValue,
                  annotation["Subtype"]?.nameValue == "Link",
                  let destination = destination(of: annotation)
            else { return false }
            guard let page = destination.asArray.first?.referenceValue?.number else { return true }
            return !takenSet.contains(page)
        }

        /// Where something leads within its own document, spelled out as a page
        /// and a position on it — or `nil` when it leads somewhere else, or
        /// nowhere.
        private mutating func destination(of entry: [String: PDFValue]) -> PDFValue? {
            var stated = source.resolve(entry["Dest"])
            if stated.isNull {
                let action = source.resolve(entry["A"]).dictionaryValue ?? [:]
                guard action["S"]?.nameValue == "GoTo" else { return nil }
                stated = source.resolve(action["D"])
            }
            for _ in 0 ..< 4 {
                switch stated {
                case let .name(name): stated = names[name] ?? .array([])
                case let .string(name): stated = names[String(decoding: name, as: UTF8.self)] ?? .array([])
                case let .dictionary(wrapper): stated = source.resolve(wrapper["D"])
                default: return stated.isNull ? nil : stated
                }
            }
            return .array([])
        }

        private func namedDestinations() -> [String: PDFValue] {
            var found = (source.resolve(source.catalog["Dests"]).dictionaryValue ?? [:]).mapValues { source.resolve($0) }
            var seen = Set<Int>()
            func walk(_ node: PDFValue, depth: Int) {
                if let number = node.referenceValue?.number, !seen.insert(number).inserted { return }
                guard depth < 32, let entries = source.resolve(node).dictionaryValue else { return }
                let pairs = source.resolve(entries["Names"]).asArray
                for index in stride(from: 0, to: pairs.count - 1, by: 2) {
                    guard let name = source.resolve(pairs[index]).stringBytes else { continue }
                    found[String(decoding: name, as: UTF8.self)] = source.resolve(pairs[index + 1])
                }
                for kid in source.resolve(entries["Kids"]).asArray { walk(kid, depth: depth + 1) }
            }
            walk(source.resolve(source.catalog["Names"]).dictionaryValue?["Dests"] ?? .null, depth: 0)
            return found
        }

        // MARK: Bookmarks

        /// The document's own bookmarks, less those to pages left behind — but
        /// keeping one that has anything under it, as the heading it is.
        mutating func bookmarks() -> [Bookmark] {
            var seen = Set<Int>()
            func read(_ first: PDFValue?, depth: Int, _ copier: inout Copier) -> [Bookmark] {
                var result: [Bookmark] = []
                var next = first ?? .null
                while depth < 24, let number = next.referenceValue?.number, seen.insert(number).inserted,
                      let entry = copier.source.object(number).dictionaryValue {
                    next = entry["Next"] ?? .null
                    let children = read(entry["First"], depth: depth + 1, &copier)
                    let title = copier.source.resolve(entry["Title"]).stringBytes.map(PDFMetadata.string(from:)) ?? ""
                    let stated = copier.destination(of: entry)?.asArray ?? []
                    if let page = stated.first?.referenceValue?.number, copier.takenSet.contains(page), let target = copier.map[page] {
                        let position = stated.dropFirst().map { copier.source.resolve($0) }
                        result.append(Bookmark(
                            title: title, destination: .array([.reference(number: target, generation: 0)] + position), children: children
                        ))
                    } else if let first = children.first {
                        result.append(Bookmark(title: title, destination: first.destination, children: children))
                    }
                }
                return result
            }
            return read(source.resolve(source.catalog["Outlines"]).dictionaryValue?["First"], depth: 0, &self)
        }

        // MARK: Fields

        /// Brings the form fields whose boxes are on the pages taken, and adds
        /// them to the form the document has, or gives it one.
        mutating func fields(into writer: inout PDFIncrementalWriter) {
            let form = source.resolve(source.catalog["AcroForm"]).dictionaryValue ?? [:]
            guard !form.isEmpty else { return }

            // From each box up to the field at the top of it.
            var wanted = Set<Int>()
            var tops: [Int] = []
            for page in taken {
                for entry in source.resolve(source.object(page).dictionaryValue?["Annots"]).asArray {
                    guard var number = entry.referenceValue?.number,
                          source.object(number).dictionaryValue?["Subtype"]?.nameValue == "Widget"
                    else { continue }
                    var steps = 0
                    while wanted.insert(number).inserted, steps < 32 {
                        steps += 1
                        guard let parent = source.object(number).dictionaryValue?["Parent"]?.referenceValue?.number else {
                            tops.append(number)
                            break
                        }
                        number = parent
                    }
                }
            }
            guard !tops.isEmpty else { return }

            let existing = writer.catalog["AcroForm"].map { writer.current($0) }?.dictionaryValue ?? [:]
            var titles = Set(writer.current(existing["Fields"] ?? .null).asArray.compactMap {
                writer.current(writer.current($0).dictionaryValue?["T"] ?? .null).stringBytes
            })
            for number in wanted {
                var field = (overrides[number] ?? source.object(number)).dictionaryValue ?? [:]
                if let kids = field["Kids"] {
                    field["Kids"] = .array(source.resolve(kids).asArray.filter { kid in
                        kid.referenceValue.map { wanted.contains($0.number) } ?? true
                    })
                }
                if inheritedType(of: number) == "Sig" { field.removeValue(forKey: "V") }
                if tops.contains(number), let title = source.resolve(field["T"]).stringBytes {
                    let name = PDFMetadata.string(from: title)
                    var candidate = title
                    var suffix = 2
                    while !titles.insert(candidate).inserted {
                        candidate = PDFMetadata.bytes(for: "\(name) \(suffix)")
                        suffix += 1
                    }
                    field["T"] = .string(candidate)
                }
                overrides[number] = .dictionary(field)
            }

            let added = tops.map { copy(.reference(number: $0, generation: 0), into: &writer) }
            var merged = existing
            merged["Fields"] = .array(writer.current(existing["Fields"] ?? .null).asArray + added)
            for key in ["DA", "Q", "NeedAppearances"] where merged[key] == nil {
                merged[key] = form[key].map { copy(source.resolve($0), into: &writer) }
            }
            // The fonts fields name are named in the form, not on the page.
            var resources = writer.current(existing["DR"] ?? .null).dictionaryValue ?? [:]
            for (kind, entries) in source.resolve(form["DR"]).dictionaryValue ?? [:] {
                guard let entries = source.resolve(entries).dictionaryValue else { continue }
                var known = writer.current(resources[kind] ?? .null).dictionaryValue ?? [:]
                for name in entries.keys.sorted() where known[name] == nil {
                    known[name] = copy(entries[name] ?? .null, into: &writer)
                }
                resources[kind] = .dictionary(known)
            }
            if !resources.isEmpty { merged["DR"] = .dictionary(resources) }

            writer.updateCatalog(entry: "AcroForm", to: merged)
        }

        private func inheritedType(of number: Int) -> String? {
            var node = source.object(number).dictionaryValue
            for _ in 0 ..< 32 {
                if let type = source.resolve(node?["FT"]).nameValue { return type }
                node = source.resolve(node?["Parent"]).dictionaryValue
            }
            return nil
        }

        // MARK: Layers

        /// Lists the layers that came along, and hides the ones that were
        /// hidden. A layer a document doesn't list is one a reader shows.
        func layers(into writer: inout PDFIncrementalWriter) {
            let old = source.resolve(source.catalog["OCProperties"]).dictionaryValue ?? [:]
            func arrived(_ value: PDFValue?) -> [PDFValue] {
                source.resolve(value).asArray.compactMap { entry in
                    entry.referenceValue.flatMap { map[$0.number] }.map { .reference(number: $0, generation: 0) }
                }
            }
            let groups = arrived(old["OCGs"])
            guard !groups.isEmpty else { return }
            let settings = source.resolve(old["D"]).dictionaryValue ?? [:]
            var hidden = arrived(settings["OFF"])
            if source.resolve(settings["BaseState"]).nameValue == "OFF" {
                let shown = arrived(settings["ON"])
                hidden = groups.filter { !shown.contains($0) }
            }

            var properties = writer.catalog["OCProperties"].map { writer.current($0) }?.dictionaryValue ?? [:]
            var state = writer.current(properties["D"] ?? .null).dictionaryValue ?? [:]
            func adding(_ more: [PDFValue], to value: PDFValue?) -> PDFValue {
                .array(writer.current(value ?? .null).asArray + more)
            }
            properties["OCGs"] = adding(groups, to: properties["OCGs"])
            state["Order"] = adding(groups, to: state["Order"])
            if !hidden.isEmpty { state["OFF"] = adding(hidden, to: state["OFF"]) }
            properties["D"] = .dictionary(state)
            writer.updateCatalog(entry: "OCProperties", to: properties)
        }
    }
}
