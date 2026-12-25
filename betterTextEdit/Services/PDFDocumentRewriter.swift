import Foundation

/// Writing a PDF out whole, which is the one thing the writer next door will
/// not do.
///
/// `PDFIncrementalWriter` appends: every original byte stays where it was, the
/// replaced objects go on the end, and a `/Prev` chain points back through
/// every revision the file has ever had. That is the right default and the
/// reason it is the default — it cannot lose the parts of a document nothing
/// here understands, and a failed save cannot corrupt the original, because the
/// original is a prefix of what was written.
///
/// This is the deliberate opposite, and the deliberate loss. Nothing survives
/// but what the trailer can still reach: the objects a later revision wrote
/// over, the decorations this app itself retired, the annotation somebody
/// deleted, whole earlier revisions of the document — none of it is copied, and
/// there is no `/Prev`, because afterwards there is no history for one to point
/// at. `PDFSpaceAudit` counts those bytes and calls them reclaimable. This is
/// what reclaims them.
///
/// It is also the floor the rest of Tier 4 stands on. Compressing, sanitizing,
/// truly redacting, merging and splitting are each this operation with the
/// object graph edited between the walk and the write, and not one of them is
/// expressible as a patch over bytes that have to stay where they are.
///
/// Four rules decide what comes out.
///
/// Reachability is read from the trailer rather than from the page tree, for
/// the reason the audit reads it there: `/Info` hangs off the trailer and off
/// nothing else, and a document's own metadata is not abandoned space.
///
/// Streams are copied byte for byte. Nothing here decodes, re-encodes or
/// recompresses anything — a filter this engine cannot undo is one it must
/// still be able to carry across, and a photograph re-encoded by a compaction
/// is a photograph nobody asked to have touched. The one exception is
/// `/Length`, which is made to say what the bytes in fact are.
///
/// Objects are renumbered densely from one and every generation goes out at
/// zero. A generation exists to tell an object apart from the one whose number
/// it reused after a deletion; a file written from scratch has deleted nothing,
/// so it has nothing to tell apart.
///
/// The cross-reference table is classic even where the source was indexed by a
/// stream. Two reasons, and neither is nostalgia: a classic table is read by
/// everything ever written where a cross-reference stream is PDF 1.5 and later,
/// and a rewrite is where a document's history goes — the last place to be
/// choosy about who can still open the result. It is also twenty bytes of plain
/// text per object that a person can read when a file comes out wrong, against
/// a compressed index of the one part of the file that must never be a byte
/// out.
///
/// What this is not is a way to make files smaller as a rule. It hands back the
/// waste, and it flattens object streams away — a container holding forty
/// dictionaries becomes forty plain objects, which for a file written by PDFKit
/// is very often a larger file than the one that went in. Packing them up again
/// is compression, and compression is a feature of its own standing on this
/// one.
///
/// A damaged cross-reference table, finally, is no reason to refuse — the other
/// way round from the incremental writer, and for the same reason. An update
/// appended to a table that is already wrong stacks a good section on a bad one;
/// a rewrite reads the objects through whatever `PDFFile` had to do to find
/// them and writes a table that is right, which is the only repair there is.
enum PDFDocumentRewriter {
    /// What's to become of a document's password.
    enum Protection: Equatable {
        /// The passwords it has, if it has any.
        case asItIs
        case none
        /// New ones. `user` opens it, and is empty for a document anyone can
        /// open; `owner` is needed to change it, or its protection.
        case new(user: String, owner: String, permissions: PDFSecurity.Permissions)
    }

    enum RewriteError: LocalizedError {
        case encrypted
        case noCatalog

        var errorDescription: String? {
            switch self {
            case .encrypted: "This PDF is encrypted."
            case .noCatalog: "This PDF’s trailer doesn’t name a document catalog."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .encrypted:
                "Every string and stream inside it is enciphered under a key that needs the password. "
                    + "Copying them into a new file without deciphering them first would produce a "
                    + "document that opens to nothing. Open it with its password, then try again."
            case .noCatalog:
                nil
            }
        }
    }

    // MARK: - Rewriting

    /// A complete new file holding everything the given one can still reach.
    ///
    /// The whole document is walked and held in memory on the way through,
    /// which is a cost the incremental path never pays and this one cannot
    /// avoid: an object's new number is not known until the walk that finds it
    /// has finished, and every reference to it has to be rewritten before any
    /// of them can be placed.
    ///
    /// Every object is deciphered on its way in, so what protects the result is
    /// whatever is put on it on its way out. That's the same protection unless
    /// `protection` says otherwise: a password that quietly went missing when a
    /// file was tidied up would be a poor sort of password.
    ///
    /// `packing` puts the small objects together in compressed streams, as PDF
    /// 1.5 and later can. It's what makes a file as small as it goes, at the
    /// cost of readers from before 2003.
    static func rewrite(_ file: PDFFile, protecting protection: Protection = .asItIs, packing: Bool = false) throws -> Data {
        // Rewriting an encrypted file without deciphering it first produces a
        // file that is corrupt rather than one that is refused: the strings and
        // streams would be copied as ciphertext under a trailer that no longer
        // carries the `/Encrypt` describing how to read them. Nothing about the
        // result would announce itself, which is what makes the refusal the
        // honest answer.
        guard !file.isEncrypted else { throw RewriteError.encrypted }

        let trailer = carried(from: file.trailer)
        let numbering = order(from: trailer, in: file)

        var map: [Int: Int] = [:]
        for (index, number) in numbering.enumerated() { map[number] = index + 1 }

        // A trailer that spells its catalog out inline rather than naming it is
        // not something a reader will follow, and one whose `/Root` the walk
        // never reached names an object the file does not have. Either way the
        // rewrite would produce a document with nothing in it.
        guard case let .reference(root, _)? = trailer["Root"], map[root] != nil else {
            throw RewriteError.noCatalog
        }

        let shield: (security: PDFSecurity, dictionary: [String: PDFValue])? = switch protection {
        case .none: nil
        case .asItIs: file.security.map { ($0, file.encryption) }
        case let .new(user, owner, permissions): PDFSecurity.protect(user: user, owner: owner, allowing: permissions)
        }

        let version = shield == nil || protection == .asItIs ? file.version : "2.0"
        if packing {
            let objects = numbering.map { (number: map[$0] ?? 0, value: renumbered(prepared(file.object($0)), by: map)) }
            return packed(objects, trailer: trailer.mapValues { renumbered($0, by: map) }, shield: shield, version: version)
        }

        var out = header(version: version)
        var offsets: [Int] = []
        for number in numbering {
            offsets.append(out.count)
            // No generation on any of them, here or in the table below.
            let renumber = map[number] ?? 0
            let value = renumbered(prepared(file.object(number)), by: map)
            out.append(PDFObjectWriter.indirectObject(
                number: renumber,
                value: shield?.security.enciphered(value, number: renumber, generation: 0) ?? value
            ))
        }

        var complete = trailer.mapValues { renumbered($0, by: map) }
        if let shield {
            offsets.append(out.count)
            out.append(PDFObjectWriter.indirectObject(number: offsets.count, value: .dictionary(shield.dictionary)))
            complete["Encrypt"] = .reference(number: offsets.count, generation: 0)
            identify(&complete)
        }
        complete["Size"] = .integer(offsets.count + 1)
        append(table: offsets, trailer: complete, to: &out)
        return out
    }

    // MARK: - The trailer the new file starts from

    /// Trailer entries that described where the *old* file's objects were, and
    /// which mean nothing over a table built from scratch.
    ///
    /// `/Prev` and `/XRefStm` point into a byte layout that no longer exists.
    /// `/Size` is recounted. The rest are there because a PDF 1.5 file's
    /// trailer *is* its cross-reference stream's dictionary — the `/Type
    /// /XRef`, the field widths, the index and the filter that stream was
    /// written under — and carrying any of them onto a classic table would
    /// describe a file that was never written.
    private static let discarded: Set<String> = [
        "Prev", "XRefStm", "Size", "Type", "W", "Index", "Filter", "DecodeParms", "Length", "Encrypt",
    ]

    private static func carried(from trailer: [String: PDFValue]) -> [String: PDFValue] {
        trailer.filter { !discarded.contains($0.key) && !$0.value.isNull }
    }

    /// Protection is defined in terms of the identifier, so a file that never
    /// had one gets one.
    private static func identify(_ trailer: inout [String: PDFValue]) {
        guard trailer["ID"] == nil else { return }
        let identifier = PDFValue.string(Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max) }))
        trailer["ID"] = .array([identifier, identifier])
    }

    // MARK: - Packed

    /// The same file with everything that isn't a stream gathered into streams,
    /// a couple of hundred at a time, and an index that is one too.
    private static func packed(
        _ objects: [(number: Int, value: PDFValue)], trailer: [String: PDFValue],
        shield: (security: PDFSecurity, dictionary: [String: PDFValue])?, version: String
    ) -> Data {
        var out = header(version: Double(version).map { $0 >= 1.5 } ?? false ? version : "1.5")
        /// Where each object is: at an offset, or at a place in another.
        var rows: [Int: (kind: UInt8, first: Int, second: Int)] = [0: (0, 0, 65535)]
        var next = objects.count + 1

        func write(_ value: PDFValue, as number: Int, enciphering: Bool = true) {
            rows[number] = (1, out.count, 0)
            let value = enciphering ? shield?.security.enciphered(value, number: number, generation: 0) ?? value : value
            out.append(PDFObjectWriter.indirectObject(number: number, value: value))
        }

        var small: [(number: Int, value: PDFValue)] = []
        // A protected document's catalog has to be where it can be read before
        // anything has been unlocked.
        let catalog = shield == nil ? nil : trailer["Root"]?.referenceValue?.number
        for object in objects {
            if object.value.streamValue == nil, object.number != catalog {
                small.append(object)
            } else {
                write(object.value, as: object.number)
            }
        }
        for start in stride(from: 0, to: small.count, by: 200) {
            let group = small[start ..< min(start + 200, small.count)]
            var index = Data(), body = Data()
            for (place, object) in group.enumerated() {
                index.append(Data("\(object.number) \(body.count) ".utf8))
                body.append(PDFObjectWriter.data(for: object.value))
                body.append(0x0A)
                // Enciphered with the stream they're in, and not again.
                rows[object.number] = (2, next, place)
            }
            write(.stream(PDFObjectWriter.stream(index + body, extra: [
                "Type": .name("ObjStm"), "N": .integer(group.count), "First": .integer(index.count),
            ])), as: next)
            next += 1
        }

        var entries = trailer
        if let shield {
            write(.dictionary(shield.dictionary), as: next, enciphering: false)
            entries["Encrypt"] = .reference(number: next, generation: 0)
            identify(&entries)
            next += 1
        }

        let start = out.count
        rows[next] = (1, start, 0)
        var table = Data(capacity: (next + 1) * 7)
        for number in 0 ... next {
            let row = rows[number] ?? (0, 0, 0)
            table.append(row.kind)
            for shift in [24, 16, 8, 0] { table.append(UInt8(truncatingIfNeeded: row.first >> shift)) }
            for shift in [8, 0] { table.append(UInt8(truncatingIfNeeded: row.second >> shift)) }
        }
        entries["Type"] = .name("XRef")
        entries["Size"] = .integer(next + 1)
        entries["W"] = .array([.integer(1), .integer(4), .integer(2)])
        out.append(PDFObjectWriter.indirectObject(number: next, value: .stream(PDFObjectWriter.stream(table, extra: entries))))
        out.append(Data("startxref\n\(start)\n%%EOF\n".utf8))
        return out
    }

    // MARK: - The graph

    /// Every object the trailer can still reach, in the order a walk from it
    /// meets them — which is the order they are numbered in.
    ///
    /// The order has to be a function of the graph and of nothing else, or one
    /// file would not rewrite to the same bytes twice. So an array is walked in
    /// its own order and a dictionary in sorted key order, never in whatever
    /// order the parser happened to hash its keys into.
    ///
    /// Breadth-first through a queue rather than by recursing: a page tree is
    /// shallow, but a chain of `/Next` annotations or an outline of a thousand
    /// entries is not, and a long document is not allowed to be a stack
    /// overflow.
    ///
    /// An object held inside an object stream needs nothing said about it here.
    /// `PDFFile` hands it back like any other, so the walk pulls it out of its
    /// container as an ordinary top-level object and the container — named by
    /// the cross-reference stream and by nothing that survives — is simply
    /// never reached.
    private static func order(from trailer: [String: PDFValue], in file: PDFFile) -> [Int] {
        var numbering: [Int] = []
        var seen: Set<Int> = []
        var found: [Int] = []
        var cursor = 0

        func enqueue(_ value: PDFValue) {
            found.removeAll(keepingCapacity: true)
            references(in: value, into: &found)
            for number in found where seen.insert(number).inserted {
                // A reference the file cannot answer names no object, so there
                // is nothing here to number. It goes out as `null` where it
                // stands instead — see `renumbered`.
                guard !file.object(number).isNull else { continue }
                numbering.append(number)
            }
        }

        enqueue(.dictionary(trailer))
        while cursor < numbering.count {
            let number = numbering[cursor]
            cursor += 1
            enqueue(prepared(file.object(number)))
        }
        return numbering
    }

    /// The object numbers one value names, in the order just described.
    ///
    /// A stream contributes its dictionary and not one byte of its data. What a
    /// content stream refers to it refers to by *name* — `/F1`, `/Im3`, the key
    /// the page's `/Resources` gave it — and those keys are the same in the new
    /// file as in the old, because nothing here renames a resource. The three
    /// characters `5 0 R` inside a stream of operators are three operands, and
    /// a walk that read them as a reference would drag an unrelated object into
    /// the file and a renumbering that rewrote them would break the page.
    private static func references(in value: PDFValue, into out: inout [Int], depth: Int = 0) {
        // The parser will not build anything nested deeper than this, so a
        // value that reaches it is a cycle rather than a document.
        guard depth < 96 else { return }

        switch value {
        case let .reference(number, _):
            out.append(number)
        case let .array(items):
            for item in items { references(in: item, into: &out, depth: depth + 1) }
        case let .dictionary(entries):
            for key in entries.keys.sorted() {
                references(in: entries[key] ?? .null, into: &out, depth: depth + 1)
            }
        case let .stream(stream):
            for key in stream.dictionary.keys.sorted() {
                references(in: stream.dictionary[key] ?? .null, into: &out, depth: depth + 1)
            }
        default:
            break
        }
    }

    /// An object as it will be written, before its references are renumbered.
    ///
    /// Only a stream needs anything doing to it, and only to its `/Length`. The
    /// bytes are copied exactly as they sat, so the length that describes them
    /// is the length they are — which fixes both of the ways a file gets that
    /// wrong, for free. A `/Length` written as an indirect reference becomes
    /// the integer it named, and the object that held the integer, referred to
    /// by nothing else, is not reached by the walk at all. A `/Length` that
    /// simply lied becomes what the parser had to find by looking for
    /// `endstream` instead.
    private static func prepared(_ value: PDFValue) -> PDFValue {
        guard case let .stream(stream) = value else { return value }
        var dictionary = stream.dictionary
        dictionary["Length"] = .integer(stream.raw.count)
        return .stream(PDFStream(dictionary: dictionary, raw: stream.raw))
    }

    // MARK: - Renumbering

    /// One object's value with every reference in it pointing into the new
    /// numbering.
    ///
    /// References in dictionaries and arrays, and nowhere else — a stream's
    /// data is carried through untouched for the reason `references(in:into:)`
    /// gives at length.
    ///
    /// A number the walk did not reach becomes a direct `null`. That is what
    /// the spec says a reference to a missing object means and what every
    /// reader already does with one, so writing it out that way loses nothing
    /// and leaves the new file with no reference in it that names nothing.
    private static func renumbered(_ value: PDFValue, by map: [Int: Int], depth: Int = 0) -> PDFValue {
        guard depth < 96 else { return .null }

        switch value {
        case let .reference(number, _):
            guard let renumber = map[number] else { return .null }
            return .reference(number: renumber, generation: 0)
        case let .array(items):
            return .array(items.map { renumbered($0, by: map, depth: depth + 1) })
        case let .dictionary(entries):
            return .dictionary(entries.mapValues { renumbered($0, by: map, depth: depth + 1) })
        case let .stream(stream):
            return .stream(PDFStream(
                dictionary: stream.dictionary.mapValues { renumbered($0, by: map, depth: depth + 1) },
                raw: stream.raw
            ))
        default:
            return value
        }
    }

    // MARK: - The file around the objects

    /// `%PDF-` and the version, and then a comment line of four bytes above 127.
    ///
    /// The binary marker is not decoration. It is what tells anything that
    /// moves the file around — a mail gateway, a client transferring in text
    /// mode — that this is not text to have its line endings translated, and a
    /// PDF whose second line is missing is one such a program will quietly
    /// corrupt.
    private static func header(version: String) -> Data {
        var out = Data("%PDF-\(stated(version))\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])
        return out
    }

    /// The version to write, which is the one the file already states wherever
    /// that is a version at all.
    ///
    /// A rewrite changes nothing about what a reader has to understand to open
    /// the document, so claiming a higher one overstates the file and claiming
    /// a lower one locks readers out of features that are still in it.
    private static func stated(_ version: String) -> String {
        let digits = Array(version.utf8)
        guard digits.count == 3, digits[0] >= 0x31, digits[0] <= 0x39,
              digits[1] == 0x2E, digits[2] >= 0x30, digits[2] <= 0x39
        else { return "1.7" }
        return version
    }

    private static func append(table offsets: [Int], trailer: [String: PDFValue], to out: inout Data) {
        let start = out.count
        out.append(contentsOf: Array("xref\n0 \(offsets.count + 1)\n".utf8))
        // Object zero heads the free list and is always present, at the one
        // generation that says its number can never be handed out again.
        out.append(contentsOf: Array("0000000000 65535 f \n".utf8))
        for offset in offsets {
            // Exactly twenty bytes per entry, end-of-line included. Readers
            // seek into this table by multiplying, so a byte out is fatal.
            out.append(contentsOf: Array(String(format: "%010d 00000 n \n", offset).utf8))
        }

        out.append(contentsOf: Array("trailer\n".utf8))
        out.append(PDFObjectWriter.data(for: .dictionary(trailer)))
        out.append(contentsOf: Array("\nstartxref\n\(start)\n%%EOF\n".utf8))
    }
}
