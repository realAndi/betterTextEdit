import CryptoKit
import Foundation

/// Saves changes to a PDF by appending them, not by rewriting it.
///
/// An incremental update leaves every original byte where it was and adds the
/// replaced objects, a cross-reference section covering just those, and a
/// trailer whose `/Prev` points back at the section that was there before.
/// Readers follow the chain backwards and see the new objects shadowing the old.
///
/// Two things recommend it over writing a fresh file. It cannot lose anything
/// — outlines, tagging, embedded attachments, optional content, the parts of a
/// PDF nothing here understands are still sitting in the bytes underneath,
/// untouched. And a failed save cannot corrupt the original, because the
/// original is a prefix of what gets written.
///
/// It is also, not incidentally, how Acrobat saves.
struct PDFIncrementalWriter {
    let file: PDFFile

    /// Objects to replace or add, by number.
    private(set) var updates: [Int: PDFValue] = [:]

    /// Trailer entries the appended section states for itself.
    ///
    /// The trailer is carried forward from the file rather than built, so an
    /// entry the file never had — `/Info` on a document that carries no
    /// metadata — has nowhere else to come from.
    private(set) var trailerEntries: [String: PDFValue] = [:]

    private var nextNumber: Int

    /// Where a written object landed, and the generation it went out at.
    ///
    /// A replaced object keeps the generation the file gave it, because that
    /// is half of what every reference to it names; only an object the file
    /// never had is generation zero. The number travels in both the object's
    /// own header and its row in the appended cross-reference section, and the
    /// two disagreeing is a file no reader can make sense of.
    private struct Placement {
        var offset: Int
        var generation: Int
    }

    enum WriteError: LocalizedError {
        case repaired
        case encrypted
        case nothingToWrite

        var errorDescription: String? {
            switch self {
            case .repaired:
                "This PDF’s cross-reference table is damaged."
            case .encrypted:
                "This PDF is encrypted."
            case .nothingToWrite:
                "There are no changes to save."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .repaired:
                "betterTextEdit can still read it, but saving changes into it would build on the damage. Export a copy instead."
            case .encrypted:
                "Remove the password in Preview, then open it again."
            case .nothingToWrite:
                nil
            }
        }
    }

    init(file: PDFFile) {
        self.file = file
        nextNumber = file.maximumObjectNumber + 1
    }

    /// Claims a number for an object that isn't in the file yet.
    mutating func allocate() -> Int {
        defer { nextNumber += 1 }
        return nextNumber
    }

    mutating func set(_ number: Int, to value: PDFValue) {
        updates[number] = value
    }

    mutating func set(trailer key: String, to value: PDFValue) {
        trailerEntries[key] = value
    }

    mutating func add(_ value: PDFValue) -> PDFValue {
        let number = allocate()
        updates[number] = value
        // A number no revision of this file has used before, so generation
        // zero is not an assumption but the definition.
        return .reference(number: number, generation: 0)
    }

    var hasChanges: Bool { !updates.isEmpty }

    // MARK: - The document as this leaves it

    /// Follows a reference to what it will name once this is written, which
    /// for an object this has replaced isn't what the file says.
    func current(_ value: PDFValue) -> PDFValue {
        guard case let .reference(number, _) = value else { return value }
        return updates[number] ?? file.object(number)
    }

    var catalog: [String: PDFValue] {
        current(trailerEntries["Root"] ?? file.trailer["Root"] ?? .null).dictionaryValue ?? [:]
    }

    mutating func updateCatalog(_ change: (inout [String: PDFValue]) -> Void) {
        var catalog = self.catalog
        change(&catalog)
        if let number = (trailerEntries["Root"] ?? file.trailer["Root"])?.referenceValue?.number {
            set(number, to: .dictionary(catalog))
        } else {
            set(trailer: "Root", to: add(.dictionary(catalog)))
        }
    }

    /// Replaces a dictionary the catalog holds — in the object it's in, if it
    /// has one of its own, so whatever else names that object agrees.
    mutating func updateCatalog(entry: String, to dictionary: [String: PDFValue]) {
        if let number = catalog[entry]?.referenceValue?.number {
            set(number, to: .dictionary(dictionary))
        } else {
            let value = add(.dictionary(dictionary))
            updateCatalog { $0[entry] = value }
        }
    }

    // MARK: - Writing

    /// Builds the revision as of now.
    func build() throws -> Data {
        try build(at: Date())
    }

    /// Builds the revision as of a stated moment, which is what `/ModDate` and
    /// the second half of `/ID` are made from. Stated rather than read so that
    /// a test can say what time it is.
    func build(at date: Date) throws -> Data {
        guard !file.isEncrypted else { throw WriteError.encrypted }
        guard !file.isRepaired else { throw WriteError.repaired }
        guard !updates.isEmpty else { throw WriteError.nothingToWrite }

        var updates = self.updates
        var trailerEntries = self.trailerEntries
        dateRevision(date, updates: &updates, trailerEntries: &trailerEntries)

        var out = Data(file.bytes)
        // The appended section has to start on its own line whatever the
        // original ended with.
        if out.last != 0x0A, out.last != 0x0D { out.append(0x0A) }

        var placements: [Int: Placement] = [:]
        for number in updates.keys.sorted() {
            let generation = file.generation(of: number)
            placements[number] = Placement(offset: out.count, generation: generation)
            // A revision of a protected file goes out under the same key as the
            // rest of it.
            let value = updates[number] ?? .null
            out.append(PDFObjectWriter.indirectObject(
                number: number, generation: generation,
                value: file.security?.enciphered(value, number: number, generation: generation) ?? value
            ))
        }

        var trailer = file.trailer
        for (key, value) in trailerEntries { trailer[key] = value }
        // Only meaningful to the section that declared it; carrying it forward
        // would point readers at a hybrid table that no longer describes the file.
        trailer.removeValue(forKey: "XRefStm")
        trailer.removeValue(forKey: "Length")
        if let previous = file.startXref { trailer["Prev"] = .integer(previous) }
        trailer["ID"] = identifier(after: trailer["ID"], length: out.count, at: date)

        if file.usesCrossReferenceStreams {
            appendCrossReferenceStream(to: &out, placements: placements, trailer: trailer)
        } else {
            appendClassicTable(to: &out, placements: placements, trailer: trailer)
        }
        return out
    }

    // MARK: - What every revision says about itself

    /// Dates the revision in the file's own `/Info`, where the file has one.
    ///
    /// `/ModDate` is when the document last changed, and an appended revision
    /// is a change. Acrobat restamps it on every save, and a file whose
    /// `/ModDate` still names the day it was made after a paragraph was
    /// retyped is a file that lies about itself to every reader, indexer and
    /// document-management system that asks. Read through the update in
    /// progress, so a properties edit in the same revision keeps the entries
    /// it wrote and gains the date beside them.
    ///
    /// A file with no `/Info` at all is left without one. It never said when
    /// it was made either, and inventing a dictionary to date a save is more
    /// than the save was asked for; the properties editor makes one the moment
    /// somebody gives the document a title, and every revision after that is
    /// dated.
    private func dateRevision(
        _ date: Date, updates: inout [Int: PDFValue], trailerEntries: inout [String: PDFValue]
    ) {
        let stamp = PDFValue.string(Data(PDFDecorationWriter.stamp(date).utf8))
        switch trailerEntries["Info"] ?? file.trailer["Info"] {
        case let .reference(number, _)?:
            // A dictionary and nothing else: an `/Info` that names a stream or
            // an array is not one this understands, and writing over it would
            // throw away whatever it really is.
            guard case var .dictionary(info) = updates[number] ?? file.object(number) else { return }
            info["ModDate"] = stamp
            updates[number] = .dictionary(info)

        case var .dictionary(info)?:
            // Written into the trailer directly, which is against the spec and
            // out there anyway. The trailer is carried forward entry by entry,
            // so the dated copy goes back where the undated one was.
            info["ModDate"] = stamp
            trailerEntries["Info"] = .dictionary(info)

        default:
            return
        }
    }

    /// The file identifier the revision goes out under.
    ///
    /// `/ID` is two strings: the first fixed when the file was made, the
    /// second changed every time it is. Together they are how Acrobat, a
    /// document-management system and a signature validator tell two
    /// revisions of one document apart — and two revisions sharing both halves
    /// are two different files each claiming to be the other. The second half
    /// is a digest, as ISO 32000-1 §14.4 suggests, of what was there before,
    /// how long the file has become and when: none of which two saves share.
    ///
    /// A file that never had one gets one now, both halves the same, which is
    /// what a first revision looks like.
    private func identifier(after previous: PDFValue?, length: Int, at date: Date) -> PDFValue {
        let existing = file.resolve(previous).asArray.compactMap { file.resolve($0).stringBytes }
        var digest = Insecure.MD5()
        for half in existing { digest.update(data: half) }
        digest.update(data: Data("\(length) \(date.timeIntervalSince1970)".utf8))
        let fresh = Data(digest.finalize())
        return .array([.string(existing.first ?? fresh), .string(fresh)])
    }

    /// Groups object numbers into the consecutive runs an xref section wants.
    private func subsections(_ numbers: [Int]) -> [[Int]] {
        var groups: [[Int]] = []
        for number in numbers.sorted() {
            if var last = groups.last, let end = last.last, number == end + 1 {
                last.append(number)
                groups[groups.count - 1] = last
            } else {
                groups.append([number])
            }
        }
        return groups
    }

    private func appendClassicTable(
        to out: inout Data, placements: [Int: Placement], trailer: [String: PDFValue]
    ) {
        let start = out.count
        out.append(contentsOf: Array("xref\n".utf8))

        for group in subsections(Array(placements.keys)) {
            out.append(contentsOf: Array("\(group[0]) \(group.count)\n".utf8))
            for number in group {
                let placement = placements[number] ?? Placement(offset: 0, generation: 0)
                // Exactly twenty bytes per entry, end-of-line included. Readers
                // seek into this table by multiplying, so a byte out is fatal.
                let entry = String(
                    format: "%010d %05d n \n", placement.offset, placement.generation
                )
                out.append(contentsOf: Array(entry.utf8))
            }
        }

        var complete = trailer
        // One more than the highest object number in the *file*, which is not
        // one more than the highest in this update: a reader that takes /Size
        // at its word treats every object at or above it as free, and after an
        // update that replaced one low-numbered object that is most of the
        // document.
        complete["Size"] = .integer(max(placements.keys.max() ?? 0, file.maximumObjectNumber) + 1)
        out.append(contentsOf: Array("trailer\n".utf8))
        out.append(PDFObjectWriter.data(for: .dictionary(complete)))
        out.append(contentsOf: Array("\nstartxref\n\(start)\n%%EOF\n".utf8))
    }

    /// Writes the PDF 1.5 form of the same thing.
    ///
    /// A file that already speaks in cross-reference streams has to be answered
    /// in kind: its `/Prev` chain is made of them, and a classic table appended
    /// to it describes a file that no longer exists.
    private func appendCrossReferenceStream(
        to out: inout Data, placements: [Int: Placement], trailer: [String: PDFValue]
    ) {
        // The stream is itself an object, and has to appear in its own table.
        // Its number has to be free in the file rather than merely above what
        // this update happens to have written: an update that replaced nothing
        // but objects the file already had — a page turned, a tree reordered —
        // would otherwise land the table on top of one of them, and the file
        // goes on opening with the loss inside it.
        var all = placements
        let number = max((all.keys.max() ?? 0) + 1, nextNumber)
        let start = out.count
        all[number] = Placement(offset: start, generation: 0)

        let widths = [1, 4, 2]
        var rows = Data()
        var index: [PDFValue] = []
        for group in subsections(Array(all.keys)) {
            index.append(.integer(group[0]))
            index.append(.integer(group.count))
            for object in group {
                let placement = all[object] ?? Placement(offset: 0, generation: 0)
                rows.append(1) // in use, at an offset
                rows.append(UInt8(truncatingIfNeeded: placement.offset >> 24))
                rows.append(UInt8(truncatingIfNeeded: placement.offset >> 16))
                rows.append(UInt8(truncatingIfNeeded: placement.offset >> 8))
                rows.append(UInt8(truncatingIfNeeded: placement.offset))
                // The last field of a type-1 row is the generation, which is
                // the same number the object's own header carries.
                rows.append(UInt8(truncatingIfNeeded: placement.generation >> 8))
                rows.append(UInt8(truncatingIfNeeded: placement.generation))
            }
        }

        var dictionary = trailer
        dictionary["Type"] = .name("XRef")
        dictionary["Size"] = .integer(number + 1)
        dictionary["Index"] = .array(index)
        dictionary["W"] = .array(widths.map { .integer($0) })
        // Predictors would only pay off on a much longer table than an update
        // produces, and every byte of one is a byte that can be got wrong.
        dictionary.removeValue(forKey: "DecodeParms")
        dictionary.removeValue(forKey: "Filter")

        let stream = PDFObjectWriter.stream(rows, extra: dictionary)
        out.append(PDFObjectWriter.indirectObject(number: number, value: .stream(stream)))
        out.append(contentsOf: Array("startxref\n\(start)\n%%EOF\n".utf8))
    }
}
