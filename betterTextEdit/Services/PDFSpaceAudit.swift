import Foundation

/// Where a PDF's bytes have actually gone.
///
/// A file that grew from 200 KB to 4 MB says nothing about why. A PDF records
/// its own length and nothing about its own shape: there is no index of images,
/// no total for the fonts, and no record at all of the space an edit left
/// behind. Every reader shows the size; none of them shows what it is made of.
///
/// So the shape is worked out from the bytes. Every `N G obj` is found by
/// scanning for it, its extent runs from its own number to the `endobj` that
/// closes it, and whatever is left over between objects — the header, the
/// cross-reference tables, the trailers, the whitespace — is binned as the
/// overhead it is. Nothing is sampled and nothing is skipped: the bins add up
/// to the file's own length exactly, which is the one property that makes an
/// audit worth reading. A report with slack in it is a report that has quietly
/// stopped looking somewhere.
///
/// Three rules decide the answers, and a different reading of any of them would
/// give different numbers.
///
/// The live definition of an object number is the last one written. That is
/// what an incremental update means — a replacement is appended after the
/// object it replaces, and readers follow the newest — so every earlier copy is
/// space a previous revision is holding on to, and is binned as that rather
/// than as whatever it used to be.
///
/// An object held inside an object stream has no extent of its own. Its bytes
/// are somewhere inside a compressed container shared with a hundred others,
/// and no byte of the file belongs to it alone. The container is therefore
/// binned whole, and the sheet says so rather than offering a breakdown it
/// cannot honestly have.
///
/// Reachability is read from the trailer rather than from the page tree. An
/// object no chain of references reaches is shown by no reader and needed by
/// none — a decoration this app itself retired, an annotation somebody deleted
/// — and it is counted as the abandoned space it is rather than folded back
/// into the bin it was written for.
///
/// The revisions are measured across all of that rather than binned beside it.
/// The bytes an update appended are already counted as the images, fonts and
/// structure they hold, and a slice for them as well would put slack into the
/// one number that must not have any.
enum PDFSpaceAudit {
    // MARK: - What a file is made of

    /// What a byte of the file turned out to be.
    enum Bin: String, CaseIterable, Identifiable {
        case images
        case fonts
        case content
        case structure
        /// Objects a later revision wrote over. Still in the file, reachable by
        /// nothing, and the reason an edited PDF is larger than the sum of what
        /// it shows.
        case superseded
        /// Objects that were never replaced and are named by nothing either.
        case unreferenced
        /// Cross-reference tables, trailers, and the syntax between objects.
        case overhead

        var id: String { rawValue }

        var title: String {
            switch self {
            case .images: "Images"
            case .fonts: "Embedded fonts"
            case .content: "Page content"
            case .structure: "Structure & metadata"
            case .superseded: "Replaced by later revisions"
            case .unreferenced: "Unreferenced objects"
            case .overhead: "Cross-references & syntax"
            }
        }
    }

    /// One object, as a line under its bin.
    struct Item: Identifiable, Equatable {
        /// The object number — the only name a great many objects have.
        var number: Int
        /// Where its definition begins, which is what tells two copies of one
        /// number apart.
        var offset: Int
        var bytes: Int
        /// What the file says it is: an image's pixels and the filter it is
        /// stored under, a font's own name, how many objects a container holds.
        /// Nil where the file says nothing worth repeating.
        var detail: String?
        /// The pages that draw it, counting from zero. Empty where none do,
        /// which for an image means it is reached from somewhere other than a
        /// page's own resources — an annotation's appearance, most often.
        var pages: [Int] = []

        var id: Int { offset }
    }

    struct Group: Identifiable {
        var bin: Bin
        var bytes: Int
        /// How many objects landed in it. Zero is possible and not a mistake:
        /// the overhead a file carries between its objects is in no object.
        var count: Int
        /// The largest of them, largest first — and not all of them, because a
        /// file with nine thousand objects has a list nobody reads.
        var items: [Item]

        var id: Bin { bin }
    }

    struct Report {
        /// The file's own length, which the bins add up to exactly.
        var total: Int
        /// The bins that hold anything, largest first.
        var groups: [Group]
        /// How many times the file has been written: the original, and one for
        /// every incremental update appended to it.
        var revisions: Int
        /// What those updates cost, as bytes past the end of the original
        /// revision. Zero for a file that has only ever been written once.
        ///
        /// Measured across the bins rather than as one of them — an update's
        /// bytes are already counted as whatever they hold.
        var appended: Int
        /// What a compaction could hand back: the objects a later revision
        /// replaced, plus the ones nothing refers to. Both are space the file is
        /// carrying and no reader will ever look at.
        var reclaimable: Int
        /// How many object streams the file holds, and how many objects they
        /// hold between them — the fine print under a breakdown that cannot see
        /// inside them.
        var containers: Int
        var contained: Int

        func group(_ bin: Bin) -> Group? { groups.first { $0.bin == bin } }

        func bytes(of bin: Bin) -> Int { group(bin)?.bytes ?? 0 }

        func count(of bin: Bin) -> Int { group(bin)?.count ?? 0 }
    }

    /// The most items a bin lists.
    private static let listed = 20

    // MARK: - Auditing one file

    static func audit(_ file: PDFFile) -> Report {
        let objects = physical(in: file)

        // The last definition of a number is the live one, so anything earlier
        // is a previous revision's copy.
        var live: [Int: Int] = [:]
        for (index, object) in objects.enumerated() { live[object.number] = index }

        // An object the scan did not find is one held inside an object stream,
        // and the file's own table is the only thing that reaches it.
        func resolved(_ number: Int) -> PDFValue {
            if let index = live[number] { return objects[index].value }
            return file.object(number)
        }

        let reached = reachable(from: file.trailer, resolving: resolved)
        let fonts = fontObjects(objects, live: live)
        let content = contentObjects(in: file)
        let drawn = imageObjects(in: file)

        var totals: [Bin: Int] = [:]
        var counts: [Bin: Int] = [:]
        var listing: [Bin: [Item]] = [:]
        var containers = 0
        var contained = 0
        var accounted = 0

        for (index, object) in objects.enumerated() {
            accounted += object.range.count
            let dictionary = object.value.dictionaryValue ?? [:]
            let type = dictionary["Type"]?.nameValue
            let subtype = dictionary["Subtype"]?.nameValue
            var detail: String?
            var pages: [Int] = []

            let bin: Bin
            if live[object.number] != index {
                bin = .superseded
            } else if type == "XRef" {
                // The cross-reference table, which in a PDF 1.5 file happens to
                // be written as an object. It indexes the document rather than
                // being part of it.
                bin = .overhead
            } else if type == "ObjStm" {
                let held = file.resolve(dictionary["N"] ?? .null).intValue ?? 0
                containers += 1
                contained += held
                detail = "\(held) objects inside"
                bin = .structure
            } else if !reached.contains(object.number) {
                bin = .unreferenced
            } else if object.isStream, subtype == "Image" {
                detail = describe(image: dictionary, in: file)
                pages = drawn[object.number] ?? []
                bin = .images
            } else if let name = fonts[object.number] {
                detail = name.isEmpty ? nil : name
                bin = .fonts
            } else if let on = content[object.number] {
                pages = on
                bin = .content
            } else if object.isStream, subtype == "Form" {
                // A form XObject is drawn text and graphics like a page's own
                // stream, and is counted with it.
                bin = .content
            } else {
                bin = .structure
            }

            totals[bin, default: 0] += object.range.count
            counts[bin, default: 0] += 1
            listing[bin, default: []].append(Item(
                number: object.number, offset: object.range.lowerBound,
                bytes: object.range.count, detail: detail, pages: pages
            ))
        }

        // Every byte no object claimed. This is what makes the report add up:
        // whatever the scan did not account for is stated rather than lost.
        totals[.overhead, default: 0] += max(0, file.bytes.count - accounted)

        let ends = revisionEnds(in: file.bytes, objects: objects)
        return Report(
            total: file.bytes.count,
            groups: groups(totals: totals, counts: counts, listing: listing),
            revisions: max(1, ends.count),
            appended: ends.count > 1 ? max(0, file.bytes.count - ends[0]) : 0,
            reclaimable: (totals[.superseded] ?? 0) + (totals[.unreferenced] ?? 0),
            containers: containers,
            contained: contained
        )
    }

    private static func groups(
        totals: [Bin: Int], counts: [Bin: Int], listing: [Bin: [Item]]
    ) -> [Group] {
        Bin.allCases.compactMap { bin -> Group? in
            let bytes = totals[bin] ?? 0
            guard bytes > 0 else { return nil }
            let items = (listing[bin] ?? []).sorted {
                $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.offset < $1.offset
            }
            return Group(
                bin: bin, bytes: bytes, count: counts[bin] ?? 0,
                items: Array(items.prefix(listed))
            )
        }
        // Largest first, and ties broken by the order the bins are declared in
        // so that two runs over one file put the rows in the same order.
        .sorted { left, right in
            guard left.bytes == right.bytes else { return left.bytes > right.bytes }
            return rank(left.bin) < rank(right.bin)
        }
    }

    private static func rank(_ bin: Bin) -> Int {
        Bin.allCases.firstIndex(of: bin) ?? 0
    }

    // MARK: - Every object the file physically holds

    /// One `N G obj … endobj` as the file holds it.
    private struct Physical {
        var number: Int
        var range: Range<Int>
        /// The object's value — but a stream's *dictionary* rather than the
        /// stream, because the bytes hold no references and keeping them would
        /// be the whole file over again in memory.
        var value: PDFValue
        var isStream: Bool
    }

    private static func physical(in file: PDFFile) -> [Physical] {
        let bytes = file.bytes
        var out: [Physical] = []
        var cursor = 0

        for start in starts(in: bytes) where start >= cursor {
            var parser = PDFObjectParser(bytes, at: start)
            parser.resolveLength = { file.resolve($0).intValue }

            guard case let .integer(number)? = parser.lexer.next(), number >= 0,
                  case .integer? = parser.lexer.next(),
                  case let .keyword(word)? = parser.lexer.next(), word == "obj"
            else { continue }

            let value = parser.parseValue() ?? .null
            var end = parser.lexer.index
            // The keyword that closes the object belongs to it. The line break
            // after it does not — that is syntax between objects, and syntax is
            // overhead.
            if case let .keyword(closing)? = parser.lexer.next(), closing == "endobj" {
                end = parser.lexer.index
            }
            guard end > start else { continue }

            if let stream = value.streamValue {
                out.append(Physical(
                    number: number, range: start ..< end,
                    value: .dictionary(stream.dictionary), isStream: true
                ))
            } else {
                out.append(Physical(number: number, range: start ..< end, value: value, isStream: false))
            }
            cursor = end
        }
        return out
    }

    /// Every `N G obj` in the file, by where its number begins.
    ///
    /// The same scan `PDFFile` runs to rescue a broken cross-reference table,
    /// kept differently: that one remembers the last definition of each number,
    /// because that is the one a reader would use. This one has to see them all
    /// — an object a later revision replaced is still in the file, and its
    /// bytes are exactly what is being counted.
    ///
    /// A hit inside another object's stream data is a coincidence rather than
    /// an object, and is dropped by the caller: an object cannot begin inside
    /// one that has not ended.
    private static func starts(in bytes: [UInt8]) -> [Int] {
        var out: [Int] = []
        let needle = Array("obj".utf8)
        var index = 0

        while let hit = PDFObjectParser.search(bytes, for: needle, from: index) {
            index = hit + needle.count
            // A standalone keyword, not the tail of "endobj".
            guard hit >= 1, !PDFLexer.isRegular(bytes[hit - 1]) else { continue }
            guard hit + 3 >= bytes.count || !PDFLexer.isRegular(bytes[hit + 3]) else { continue }

            var probe = hit - 1
            skipWhitespace(&probe, in: bytes)
            guard skipDigits(&probe, in: bytes) else { continue }
            skipWhitespace(&probe, in: bytes)
            guard skipDigits(&probe, in: bytes) else { continue }
            out.append(probe + 1)
        }
        return out
    }

    private static func skipWhitespace(_ probe: inout Int, in bytes: [UInt8]) {
        while probe >= 0, PDFLexer.isWhitespace(bytes[probe]) { probe -= 1 }
    }

    /// Walks back over a run of digits, answering whether there was one.
    private static func skipDigits(_ probe: inout Int, in bytes: [UInt8]) -> Bool {
        let end = probe
        while probe >= 0, bytes[probe] >= 0x30, bytes[probe] <= 0x39 { probe -= 1 }
        return probe < end
    }

    // MARK: - What the trailer reaches

    /// Every object number some chain of references reaches from the trailer.
    ///
    /// From the trailer rather than from the catalog, because the trailer is
    /// what a reader starts at: `/Info` hangs off it and nothing else, and a
    /// document's metadata is not abandoned space.
    private static func reachable(
        from trailer: [String: PDFValue], resolving object: (Int) -> PDFValue
    ) -> Set<Int> {
        var reached: Set<Int> = []
        var pending = Array(trailer.values)
        var visits = 0

        while let value = pending.popLast(), visits < 4_000_000 {
            visits += 1
            switch value {
            case let .reference(number, _):
                guard reached.insert(number).inserted else { continue }
                pending.append(object(number))
            case let .array(items):
                pending.append(contentsOf: items)
            case let .dictionary(entries):
                pending.append(contentsOf: entries.values)
            case let .stream(stream):
                pending.append(contentsOf: stream.dictionary.values)
            default:
                break
            }
        }
        return reached
    }

    // MARK: - What each object is for

    /// The keys a font hangs the rest of itself off.
    ///
    /// `/Encoding` is in the list and is very often a bare name instead — only
    /// a reference is followed, so `/WinAnsiEncoding` contributes nothing and
    /// a `/Differences` table contributes itself.
    private static let fontKeys = [
        "FontFile", "FontFile2", "FontFile3", "ToUnicode", "CIDSet", "CIDToGIDMap", "Encoding",
    ]

    /// The objects the document's fonts are made of, and what to call each one.
    ///
    /// A font program states no `/Type` of its own — it is a stream of bytes
    /// with a length and nothing else to go on — so it is found the only way
    /// there is, through the descriptor that names it. Which is also where its
    /// name comes from: `/FontFile2` is not what anybody calls a typeface.
    private static func fontObjects(_ objects: [Physical], live: [Int: Int]) -> [Int: String] {
        var out: [Int: String] = [:]

        for index in live.values.sorted() {
            let object = objects[index]
            let dictionary = object.value.dictionaryValue ?? [:]
            let type = dictionary["Type"]?.nameValue
            guard type == "Font" || type == "FontDescriptor" else { continue }

            let name = dictionary["BaseFont"]?.nameValue ?? dictionary["FontName"]?.nameValue ?? ""
            out[object.number] = name
            for key in fontKeys {
                guard case let .reference(number, _)? = dictionary[key] else { continue }
                out[number] = name
            }
        }
        return out
    }

    /// The streams the pages draw, and which pages draw them.
    ///
    /// Through `PDFFile`'s own reading of `/Contents`, so an array of pieces
    /// counts as the several streams it is and a page shared between two page
    /// objects is credited to both.
    private static func contentObjects(in file: PDFFile) -> [Int: [Int]] {
        var out: [Int: [Int]] = [:]
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            for number in file.contentStreamNumbers(forPage: page)
                where !(out[number]?.contains(index) ?? false) {
                out[number, default: []].append(index)
            }
        }
        return out
    }

    /// The image XObjects each page draws.
    ///
    /// Through the resources rather than by looking for image dictionaries,
    /// because the question a reader asks about a picture is which page it is
    /// on. Form XObjects are walked into for the same reason: a figure is very
    /// often a form with the image inside it, and stopping at the form would
    /// report a page's largest image as belonging to no page at all.
    private static func imageObjects(in file: PDFFile) -> [Int: [Int]] {
        var out: [Int: [Int]] = [:]

        func walk(_ resources: [String: PDFValue], page: Int, depth: Int, seen: inout Set<Int>) {
            guard depth < 8 else { return }
            let xobjects = file.resolve(resources["XObject"] ?? .null).dictionaryValue ?? [:]

            for entry in xobjects.values {
                guard case let .reference(number, _) = entry, seen.insert(number).inserted
                else { continue }
                let dictionary = file.resolve(entry).dictionaryValue ?? [:]

                switch dictionary["Subtype"]?.nameValue {
                case "Image":
                    out[number, default: []].append(page)
                    // A soft mask is an image of its own, drawn wherever the
                    // image that carries it is drawn.
                    for key in ["SMask", "Mask"] {
                        guard case let .reference(mask, _)? = dictionary[key],
                              seen.insert(mask).inserted
                        else { continue }
                        out[mask, default: []].append(page)
                    }
                case "Form":
                    walk(
                        file.resolve(dictionary["Resources"] ?? .null).dictionaryValue ?? [:],
                        page: page, depth: depth + 1, seen: &seen
                    )
                default:
                    break
                }
            }
        }

        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            var seen: Set<Int> = []
            walk(
                file.inherited("Resources", forPage: page).dictionaryValue ?? [:],
                page: index, depth: 0, seen: &seen
            )
        }
        return out
    }

    /// An image stated the way somebody would ask about one: how many pixels,
    /// and what it is stored as.
    private static func describe(image dictionary: [String: PDFValue], in file: PDFFile) -> String? {
        var pieces: [String] = []
        if let width = file.resolve(dictionary["Width"] ?? .null).intValue,
           let height = file.resolve(dictionary["Height"] ?? .null).intValue {
            pieces.append("\(width) × \(height)")
        }
        let filters = file.resolve(dictionary["Filter"] ?? .null).asArray
            .compactMap { file.resolve($0).nameValue }
        if !filters.isEmpty { pieces.append(filters.joined(separator: ", ")) }
        return pieces.isEmpty ? nil : pieces.joined(separator: ", ")
    }

    // MARK: - How many times the file has been written

    /// Where each revision of the file ends, in the order they were written.
    ///
    /// A revision ends at `startxref`, so they are counted by finding those.
    /// Two of them are not revisions and are dropped. One inside an object is
    /// a coincidence in somebody's data rather than the end of anything, which
    /// is why the extents are already known before this runs. The other is the
    /// `startxref 0` a linearized file carries near its front: the format
    /// requires that zero precisely because the marker points at nothing, and
    /// counting it would report every downloaded PDF as an edited one.
    private static func revisionEnds(in bytes: [UInt8], objects: [Physical]) -> [Int] {
        var out: [Int] = []
        let needle = Array("startxref".utf8)
        let eof = Array("%%EOF".utf8)
        var index = 0

        while let hit = PDFObjectParser.search(bytes, for: needle, from: index) {
            index = hit + needle.count
            guard !objects.contains(where: { $0.range.contains(hit) }) else { continue }

            var lexer = PDFLexer(bytes, at: index)
            guard case let .integer(offset)? = lexer.next(), offset > 0 else { continue }

            var end = lexer.index
            // The marker the revision actually ends with, where there is one —
            // and only when it follows immediately, so that a file missing its
            // own `%%EOF` ends at the offset rather than at the next
            // revision's.
            if let found = PDFObjectParser.search(bytes, for: eof, from: end), found - end < 4 {
                end = found + eof.count
                if end < bytes.count, bytes[end] == 0x0D { end += 1 }
                if end < bytes.count, bytes[end] == 0x0A { end += 1 }
            }
            out.append(end)
        }
        return out
    }
}
