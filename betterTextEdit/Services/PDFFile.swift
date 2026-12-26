import Foundation

/// A PDF as a file rather than as a rendered document: its cross-reference
/// table, its objects, and the bytes each one is made of.
///
/// PDFKit already opens PDFs, and keeps doing so — this does not replace it.
/// What it adds is the half PDFKit does not expose: which object number holds a
/// page's content stream, and what that stream said before any filter ran.
/// Rewriting a page needs both, so the file is parsed here.
///
/// The parser is deliberately forgiving. Real PDFs have wrong `/Length` values,
/// offsets that ignore junk prepended to the file, and cross-reference tables
/// that point at nothing; every one of those is recoverable, and a document
/// editor that refuses a file every other reader opens is the one in the wrong.
/// Where recovery isn't possible the answer is `null`, never a guess.
final class PDFFile {
    enum ReadError: LocalizedError {
        case notAPDF
        case damaged(String)
        case encrypted

        var errorDescription: String? {
            switch self {
            case .notAPDF: "This file isn’t a PDF."
            case let .damaged(detail): "This PDF is damaged: \(detail)."
            case .encrypted: "This PDF is encrypted."
            }
        }
    }

    let bytes: [UInt8]

    /// The merged trailer, newest section winning.
    private(set) var trailer: [String: PDFValue] = [:]

    /// Where the newest cross-reference section starts, which is what an
    /// incremental update points its `/Prev` at.
    private(set) var startXref: Int?

    /// Whether the newest section was a cross-reference *stream* rather than a
    /// classic table. An update has to answer in the same form the file already
    /// speaks, or readers that only understand one of them lose the update.
    private(set) var usesCrossReferenceStreams = false

    private enum Entry {
        case offset(Int, generation: Int)
        case compressed(container: Int, index: Int)

        /// An object held inside an object stream is required to be generation
        /// zero: the stream's header is a list of numbers and offsets with
        /// nowhere to say otherwise.
        var generation: Int {
            switch self {
            case let .offset(_, generation): generation
            case .compressed: 0
            }
        }
    }

    private var entries: [Int: Entry] = [:]
    private var cache: [Int: PDFValue] = [:]
    private var inFlight: Set<Int> = []
    private var objectStreams: [Int: ObjectStream] = [:]
    /// Junk before `%PDF-` shifts every recorded offset by the same amount.
    private var headerOffset = 0

    /// Every `N G obj` in the file, found by looking rather than by being told.
    /// Built once, and only if the cross-reference table lets us down.
    private lazy var rescued: [Int: (offset: Int, generation: Int)] = scanForObjects()

    // MARK: - Opening

    /// `password` opens a protected file. One that needs a password and isn't
    /// given the right one still parses — its structure is in the clear — and
    /// says so through `isEncrypted`.
    convenience init(data: Data, password: String = "") throws {
        try self.init(data: data, password: password, security: nil)
    }

    /// Reads back a revision of a file that has already been unlocked, which
    /// is still under the same key.
    convenience init(revision data: Data, of file: PDFFile) throws {
        try self.init(data: data, password: "", security: file.security)
    }

    private init(data: Data, password: String, security known: PDFSecurity?) throws {
        bytes = [UInt8](data)
        guard bytes.count > 8,
              let header = PDFObjectParser.search(bytes, for: Array("%PDF-".utf8), from: 0),
              header < 4096
        else { throw ReadError.notAPDF }
        headerOffset = header

        loadCrossReferences()
        if trailer["Root"] == nil || entries.isEmpty { rebuild() }
        unlock(with: password, or: known)
        guard !catalog.isEmpty else { throw ReadError.damaged("no document catalog") }
    }

    private func unlock(with password: String, or known: PDFSecurity?) {
        guard let entry = trailer["Encrypt"] else { return }
        // The one object that is never enciphered, since it says how the
        // others are.
        encryptNumber = entry.referenceValue?.number
        var dictionary = (resolve(entry).dictionaryValue ?? [:]).mapValues { resolve($0) }
        dictionary["CF"] = dictionary["CF"]?.dictionaryValue.map { filters in
            .dictionary(filters.mapValues { filter in
                .dictionary((resolve(filter).dictionaryValue ?? [:]).mapValues { resolve($0) })
            })
        }
        let identifier = resolve(trailer["ID"]).asArray.first.flatMap { resolve($0).stringBytes } ?? Data()
        security = known ?? PDFSecurity.open(dictionary, identifier: identifier, password: password)
        // Whatever was read on the way here was read without the key.
        cache.removeAll()
        objectStreams.removeAll()
    }

    convenience init(contentsOf url: URL, password: String = "") throws {
        try self.init(data: try Data(contentsOf: url, options: [.mappedIfSafe]), password: password)
    }

    /// The protection the file is under, once it has been unlocked. Objects are
    /// deciphered as they're read, so nothing past this point sees any of it.
    private(set) var security: PDFSecurity?
    private var encryptNumber: Int?

    /// Whether the file is still locked: protected, and not by a password this
    /// was given. Every string and stream in it is ciphertext, so reading one
    /// here would produce nonsense and writing one would produce a corrupt file.
    var isEncrypted: Bool { trailer["Encrypt"] != nil && security == nil }

    var version: String {
        let prefix = Array("%PDF-".utf8)
        guard let start = PDFObjectParser.search(bytes, for: prefix, from: 0) else { return "1.4" }
        let from = start + prefix.count
        let to = min(from + 3, bytes.count)
        guard from < to else { return "1.4" }
        return String(decoding: bytes[from ..< to], as: UTF8.self)
    }

    /// The entry that says how the file is protected, as it stands in the file.
    var encryption: [String: PDFValue] {
        var entries = (resolve(trailer["Encrypt"]).dictionaryValue ?? [:]).mapValues { resolve($0) }
        entries["CF"] = entries["CF"]?.dictionaryValue.map { .dictionary($0.mapValues { resolve($0) }) }
        return entries
    }

    // MARK: - Objects

    /// Follows a reference to the object it names.
    ///
    /// The generation takes no part in the lookup, and must not: a
    /// cross-reference table gives an object number exactly one live
    /// definition, so within one file a number never has two generations to
    /// choose between. A reference whose generation disagrees names something
    /// deleted, and every reader in the world hands back the object that is
    /// actually there. Carrying the generation is a writing problem — see
    /// `generation(of:)` — not a reading one.
    func resolve(_ value: PDFValue?) -> PDFValue {
        guard let value else { return .null }
        guard case let .reference(number, _) = value else { return value }
        return object(number)
    }

    func object(_ number: Int) -> PDFValue {
        if let cached = cache[number] { return cached }
        // A reference cycle — an object whose /Length points back at itself, say.
        guard !inFlight.contains(number) else { return .null }
        inFlight.insert(number)
        defer { inFlight.remove(number) }

        var value = load(number)
        if value == nil, let found = rescued[number] {
            // The table sent us somewhere useless and the scan saved it. The
            // table is therefore not to be trusted for writing.
            isRepaired = true
            value = parseObject(at: found.offset, expecting: number)
        }
        let result = value ?? .null
        cache[number] = result
        return result
    }

    /// Runs a stream's filters. Nil means a filter this code does not undo —
    /// an image codec, or `Crypt` on an encrypted document.
    func decode(_ stream: PDFStream) -> Data? {
        PDFFilters.decode(stream) { self.resolve($0) }
    }

    var maximumObjectNumber: Int {
        max(entries.keys.max() ?? 0, (trailer["Size"]?.intValue ?? 1) - 1)
    }

    /// The generation the file's own cross-reference table gives an object.
    ///
    /// A reference names an object *and* a generation, so a replacement
    /// appended in an incremental update has to be written at the generation
    /// the original was written at. Put `7 0 obj` over a `7 2 obj` and every
    /// `7 2 R` already in the file walks straight past the replacement: the
    /// original survives and the edit is silently dead.
    ///
    /// Zero for a number the table does not list, which is exactly what an
    /// object being written for the first time wants.
    func generation(of number: Int) -> Int { entries[number]?.generation ?? 0 }

    /// Set when the cross-reference table had to be reconstructed by scanning.
    ///
    /// An incremental update points its `/Prev` at the table that was already
    /// there, so appending one to a file whose table is wrong preserves the
    /// wrongness and stacks a good section on top of a bad one. Such a file has
    /// to be written out whole instead.
    private(set) var isRepaired = false

    /// Looks at where the table says each object is, without reading any of
    /// them, so that a table that's wrong anywhere is known to be wrong now
    /// rather than at the first edit to land on it.
    func checkTable() {
        for (number, entry) in entries {
            guard !isRepaired, case let .offset(offset, _) = entry else { continue }
            let isThere = [offset, offset + headerOffset].contains { place in
                guard place >= 0, place < bytes.count else { return false }
                var lexer = PDFLexer(bytes, at: place)
                guard case .integer(number)? = lexer.next(), case .integer? = lexer.next() else { return false }
                return lexer.next() == .keyword("obj")
            }
            // Finding it the long way is what marks the file as mended.
            if !isThere { _ = object(number) }
        }
    }

    private func load(_ number: Int) -> PDFValue? {
        switch entries[number] {
        case let .offset(offset, _):
            return parseObject(at: offset, expecting: number)
                ?? parseObject(at: offset + headerOffset, expecting: number)
        case let .compressed(container, _):
            return objectFromStream(container: container, number: number)
        case nil:
            return nil
        }
    }

    /// Parses `N G obj … endobj`, but only if the object found is the one asked
    /// for. A stale offset that lands on a different object is worse than no
    /// offset at all.
    private func parseObject(at offset: Int, expecting number: Int) -> PDFValue? {
        guard offset >= 0, offset < bytes.count else { return nil }
        var parser = PDFObjectParser(bytes, at: offset)
        parser.resolveLength = { [weak self] in self?.resolve($0).intValue }

        guard case let .integer(found)? = parser.lexer.next(), found == number,
              case let .integer(generation)? = parser.lexer.next(),
              case let .keyword(word)? = parser.lexer.next(), word == "obj"
        else { return nil }
        let value = parser.parseValue() ?? .null
        guard let security, number != encryptNumber else { return value }
        return security.deciphered(value, number: number, generation: generation)
    }

    // MARK: Objects inside object streams

    private struct ObjectStream {
        var bytes: [UInt8]
        var offsets: [Int: Int]
    }

    private func objectFromStream(container: Int, number: Int) -> PDFValue? {
        guard let stream = objectStream(container) , let offset = stream.offsets[number] else { return nil }
        var parser = PDFObjectParser(stream.bytes, at: offset)
        return parser.parseValue() ?? .null
    }

    private func objectStream(_ container: Int) -> ObjectStream? {
        if let cached = objectStreams[container] { return cached }
        guard let stream = object(container).streamValue, let decoded = decode(stream) else { return nil }

        let count = resolve(stream.dictionary["N"]).intValue ?? 0
        let first = resolve(stream.dictionary["First"]).intValue ?? 0
        let body = [UInt8](decoded)

        // The header is `objnum offset` pairs, all of them before /First.
        var lexer = PDFLexer(body)
        var offsets: [Int: Int] = [:]
        for _ in 0 ..< max(0, count) {
            guard case let .integer(number)? = lexer.next(),
                  case let .integer(offset)? = lexer.next(),
                  first + offset < body.count
            else { break }
            offsets[number] = first + offset
        }

        let result = ObjectStream(bytes: body, offsets: offsets)
        objectStreams[container] = result
        return result
    }

    // MARK: - Cross-reference table

    private struct Section {
        var entries: [Int: Entry] = [:]
        var trailer: [String: PDFValue] = [:]
        var isStream = false
    }

    private func loadCrossReferences() {
        guard let start = findStartXref() else { return }
        startXref = start

        var pending = [start]
        var seen = Set<Int>()
        var visits = 0
        var isFirst = true

        while let offset = pending.popLast(), visits < 512 {
            visits += 1
            guard seen.insert(offset).inserted else { continue }
            guard let section = readSection(at: offset) else { continue }
            if isFirst {
                usesCrossReferenceStreams = section.isStream
                isFirst = false
            }

            // Newest wins: sections are walked newest first, so anything
            // already known stays.
            for (number, entry) in section.entries where entries[number] == nil {
                entries[number] = entry
            }
            for (key, value) in section.trailer where trailer[key] == nil {
                trailer[key] = value
            }

            // /Prev goes on first so it comes off last: in a hybrid file the
            // /XRefStm supplements the classic table it sits in, and has to be
            // read before the older section that table points back to.
            if let previous = section.trailer["Prev"]?.intValue { pending.append(previous) }
            if let hybrid = section.trailer["XRefStm"]?.intValue { pending.append(hybrid) }
        }
    }

    private func findStartXref() -> Int? {
        let needle = Array("startxref".utf8)
        guard bytes.count > needle.count,
              let found = PDFObjectParser.searchBackwards(bytes, for: needle, from: bytes.count - needle.count)
        else { return nil }
        var lexer = PDFLexer(bytes, at: found + needle.count)
        guard case let .integer(offset)? = lexer.next(), offset >= 0 else { return nil }
        return offset < bytes.count ? offset : offset + headerOffset
    }

    private func readSection(at offset: Int) -> Section? {
        guard offset >= 0, offset < bytes.count else { return nil }
        var lexer = PDFLexer(bytes, at: offset)
        if case let .keyword(word)? = lexer.next(), word == "xref" {
            return readClassicTable(from: lexer.index)
        }
        return readCrossReferenceStream(at: offset)
    }

    private func readClassicTable(from index: Int) -> Section? {
        var lexer = PDFLexer(bytes, at: index)
        var section = Section()

        rows: while true {
            let save = lexer.index
            guard let token = lexer.next() else { break }
            switch token {
            case let .integer(first):
                guard case let .integer(count)? = lexer.next(), count >= 0, count < 5_000_000 else { break rows }
                for row in 0 ..< count {
                    guard case let .integer(offset)? = lexer.next(),
                          case let .integer(generation)? = lexer.next(),
                          case let .keyword(kind)? = lexer.next()
                    else { break rows }
                    guard kind == "n" else { continue } // "f" is a free slot
                    let number = first + row
                    if section.entries[number] == nil {
                        section.entries[number] = .offset(offset, generation: generation)
                    }
                }
            case .keyword("trailer"):
                var parser = PDFObjectParser(bytes, at: lexer.index)
                section.trailer = parser.parseValue()?.dictionaryValue ?? [:]
                return section
            default:
                lexer.seek(to: save)
                break rows
            }
        }
        return section
    }

    /// Reads a PDF 1.5 cross-reference stream.
    ///
    /// Its `/Length` cannot be resolved yet — that would need the very table
    /// being read — so the parser falls back to finding `endstream`, which is
    /// exactly the case that fallback exists for.
    private func readCrossReferenceStream(at offset: Int) -> Section? {
        var parser = PDFObjectParser(bytes, at: offset)
        guard case .integer? = parser.lexer.next(),
              case .integer? = parser.lexer.next(),
              case let .keyword(word)? = parser.lexer.next(), word == "obj",
              let stream = parser.parseValue()?.streamValue,
              let decoded = PDFFilters.decode(stream, resolve: { $0 })
        else { return nil }

        let widths = (stream.dictionary["W"]?.arrayValue ?? []).compactMap(\.intValue)
        guard widths.count >= 3 else { return nil }
        let rowLength = widths.reduce(0, +)
        guard rowLength > 0 else { return nil }

        let ranges: [Int]
        if let declared = stream.dictionary["Index"]?.arrayValue {
            ranges = declared.compactMap(\.intValue)
        } else {
            ranges = [0, stream.dictionary["Size"]?.intValue ?? 0]
        }

        let data = [UInt8](decoded)
        var section = Section(trailer: stream.dictionary, isStream: true)
        var cursor = 0
        var pair = 0

        while pair + 1 < ranges.count {
            let first = ranges[pair], count = ranges[pair + 1]
            pair += 2
            guard count >= 0 else { break }
            for row in 0 ..< count {
                guard cursor + rowLength <= data.count else { break }
                var fields = [Int](repeating: 0, count: widths.count)
                var position = cursor
                for (slot, width) in widths.enumerated() {
                    var value = 0
                    for _ in 0 ..< width {
                        value = value << 8 | Int(data[position])
                        position += 1
                    }
                    fields[slot] = value
                }
                cursor += rowLength

                // A zero-width first field means every row is type 1.
                let type = widths[0] == 0 ? 1 : fields[0]
                let number = first + row
                guard section.entries[number] == nil else { continue }
                // The third field is read differently either side of this:
                // a generation for an object that sits in the file, an index
                // within the container for one that sits in a stream.
                switch type {
                case 1: section.entries[number] = .offset(fields[1], generation: fields[2])
                case 2: section.entries[number] = .compressed(container: fields[1], index: fields[2])
                default: break // 0 — a free slot
                }
            }
        }
        return section
    }

    // MARK: - Rebuilding a broken file

    /// Indexes every `N G obj` in the file by looking for it.
    ///
    /// This is the net under a cross-reference table that has stopped agreeing
    /// with the file — a truncated download, a bad incremental update, a writer
    /// that recorded its offsets wrong. It works because PDF objects announce
    /// their own numbers, so only the map to them was ever lost. Acrobat calls
    /// the same move "rebuilding the document".
    private func scanForObjects() -> [Int: (offset: Int, generation: Int)] {
        var found: [Int: (offset: Int, generation: Int)] = [:]
        let needle = Array("obj".utf8)
        var index = 0

        while let hit = PDFObjectParser.search(bytes, for: needle, from: index) {
            index = hit + needle.count
            // A standalone keyword, not the tail of "endobj".
            guard hit >= 1, !PDFLexer.isRegular(bytes[hit - 1]) || bytes[hit - 1] == 0x20 else { continue }
            guard hit + 3 >= bytes.count || !PDFLexer.isRegular(bytes[hit + 3]) else { continue }

            var probe = hit - 1
            func skipSpace() { while probe >= 0, PDFLexer.isWhitespace(bytes[probe]) { probe -= 1 } }
            func readDigits() -> Int? {
                let end = probe
                while probe >= 0, bytes[probe] >= 0x30, bytes[probe] <= 0x39 { probe -= 1 }
                guard probe < end else { return nil }
                return Int(String(decoding: bytes[(probe + 1) ... end], as: UTF8.self))
            }

            skipSpace()
            guard let generation = readDigits() else { continue }
            skipSpace()
            guard let number = readDigits() else { continue }
            // Later definitions win — an incremental update appends its
            // replacements after the objects they replace.
            found[number] = (offset: probe + 1, generation: generation)
        }
        return found
    }

    private func rebuild() {
        isRepaired = true
        for (number, found) in rescued where entries[number] == nil {
            entries[number] = .offset(found.offset, generation: found.generation)
        }
        cache.removeAll()

        guard trailer["Root"] == nil else { return }
        // No usable trailer either. The catalog is the one object that names
        // itself, so it can be found without one.
        for number in rescued.keys.sorted() {
            if object(number).dictionaryValue?["Type"]?.nameValue == "Catalog" {
                trailer["Root"] = .reference(number: number, generation: generation(of: number))
                break
            }
        }
        cache.removeAll()
    }

    // MARK: - Signatures

    /// What in a file says it has been digitally signed.
    ///
    /// A digital signature is a hash of the file's bytes under a certificate,
    /// and it breaks the moment a byte moves — which an incremental update
    /// does not do to the bytes it appends to, but does to the promise: a
    /// signed document says "these bytes, and nothing after them", and Acrobat
    /// shows a revision appended after the signature as a document altered
    /// since it was signed. So the file has to be asked before anything is
    /// written into it, and this is the asking.
    enum Signature: Equatable {
        /// A signature field holding a signature: `/FT /Sig` with a `/V` that
        /// carries the byte range it covers or the signature itself.
        case field(name: String)
        /// A certifying signature, which the catalog's `/Perms /DocMDP` names:
        /// the author's own signature, with a statement of what may change
        /// after it — and Acrobat refuses to edit a certified document at all.
        case certified
        /// The form's `/SigFlags` say the document holds signatures and a
        /// signature field says it holds something, without either spelling a
        /// signature this reader recognises.
        case flagged
    }

    /// The first sign the file gives of being signed, or nil for a file that
    /// gives none.
    ///
    /// `/SigFlags` alone is not one. Bit 1 says the form *contains* signature
    /// fields, and every fillable form with a line to sign on says so while
    /// still waiting for the signature; blocking those would block the forms
    /// people most need to fill in. The flag counts only over a signature
    /// field that holds a value, or in a form with no fields left to check it
    /// against.
    private(set) lazy var signature: Signature? = detectSignature()

    private func detectSignature() -> Signature? {
        if resolve(catalog["Perms"]).dictionaryValue?["DocMDP"] != nil { return .certified }

        let form = resolve(catalog["AcroForm"]).dictionaryValue ?? [:]
        let flagged = (resolve(form["SigFlags"]).intValue ?? 0) & 1 != 0
        let roots = resolve(form["Fields"]).asArray
        if roots.isEmpty { return flagged ? .flagged : nil }

        var seen = Set<Int>()
        var valued = false
        var found: Signature?
        func walk(_ node: PDFValue, type: String?, name: String, depth: Int) {
            guard found == nil, depth < 32 else { return }
            if let number = node.referenceValue?.number, !seen.insert(number).inserted { return }
            guard let dictionary = resolve(node).dictionaryValue, !dictionary.isEmpty else { return }

            // `/FT` and `/T` inherit down the field tree exactly as they do for
            // reading the form, and a signature field built by a real tool
            // states its type on the parent and nothing on the widget.
            let type = resolve(dictionary["FT"]).nameValue ?? type
            let partial = resolve(dictionary["T"]).stringBytes.map(PDFMetadata.string(from:)) ?? ""
            let qualified = partial.isEmpty ? name : (name.isEmpty ? partial : "\(name).\(partial)")

            if type == "Sig", let value = dictionary["V"], !value.isNull {
                valued = true
                if let signature = resolve(value).dictionaryValue,
                   signature["ByteRange"] != nil || signature["Contents"] != nil {
                    found = .field(name: qualified)
                    return
                }
            }
            for kid in resolve(dictionary["Kids"]).asArray {
                walk(kid, type: type, name: qualified, depth: depth + 1)
            }
        }
        for root in roots { walk(root, type: nil, name: "", depth: 0) }

        if let found { return found }
        return flagged && valued ? .flagged : nil
    }

    // MARK: - Pages

    var catalog: [String: PDFValue] { resolve(trailer["Root"]).dictionaryValue ?? [:] }

    /// The pages in order, as the references that name them — references rather
    /// than dictionaries, because the writer needs the object numbers.
    private(set) lazy var pageReferences: [PDFValue] = collectPages()

    var pageCount: Int { pageReferences.count }

    func pageReference(at index: Int) -> PDFValue? {
        pageReferences.indices.contains(index) ? pageReferences[index] : nil
    }

    private func collectPages() -> [PDFValue] {
        var out: [PDFValue] = []
        var seen = Set<Int>()

        func walk(_ node: PDFValue, depth: Int) {
            guard depth < 64, out.count < 50_000 else { return }
            if case let .reference(number, _) = node, !seen.insert(number).inserted { return }

            let dictionary = resolve(node).dictionaryValue ?? [:]
            let kids = resolve(dictionary["Kids"] ?? .null).arrayValue
            if dictionary["Type"]?.nameValue == "Page" || kids == nil {
                guard !dictionary.isEmpty else { return }
                out.append(node)
                return
            }
            for kid in kids ?? [] { walk(kid, depth: depth + 1) }
        }

        walk(catalog["Pages"] ?? .null, depth: 0)

        // A catalog with no usable page tree still has pages somewhere.
        if out.isEmpty {
            for number in rescued.keys.sorted()
                where object(number).dictionaryValue?["Type"]?.nameValue == "Page" {
                out.append(.reference(number: number, generation: generation(of: number)))
            }
        }
        return out
    }

    /// Reads an attribute a page is allowed to inherit — `/Resources`,
    /// `/MediaBox`, `/CropBox`, and `/Rotate` may all sit on an ancestor
    /// `/Pages` node instead of the page itself.
    func inherited(_ key: String, forPage page: PDFValue) -> PDFValue {
        resolve(inheritedAsWritten(key, forPage: page))
    }

    /// The same attribute exactly as it was written, which is not always a
    /// value: a `/Resources` is very often an indirect reference, and the whole
    /// resource graph hangs off it.
    ///
    /// That distinction only matters to a writer. Copying an inherited
    /// attribute down onto a page — which is what has to happen before the page
    /// can be moved somewhere that no longer inherits it — has to copy the
    /// reference and not what it resolves to, or one page's worth of fonts and
    /// images is written out again for every page that moved.
    ///
    /// Nil where nothing in the page's ancestry states it at all, which is the
    /// case a caller has to have its own answer for.
    func inheritedAsWritten(_ key: String, forPage page: PDFValue) -> PDFValue? {
        var node = resolve(page).dictionaryValue
        var depth = 0
        while let current = node, depth < 64 {
            if let value = current[key], !value.isNull { return value }
            node = resolve(current["Parent"] ?? .null).dictionaryValue
            depth += 1
        }
        return nil
    }

    func mediaBox(forPage page: PDFValue) -> CGRect {
        let box = inherited("MediaBox", forPage: page).asArray.compactMap { resolve($0).doubleValue }
        guard box.count == 4 else { return CGRect(x: 0, y: 0, width: 612, height: 792) }
        // The corners are in no guaranteed order.
        let x = min(box[0], box[2]), y = min(box[1], box[3])
        return CGRect(x: x, y: y, width: abs(box[2] - box[0]), height: abs(box[3] - box[1]))
    }

    /// The box a reader actually shows, which is the one a page's margins mean
    /// anything against. Most files state none, and then the whole media box is
    /// what is shown.
    func cropBox(forPage page: PDFValue) -> CGRect {
        let media = mediaBox(forPage: page)
        let box = inherited("CropBox", forPage: page).asArray.compactMap { resolve($0).doubleValue }
        guard box.count == 4 else { return media }
        let x = min(box[0], box[2]), y = min(box[1], box[3])
        // A crop box is only ever a window onto the media box, and a file is
        // free to state one that reaches past it.
        let visible = CGRect(
            x: x, y: y, width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
        ).intersection(media)
        return visible.isNull || visible.isEmpty ? media : visible
    }

    /// A page's content stream, decoded and joined.
    ///
    /// `/Contents` may be an array, and the pieces are not required to break on
    /// operator boundaries — a `BT` can end one and its `Tf` begin the next — so
    /// they are concatenated and treated as the single stream they represent.
    func contentBytes(forPage page: PDFValue) -> Data? {
        var out = Data()
        for piece in resolve(resolve(page).dictionaryValue?["Contents"] ?? .null).asArray {
            guard let stream = resolve(piece).streamValue, let data = decode(stream) else { continue }
            out.append(data)
            out.append(0x0A)
        }
        return out.isEmpty ? nil : out
    }

    /// The object numbers of a page's content streams, in order — which is what
    /// an edit has to write back to.
    func contentStreamNumbers(forPage page: PDFValue) -> [Int] {
        let contents = resolve(page).dictionaryValue?["Contents"] ?? .null
        if case let .reference(number, _) = contents {
            // The reference may name an array of further references.
            if let array = object(number).arrayValue {
                return array.compactMap { $0.referenceValue?.number }
            }
            return [number]
        }
        return contents.asArray.compactMap { $0.referenceValue?.number }
    }
}
