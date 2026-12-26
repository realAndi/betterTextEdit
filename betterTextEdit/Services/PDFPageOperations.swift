import Foundation

/// Changing which pages a document has, and what order they come in.
///
/// Everything else in this engine edits what is drawn *on* a page. This edits
/// the tree that says which pages there are. Both arrive the same way — an
/// incremental update appended to the file, reopened before anything is adopted
/// — but the way they fail is not the same. A rewritten paragraph that goes
/// wrong is on the page for anyone to see. A page tree that goes wrong is
/// invisible until a page turns out to be the wrong size, or draws with no
/// fonts at all, and the file opens perfectly in the meantime.
///
/// That is the whole difficulty here. `/Resources`, `/MediaBox`, `/CropBox` and
/// `/Rotate` may be stated on any `/Pages` node above a page rather than on the
/// page itself, and a page inherits whichever one it meets first on the way up.
/// So a page that changes parent changes what it inherits — see
/// `materialize(_:of:in:)`, which is what stops it.
enum PDFPageOperations {
    enum PageError: LocalizedError {
        case noSuchPage
        case lastPage
        case noPageTree
        case cropIsEmpty

        var errorDescription: String? {
            switch self {
            case .noSuchPage: "That page isn’t in this document."
            case .lastPage: "A PDF has to have at least one page."
            case .noPageTree: "This PDF’s page tree can’t be rewritten."
            case .cropIsEmpty: "That crop doesn’t meet the page, so it would leave nothing to show."
            }
        }
    }

    /// A rectangle a page states about itself, other than the paper it is on.
    ///
    /// `/CropBox` is the one a reader shows, and the only one most files state.
    /// The other three are for whoever prints the sheet — where the ink runs
    /// off it, where it is cut, which part of it is the artwork — and each
    /// falls back to the crop box where it is missing. So a crop that leaves a
    /// stated one behind is a crop the file quietly disagrees with, which is
    /// why they can be brought along.
    enum Box: String, CaseIterable {
        case crop = "CropBox"
        case bleed = "BleedBox"
        case trim = "TrimBox"
        case art = "ArtBox"
    }

    // MARK: - Operations

    /// Takes a page out of the document.
    ///
    /// The page object itself is left in the file, because an incremental
    /// update can only add bytes — what changes is that nothing names it any
    /// more. Anything else it was pointed at from, an outline entry or a link,
    /// still points at an object that is still there, which is the difference
    /// between an orphan and a dangling reference.
    static func delete(page index: Int, in file: PDFFile) throws -> Data {
        try delete(pages: [index], in: file)
    }

    /// The same for several at once, as one step.
    static func delete(pages indices: Set<Int>, in file: PDFFile) throws -> Data {
        let every = try order(of: file)
        guard !indices.isEmpty, indices.allSatisfy(every.indices.contains) else { throw PageError.noSuchPage }
        // A `/Pages` node with no kids is a document no reader will open, and
        // "delete the last page" is never what anyone meant by it.
        guard indices.count < every.count else { throw PageError.lastPage }
        let pages = every.enumerated().filter { !indices.contains($0.offset) }.map(\.element)

        var writer = PDFIncrementalWriter(file: file)
        try flatten(pages, under: root(of: file, into: &writer), into: &writer, of: file)
        return try writer.build()
    }

    /// Moves one page to another place in the order.
    ///
    /// `to` is an index into the document as it stands, so moving page 0 to 2
    /// of three pages leaves it last — the same reading a drag onto a gap in a
    /// list of thumbnails has.
    static func move(page from: Int, to index: Int, in file: PDFFile) throws -> Data {
        var pages = try order(of: file)
        guard pages.indices.contains(from), pages.indices.contains(index) else {
            throw PageError.noSuchPage
        }
        guard from != index else { throw PDFIncrementalWriter.WriteError.nothingToWrite }
        pages.insert(pages.remove(at: from), at: index)

        var writer = PDFIncrementalWriter(file: file)
        try flatten(pages, under: root(of: file, into: &writer), into: &writer, of: file)
        return try writer.build()
    }

    /// Turns a page by a quarter, or by however many quarters are asked for.
    ///
    /// `/Rotate` is inheritable, so a page inside a branch that states 90 is
    /// already drawn on its side and a quarter turn is a quarter turn from
    /// there. Stating the sum on the page is also what takes the angle out of
    /// the ancestor's hands, which matters the moment anything moves the page
    /// somewhere else.
    ///
    /// Nothing here restructures the tree, so nothing else the page inherits
    /// needs materialising: it keeps the parent it had.
    static func rotate(page index: Int, by degrees: Int, in file: PDFFile) throws -> Data {
        let pages = try order(of: file)
        guard pages.indices.contains(index) else { throw PageError.noSuchPage }
        guard let number = pages[index].referenceValue?.number,
              var dictionary = file.object(number).dictionaryValue, !dictionary.isEmpty
        else { throw PageError.noPageTree }

        let turn = quarter(degrees)
        guard turn != 0 else { throw PDFIncrementalWriter.WriteError.nothingToWrite }
        let current = quarter(file.inherited("Rotate", forPage: pages[index]).intValue ?? 0)
        dictionary["Rotate"] = .integer(quarter(current + turn))

        var writer = PDFIncrementalWriter(file: file)
        writer.set(number, to: .dictionary(dictionary))
        return try writer.build()
    }

    /// Sets the window a page is shown through, and the rest of the family
    /// where it is asked for.
    ///
    /// The rectangle is in the page's own coordinates and is held to the
    /// paper: a reader shows a crop box only where it meets the `/MediaBox`, so
    /// the part of one that reaches past the sheet is a part nothing will ever
    /// draw and everything later would go on measuring against. An
    /// intersection of nothing is refused rather than written — a page cropped
    /// to nothing is a page no reader will show at all.
    ///
    /// Nothing here restructures the tree, so the page keeps its parent and
    /// everything else it inherits. `/MediaBox` is the exception, and comes
    /// down onto the page with the crop: a stated crop measured against an
    /// inherited sheet stops meaning what it meant the moment anything moves
    /// the page under a node that states another one, and a page of the wrong
    /// size is the failure nothing announces.
    static func crop(
        page index: Int, to rect: CGRect, setting boxes: [Box] = [.crop], in file: PDFFile
    ) throws -> Data {
        try crop(rect, of: [index], setting: boxes, in: file)
    }

    /// The same rectangle on every page, in one appended revision — which is
    /// what makes cropping a document one thing to undo rather than one per
    /// page.
    ///
    /// Each page is held to its own `/MediaBox` rather than to the first one's,
    /// because a document of a single paper size is a convention and not a
    /// rule. A rectangle that meets none of some page fails the document rather
    /// than being skipped on that page: a crop that quietly missed page seven
    /// is worse than a crop that did not happen.
    static func cropAll(
        to rect: CGRect, setting boxes: [Box] = [.crop], in file: PDFFile
    ) throws -> Data {
        try crop(rect, of: Array(try order(of: file).indices), setting: boxes, in: file)
    }

    private static func crop(
        _ rect: CGRect, of indices: [Int], setting boxes: [Box], in file: PDFFile
    ) throws -> Data {
        let pages = try order(of: file)
        // A drag ends where it ends, and either corner may be the one it
        // started from.
        let wanted = rect.standardized

        var writer = PDFIncrementalWriter(file: file)
        for index in indices {
            guard pages.indices.contains(index) else { throw PageError.noSuchPage }
            let page = pages[index]
            guard let number = page.referenceValue?.number,
                  var dictionary = file.object(number).dictionaryValue, !dictionary.isEmpty
            else { throw PageError.noPageTree }

            let paper = file.mediaBox(forPage: page)
            let visible = wanted.intersection(paper)
            guard !visible.isNull, !visible.isEmpty else { throw PageError.cropIsEmpty }

            // A page already cropped to exactly this, on paper it states
            // itself, has nothing to write — and a document of them appends no
            // revision at all rather than a step to undo that changed nothing.
            // Read as rectangles rather than as values: `[0 0 612 792]` and
            // `[0.0 0.0 612.0 792.0]` are the same box said twice.
            if !(dictionary["MediaBox"]?.isNull ?? true),
               boxes.allSatisfy({ stated(dictionary[$0.rawValue], in: file) == visible }) {
                continue
            }

            materialize("MediaBox", into: &dictionary, of: page, in: file)
            // Where nothing in the file states one at all, the sheet the crop
            // was measured against is a reader's own fallback, and the page has
            // to say out loud what it was given.
            if dictionary["MediaBox"]?.isNull ?? true { dictionary["MediaBox"] = rectangle(paper) }
            for box in boxes { dictionary[box.rawValue] = rectangle(visible) }
            writer.set(number, to: .dictionary(dictionary))
        }
        return try writer.build()
    }

    /// Puts a second copy of a page immediately after it.
    static func duplicate(page index: Int, in file: PDFFile) throws -> Data {
        var pages = try order(of: file)
        guard pages.indices.contains(index) else { throw PageError.noSuchPage }

        var writer = PDFIncrementalWriter(file: file)
        let root = root(of: file, into: &writer)
        pages.insert(try twin(of: pages[index], under: root, in: file, into: &writer), at: index + 1)
        try flatten(pages, under: root, into: &writer, of: file)
        return try writer.build()
    }

    /// Adds an empty page after an existing one.
    ///
    /// It takes the neighbour's boxes and its rotation, and nothing else. A
    /// blank page the size of the page before it is what everyone means; a
    /// blank page of the default Letter, in a document of A4 landscape, is not.
    /// `/Resources` is stated empty rather than left to inherit, because a page
    /// that draws nothing has no use for the ancestor's fonts and would carry
    /// them anywhere it was later moved.
    static func insertBlank(after index: Int, in file: PDFFile) throws -> Data {
        var pages = try order(of: file)
        guard pages.indices.contains(index) else { throw PageError.noSuchPage }
        let neighbour = pages[index]

        var writer = PDFIncrementalWriter(file: file)
        let root = root(of: file, into: &writer)

        var dictionary: [String: PDFValue] = [
            "Type": .name("Page"),
            "Parent": root.reference,
            "Resources": .dictionary([:]),
            "Contents": writer.add(.stream(PDFObjectWriter.stream(Data()))),
        ]
        for key in ["MediaBox", "CropBox", "Rotate"] {
            guard let value = file.inheritedAsWritten(key, forPage: neighbour) else { continue }
            dictionary[key] = value
        }
        // A file that states no `/MediaBox` anywhere is one readers fall back to
        // Letter for, and a page written here has to say out loud what it was
        // given rather than inherit that fallback from nothing.
        if dictionary["MediaBox"] == nil {
            dictionary["MediaBox"] = rectangle(file.mediaBox(forPage: neighbour))
        }

        pages.insert(writer.add(.dictionary(dictionary)), at: index + 1)
        try flatten(pages, under: root, into: &writer, of: file)
        return try writer.build()
    }

    // MARK: - Naming pages

    /// The pages a phrase like `1-3, 5` names, in the order it names them and
    /// counted from zero. `nil` if it names one the document doesn't have, or
    /// doesn't make sense.
    static func pages(named phrase: String, of count: Int) -> [Int]? {
        var pages: [Int] = []
        for part in phrase.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let ends = part.replacingOccurrences(of: "–", with: "-").split(separator: "-", omittingEmptySubsequences: false)
                .map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let first = ends.first ?? nil, let last = ends.last ?? nil, ends.count <= 2,
                  (1 ... max(count, 1)).contains(first), (1 ... max(count, 1)).contains(last)
            else { return nil }
            // Backwards is allowed, and means backwards.
            pages += first <= last ? Array(first - 1 ... last - 1) : Array(last - 1 ... first - 1).reversed()
        }
        return pages.isEmpty ? nil : pages
    }

    // MARK: - The pages as they stand

    private static func order(of file: PDFFile) throws -> [PDFValue] {
        let pages = file.pageReferences
        guard !pages.isEmpty else { throw PageError.noPageTree }
        return pages
    }

    /// An angle as one of the four a PDF is allowed to state: a multiple of 90
    /// from 0 to 270. A negative turn, a full circle and the 45 some writer left
    /// behind all belong somewhere in that set rather than being refused.
    private static func quarter(_ degrees: Int) -> Int {
        let steps = Int((Double(degrees) / 90).rounded())
        return ((steps % 4) + 4) % 4 * 90
    }

    /// The rectangle a value states, whichever corners it names it with.
    private static func stated(_ value: PDFValue?, in file: PDFFile) -> CGRect? {
        let corners = file.resolve(value ?? .null).asArray.compactMap { file.resolve($0).doubleValue }
        guard corners.count == 4 else { return nil }
        return CGRect(
            x: min(corners[0], corners[2]), y: min(corners[1], corners[3]),
            width: abs(corners[2] - corners[0]), height: abs(corners[3] - corners[1])
        )
    }

    /// A rectangle as a PDF states one: two opposite corners, the lower left
    /// first.
    private static func rectangle(_ box: CGRect) -> PDFValue {
        .array([
            .real(Double(box.minX)), .real(Double(box.minY)),
            .real(Double(box.maxX)), .real(Double(box.maxY)),
        ])
    }

    // MARK: - The page tree

    /// The node the catalog calls the document's pages.
    struct Root {
        var number: Int
        var generation: Int
        var dictionary: [String: PDFValue]
        /// The object numbers already directly under it. Those pages inherit
        /// from the node this rewrite is keeping, so nothing about them changes
        /// and none of them has to be written out again.
        var directKids: Set<Int>
        /// Whether the catalog still has to be pointed at it, which is only so
        /// for a document that stated its tree inline instead of by reference.
        var isNew: Bool

        var reference: PDFValue { .reference(number: number, generation: generation) }
    }

    static func root(of file: PDFFile, into writer: inout PDFIncrementalWriter) -> Root {
        if case let .reference(number, _)? = file.catalog["Pages"],
           let dictionary = file.object(number).dictionaryValue, !dictionary.isEmpty {
            let kids = file.resolve(dictionary["Kids"] ?? .null).arrayValue ?? []
            return Root(
                number: number, generation: file.generation(of: number), dictionary: dictionary,
                directKids: Set(kids.compactMap { $0.referenceValue?.number }), isNew: false
            )
        }
        // A tree written into the catalog rather than referred to, which is
        // against the spec and readable anyway. It cannot be replaced in place,
        // because there is no object to replace, so it becomes one — and every
        // page then hangs off a node it did not hang off before.
        return Root(
            number: writer.allocate(), generation: 0,
            dictionary: file.resolve(file.catalog["Pages"] ?? .null).dictionaryValue ?? [:],
            directKids: [], isNew: true
        )
    }

    /// Rewrites the page tree so that the root names exactly these pages, in
    /// this order, with nothing in between.
    ///
    /// A page tree may be nested to any depth — `/Kids` of `/Kids`, each
    /// intermediate node carrying its own `/Count` — and patching one where an
    /// operation touched it means fixing `/Kids` and `/Count` on every ancestor
    /// of every page that moved, on both sides of a move, with a page's
    /// inheritance changing under it as it crosses from one branch to another.
    /// Flattening removes the question instead of answering it: one list of
    /// kids has no intermediate node to disagree with and no second branch to
    /// inherit from, and `/Count` is stated once.
    ///
    /// The price is paid by nested documents only. A page that was already a
    /// direct kid of the root is not written out at all, so the ordinary file —
    /// one `/Pages` node with every page under it — costs exactly one replaced
    /// object. A page from deeper in pays once, the first time the document's
    /// pages are edited, and is a direct kid from then on.
    ///
    /// The intermediate nodes are left in the file unreferenced. An incremental
    /// update cannot take bytes out, and an object nothing names is inert.
    static func flatten(
        _ pages: [PDFValue],
        under root: Root,
        into writer: inout PDFIncrementalWriter,
        of file: PDFFile
    ) throws {
        for page in pages {
            guard let number = page.referenceValue?.number else { throw PageError.noPageTree }
            // A page this rewrite made itself is already stated against the
            // root, and the file it would be read from does not have it.
            if writer.updates[number] != nil { continue }
            if !root.isNew, root.directKids.contains(number) { continue }

            guard var dictionary = file.object(number).dictionaryValue, !dictionary.isEmpty else {
                throw PageError.noPageTree
            }
            materialize(&dictionary, of: page, in: file)
            dictionary["Parent"] = root.reference
            writer.set(number, to: .dictionary(dictionary))
        }

        var dictionary = root.dictionary
        dictionary["Type"] = .name("Pages")
        dictionary["Kids"] = .array(pages)
        dictionary["Count"] = .integer(pages.count)
        writer.set(root.number, to: .dictionary(dictionary))
        guard root.isNew else { return }

        writer.updateCatalog { $0["Pages"] = root.reference }
    }

    /// Puts the attributes a page was only inheriting onto the page itself.
    ///
    /// This is the one move that stands between reordering a document and
    /// corrupting it. A page moved out of a branch that stated a smaller
    /// `/MediaBox` silently changes size; one moved out of a branch that stated
    /// the `/Resources` loses every font and image it draws with and comes back
    /// blank. Neither shows up as an error anywhere: the file is still valid,
    /// and still says what it now says.
    ///
    /// Values are carried as they were written rather than as they resolve, so
    /// a `/Resources` an ancestor named by reference stays that one reference
    /// instead of copying the whole resource graph onto every page that moved.
    static func materialize(
        _ dictionary: inout [String: PDFValue], of page: PDFValue, in file: PDFFile
    ) {
        for key in ["Resources", "MediaBox", "CropBox", "Rotate"] {
            materialize(key, into: &dictionary, of: page, in: file)
        }
    }

    /// One inherited attribute, put onto the page that was only inheriting it.
    private static func materialize(
        _ key: String, into dictionary: inout [String: PDFValue], of page: PDFValue, in file: PDFFile
    ) {
        if let stated = dictionary[key], !stated.isNull { return }
        guard let value = file.inheritedAsWritten(key, forPage: page) else { return }
        dictionary[key] = value
    }

    /// A second page object drawing exactly what the first one draws.
    ///
    /// The twin names the same content streams and the same resources rather
    /// than copying either, which is what makes duplicating a page cost the
    /// size of one dictionary instead of the size of a page.
    ///
    /// It also means the twins are not wholly independent afterwards, and the
    /// line between what is shared and what is not is drawn by the rewriter
    /// rather than here. Retyping text a page draws itself puts the result in a
    /// fresh stream and points that page's `/Contents` at it, leaving the twin
    /// naming the stream they started with — so the two come apart on their
    /// own. Retyping text drawn through a form XObject rewrites the form where
    /// it stands, and both pages reach it through the `/Resources` they share,
    /// so both change. The alternative to that is not "copy the content
    /// stream", which would fix nothing, but "copy the whole resource graph" —
    /// and a twin that only looked independent would be worse than one whose
    /// sharing is stated.
    ///
    /// `/Annots` is the one thing dropped. An annotation names the page it is
    /// on, and a widget belongs to exactly one field on exactly one page, so
    /// two pages sharing a set of them is a file saying something untrue about
    /// itself. A twin with no annotations is a twin missing its links; a twin
    /// with borrowed ones is a broken form.
    private static func twin(
        of page: PDFValue,
        under root: Root,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws -> PDFValue {
        guard let number = page.referenceValue?.number,
              var dictionary = file.object(number).dictionaryValue, !dictionary.isEmpty
        else { throw PageError.noPageTree }

        materialize(&dictionary, of: page, in: file)
        dictionary["Type"] = .name("Page")
        dictionary["Parent"] = root.reference
        dictionary.removeValue(forKey: "Annots")
        return writer.add(.dictionary(dictionary))
    }
}
