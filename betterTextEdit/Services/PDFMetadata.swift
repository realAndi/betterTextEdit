import Foundation

/// What a PDF says about itself: the `/Info` dictionary its trailer points at.
///
/// None of it is on the page. The `/Title` here is what a reader's window bar
/// and a search index show, not the words printed at the top of page one, and
/// in most files ever made the two disagree.
///
/// Four entries describe the document, and those are the ones worth letting
/// anyone change. `/Creator` and `/Producer` describe the programs the bytes
/// came through — the one the document was authored in, and the one that wrote
/// the PDF — so editing them would have the file claim a history it doesn't
/// have.
struct PDFMetadata: Equatable {
    var title = ""
    var author = ""
    var subject = ""
    var keywords = ""

    var creator = ""
    var producer = ""
    var created: Stamp?
    var modified: Stamp?

    /// A date as the file spells it, and the reading of it where that works.
    ///
    /// The form is `D:YYYYMMDDHHmmSS` with an offset after it, and every field
    /// past the year is optional — which is the half writers get right. The
    /// offset is the half they don't: a bare `Z`, a missing minute, an
    /// apostrophe where the spec asks for two. A stamp that won't parse is
    /// still worth showing, so the text is kept beside the date rather than in
    /// place of it.
    struct Stamp: Equatable {
        var date: Date?
        var text: String
    }

    /// The entries an edit writes. Everything else in `/Info` — the two it
    /// won't touch, the dates, `/Trapped`, whatever else the writer left there
    /// — is carried through exactly as it stands.
    private var editable: [String: String] {
        ["Title": title, "Author": author, "Subject": subject, "Keywords": keywords]
    }

    init() {}

    // MARK: - Reading

    init(file: PDFFile) {
        let info = file.resolve(file.trailer["Info"]).dictionaryValue ?? [:]
        func text(_ key: String) -> String {
            guard let bytes = file.resolve(info[key]).stringBytes else { return "" }
            return Self.string(from: bytes)
        }

        title = text("Title")
        author = text("Author")
        subject = text("Subject")
        keywords = text("Keywords")
        creator = text("Creator")
        producer = text("Producer")
        created = Self.stamp(text("CreationDate"))
        modified = Self.stamp(text("ModDate"))
    }

    /// The same dictionary as PDFKit hands it back, for a file the engine can't
    /// read: an encrypted document's strings are ciphertext to everything here,
    /// and PDFKit has already decrypted them to open it.
    ///
    /// Keyed by the PDF's own names, which is what `PDFDocumentAttribute`
    /// wraps, so nothing about this needs PDFKit itself.
    init(attributes: [AnyHashable: Any]?) {
        let attributes = attributes ?? [:]
        func text(_ key: String) -> String {
            switch attributes[key] {
            case let value as String: value
            // Keywords arrive as a list, which is PDFKit's reading of one
            // separated string rather than anything the file spelled.
            case let values as [String]: values.joined(separator: ", ")
            default: ""
            }
        }

        title = text("Title")
        author = text("Author")
        subject = text("Subject")
        keywords = text("Keywords")
        creator = text("Creator")
        producer = text("Producer")
        // Parsed by PDFKit, so there is no spelling left to fall back on.
        created = (attributes["CreationDate"] as? Date).map { Stamp(date: $0, text: "") }
        modified = (attributes["ModDate"] as? Date).map { Stamp(date: $0, text: "") }
    }

    // MARK: - Writing

    /// Writes these entries into the file's `/Info`, and into the XMP packet
    /// beside it where the file carries one, and hands back the bytes that
    /// result.
    ///
    /// An incremental update like any other, so the original is still a prefix
    /// of what comes back. Two objects change at most: the `/Info` dictionary,
    /// and the `/Metadata` stream the catalog names — because a document from
    /// Word, InDesign or Acrobat says its title twice, once in each, and
    /// Acrobat's own Document Properties reads the XMP first. A file whose
    /// `/Info` was changed and whose packet was not goes on showing the old
    /// title in Acrobat, in Finder's preview and in every search index, which
    /// is a title that was not changed at all.
    ///
    /// `/CreationDate` goes back exactly as it came. `/ModDate` does not: the
    /// writer dates every revision it appends, this one included, the way
    /// Acrobat does.
    func write(into file: PDFFile, at date: Date = Date()) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        let existing = file.trailer["Info"]

        var info: [String: PDFValue] = [:]
        var number: Int?
        // Anything but a dictionary there is not an `/Info` this understands,
        // and replacing the object would throw away whatever it really is.
        if case let .dictionary(found) = file.resolve(existing) {
            info = found
            number = existing?.referenceValue?.number
        }

        for (key, value) in editable {
            // An emptied field is the entry gone rather than an entry saying
            // nothing: a `/Title ()` is a title, and the file would go on
            // claiming one.
            info[key] = value.isEmpty ? nil : PDFValue.string(Self.bytes(for: value))
        }

        if let number {
            writer.set(number, to: .dictionary(info))
        } else {
            // A file with no `/Info` at all, or one naming it directly rather
            // than by reference. Either way the trailer has to be told the
            // number of the object this makes.
            let reference = writer.add(.dictionary(info))
            writer.set(trailer: "Info", to: reference)
        }

        PDFXMPPacket.write(xmpProperties(at: date), in: file, into: &writer)
        return try writer.build(at: date)
    }

    /// The XMP spellings of what `/Info` is being told.
    ///
    /// The four editable entries go across whatever they say, an emptied one
    /// as a property removed. The two that describe the file's history go
    /// across only where `/Info` states them, since nothing here edits them
    /// and a packet is not to be told about a producer the dictionary never
    /// named. The two dates are the moment of this write: XMP keeps the date
    /// the document changed and the date its metadata did as separate
    /// properties, and this is both.
    private func xmpProperties(at date: Date) -> [PDFXMPPacket.Property] {
        var out: [PDFXMPPacket.Property] = [
            .init(namespace: .dc, name: "title", form: .alternatives, value: title),
            .init(namespace: .dc, name: "creator", form: .sequence, value: author),
            .init(namespace: .dc, name: "description", form: .alternatives, value: subject),
            .init(namespace: .pdf, name: "Keywords", form: .text, value: keywords),
            .init(namespace: .xmp, name: "ModifyDate", form: .text, value: Self.xmpDate(date)),
            .init(namespace: .xmp, name: "MetadataDate", form: .text, value: Self.xmpDate(date)),
        ]
        if !creator.isEmpty {
            out.append(.init(namespace: .xmp, name: "CreatorTool", form: .text, value: creator))
        }
        if !producer.isEmpty {
            out.append(.init(namespace: .pdf, name: "Producer", form: .text, value: producer))
        }
        return out
    }

    // MARK: - Text strings

    /// Reads a PDF text string, which a file spells one of three ways.
    ///
    /// A byte-order mark says which of the two Unicode forms it is. Without
    /// one it is PDFDocEncoding, which is Latin-1 apart from the two runs
    /// below.
    static func string(from data: Data) -> String {
        let bytes = [UInt8](data)
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) ?? ""
        }
        // PDF 2.0's third spelling, which a Latin-1 reading would show as three
        // characters of punctuation before the text.
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return String(decoding: bytes.dropFirst(3), as: UTF8.self)
        }

        var out = ""
        for byte in bytes {
            guard let scalar = scalar(forDocByte: byte) else { continue }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Spells a string as a PDF text string: PDFDocEncoding where every
    /// character of it has a byte, UTF-16BE behind a byte-order mark where one
    /// doesn't.
    ///
    /// The set that counts as encodable is deliberately the range PDFDocEncoding
    /// and Latin-1 agree on. Reaching for the rest — the ligatures, the accents,
    /// the euro at a code no other encoding puts it at — would save a byte a
    /// character in a dictionary nobody measures, in exchange for the one class
    /// of bug that shows up as someone else's name spelled wrong.
    static func bytes(for text: String) -> Data {
        var out = Data()
        for scalar in text.unicodeScalars {
            guard isDocEncodable(scalar) else { return utf16(text) }
            out.append(UInt8(scalar.value))
        }
        return out
    }

    private static func isDocEncodable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20 ... 0x7E: true
        // 0xAD is Latin-1's soft hyphen and PDFDocEncoding's nothing at all.
        case 0xA1 ... 0xFF: scalar.value != 0xAD
        default: false
        }
    }

    private static func utf16(_ text: String) -> Data {
        var out = Data([0xFE, 0xFF])
        for unit in text.utf16 {
            out.append(UInt8(truncatingIfNeeded: unit >> 8))
            out.append(UInt8(truncatingIfNeeded: unit))
        }
        return out
    }

    /// Eight accents down among the control codes, where Latin-1 has nothing
    /// printable at all.
    private static let accents: [UInt32] = [
        0x02D8, 0x02C7, 0x02C6, 0x02D9, 0x02DD, 0x02DB, 0x02DA, 0x02DC,
    ]

    /// The punctuation and ligatures from 0x80 to the euro at 0xA0 — the other
    /// run where PDFDocEncoding parts company with Latin-1, and where it also
    /// parts company with CP1252, which orders the same characters differently.
    /// A zero is a code that stands for nothing.
    private static let punctuation: [UInt32] = [
        0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044,
        0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018,
        0x2019, 0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160,
        0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0, 0x20AC,
    ]

    private static func scalar(forDocByte byte: UInt8) -> Unicode.Scalar? {
        switch byte {
        case 0x18 ... 0x1F:
            return Unicode.Scalar(accents[Int(byte) - 0x18])
        case 0x80 ... 0xA0:
            let value = punctuation[Int(byte) - 0x80]
            return value == 0 ? nil : Unicode.Scalar(value)
        // Codes the encoding leaves undefined. In a title they are a writer's
        // mistake, not a character anything could show.
        case 0x00 ... 0x08, 0x0B, 0x0E ... 0x17, 0x7F:
            return nil
        // The rest is Latin-1, whose code points are their own byte values.
        default:
            return Unicode.Scalar(UInt32(byte))
        }
    }

    // MARK: - Dates

    private static func stamp(_ text: String) -> Stamp? {
        text.isEmpty ? nil : Stamp(date: date(from: text), text: text)
    }

    /// Reads `D:YYYYMMDDHHmmSS` and whatever offset follows it.
    ///
    /// Only the year is required, of the date and by this: a stamp that names a
    /// year and stops is one every reader shows, so refusing it here would put
    /// "not a date" beside something plainly readable.
    static func date(from text: String) -> Date? {
        var rest = text[...]
        if rest.hasPrefix("D:") { rest = rest.dropFirst(2) }
        let digits = Array(rest.prefix(while: \.isNumber))
        guard digits.count >= 4, let year = Int(String(digits.prefix(4))) else { return nil }

        func field(at start: Int, missing: Int) -> Int {
            guard digits.count >= start + 2,
                  let read = Int(String(digits[start ..< start + 2]))
            else { return missing }
            return read
        }

        var components = DateComponents()
        components.year = year
        components.month = field(at: 4, missing: 1)
        components.day = field(at: 6, missing: 1)
        components.hour = field(at: 8, missing: 0)
        components.minute = field(at: 10, missing: 0)
        components.second = field(at: 12, missing: 0)
        // No offset means local time, which is the one reading of a stamp that
        // nothing can check and that changes with where it is read.
        components.timeZone = zone(from: rest.dropFirst(digits.count))
        return Calendar(identifier: .gregorian).date(from: components)
    }

    private static func zone(from text: Substring) -> TimeZone? {
        guard let sign = text.first else { return nil }
        if sign == "Z" { return TimeZone(secondsFromGMT: 0) }
        guard sign == "+" || sign == "-" else { return nil }

        // The hour and the minute are separated by an apostrophe the writer may
        // have left out, doubled, or replaced with a colon.
        let parts = text.dropFirst().split(whereSeparator: { !$0.isNumber })
        guard let hours = parts.first.flatMap({ Int($0.prefix(2)) }) else { return nil }
        let minutes = parts.dropFirst().first.flatMap { Int($0.prefix(2)) } ?? 0
        return TimeZone(secondsFromGMT: (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1))
    }

    /// A date the way XMP states one: `YYYY-MM-DDThh:mm:ss+hh:mm`, the ISO
    /// 8601 form with the offset spelled out rather than a `Z`, which is what
    /// Acrobat writes and what lets a reader show the hour the document was
    /// saved at rather than the hour it was in Greenwich.
    static func xmpDate(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func pad(_ value: Int?, _ width: Int) -> String { String(format: "%0\(width)d", value ?? 0) }

        let offset = zone.secondsFromGMT(for: date)
        let minutes = abs(offset) / 60
        return "\(pad(parts.year, 4))-\(pad(parts.month, 2))-\(pad(parts.day, 2))"
            + "T\(pad(parts.hour, 2)):\(pad(parts.minute, 2)):\(pad(parts.second, 2))"
            + "\(offset < 0 ? "-" : "+")\(pad(minutes / 60, 2)):\(pad(minutes % 60, 2))"
    }
}

/// The XMP packet a catalog's `/Metadata` names: the document's properties
/// said a second time, in XML, for the readers that prefer that spelling.
///
/// Only the handful of properties that mirror `/Info` are touched, and
/// everything else in the packet — the document's history, its identifiers,
/// a PDF/A or PDF/X claim, whatever a designer's tools left there — is kept
/// exactly as it stood. The packet is parsed rather than patched as text,
/// because a property may be spelled as an element or as an attribute, may
/// sit on any of several `rdf:Description` blocks, and may carry a prefix
/// other than the customary one; the one thing that is stable is the
/// namespace, and that is what everything here is looked up by.
enum PDFXMPPacket {
    /// The vocabularies the mirrored properties come from.
    enum Namespace {
        case dc, xmp, pdf

        var uri: String {
            switch self {
            case .dc: "http://purl.org/dc/elements/1.1/"
            case .xmp: "http://ns.adobe.com/xap/1.0/"
            case .pdf: "http://ns.adobe.com/pdf/1.3/"
            }
        }

        /// The prefix to declare where the packet does not already have one
        /// for the vocabulary. A packet that spells `dc` some other way keeps
        /// its own spelling; this is only for a description that never named
        /// the namespace at all.
        var customaryPrefix: String {
            switch self {
            case .dc: "dc"
            case .xmp: "xmp"
            case .pdf: "pdf"
            }
        }
    }

    /// How a property's value is structured, which XMP fixes per property.
    enum Form {
        /// A plain string.
        case text
        /// One string per language, of which a default is written:
        /// `dc:title` and `dc:description` are these.
        case alternatives
        /// An ordered list, of which one entry is written: `dc:creator`.
        case sequence
    }

    struct Property {
        let namespace: Namespace
        let name: String
        let form: Form
        /// Empty to remove the property rather than to state it as nothing,
        /// the same rule `/Info` follows.
        let value: String
    }

    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"

    /// Rewrites the catalog's `/Metadata` stream with these properties set,
    /// where there is one and it can be read.
    ///
    /// Nothing is written where the file has no packet, and nothing is
    /// refused where it has one this cannot parse: the `/Info` edit stands on
    /// its own, and a packet nothing here understands is left as it was
    /// rather than replaced with one it does. Written back uncompressed
    /// whatever it arrived as, which is how every XMP packet is meant to be
    /// stored — so that a tool can find it by scanning the bytes — and how
    /// PDF/A requires it.
    static func write(_ properties: [Property], in file: PDFFile, into writer: inout PDFIncrementalWriter) {
        guard case let .reference(number, _)? = file.catalog["Metadata"],
              let stream = file.object(number).streamValue,
              let packet = file.decode(stream),
              let rewritten = rewritten(packet, setting: properties)
        else { return }

        var dictionary = stream.dictionary
        dictionary["Type"] = .name("Metadata")
        dictionary["Subtype"] = .name("XML")
        dictionary.removeValue(forKey: "Filter")
        dictionary.removeValue(forKey: "DecodeParms")
        dictionary.removeValue(forKey: "Length")
        writer.set(number, to: .stream(PDFObjectWriter.stream(rewritten, extra: dictionary, compress: false)))
    }

    /// The packet with the properties replaced, or nil where the bytes are not
    /// a packet this can rewrite.
    ///
    /// The `<?xpacket … ?>` wrapper is kept as it was, and so is the packet's
    /// length wherever the new body fits: the whitespace before the trailer is
    /// there so that a tool can rewrite the packet in place without moving
    /// anything after it, and a rewrite that shrank a padded packet to its
    /// contents would take that away from the next writer. A body that has
    /// outgrown its packet gets the customary two kilobytes of room instead.
    static func rewritten(_ packet: Data, setting properties: [Property]) -> Data? {
        let text = String(decoding: packet, as: UTF8.self)
        var body = Substring(text)
        var header = ""
        var trailer = ""

        if let open = body.range(of: "<?xpacket begin"),
           let close = body.range(of: "?>", range: open.upperBound ..< body.endIndex) {
            header = String(body[open.lowerBound ..< close.upperBound])
            body = body[close.upperBound...]
        }
        if let end = body.range(of: "<?xpacket end", options: .backwards),
           let close = body.range(of: "?>", range: end.upperBound ..< body.endIndex) {
            trailer = String(body[end.lowerBound ..< close.upperBound])
            body = body[..<end.lowerBound]
        }

        guard let document = try? XMLDocument(xmlString: String(body), options: [.nodePreserveWhitespace]),
              let root = document.rootElement(),
              let descriptions = descriptions(under: root)
        else { return nil }

        for property in properties { set(property, on: descriptions) }

        var out = header.isEmpty ? "" : header + "\n"
        out += root.xmlString(options: [.nodePrettyPrint])
        if !trailer.isEmpty {
            out += "\n"
            let room = packet.count - out.utf8.count - trailer.utf8.count
            out += padding(room >= 100 ? room : 2048)
            out += trailer
        }
        return Data(out.utf8)
    }

    /// The `rdf:Description` blocks the properties live on, making one where
    /// the packet has none. Nil where there is no `rdf:RDF` to hang it off,
    /// which is not an XMP packet at all.
    private static func descriptions(under root: XMLElement) -> [XMLElement]? {
        let container: XMLElement
        if root.localName == "RDF", root.uri == rdf {
            container = root
        } else if let found = root.elements(forLocalName: "RDF", uri: rdf).first {
            container = found
        } else {
            return nil
        }

        let existing = container.elements(forLocalName: "Description", uri: rdf)
        if !existing.isEmpty { return existing }

        let prefix = container.resolvePrefix(forNamespaceURI: rdf) ?? "rdf"
        let description = XMLElement(name: "\(prefix):Description")
        guard let about = XMLNode.attribute(withName: "\(prefix):about", stringValue: "") as? XMLNode
        else { return nil }
        description.addAttribute(about)
        container.addChild(description)
        return [description]
    }

    /// Puts one property on the packet: every existing spelling of it taken
    /// off, whichever description it sat on and whether it was an element or
    /// an attribute, and the new value written once as an element.
    private static func set(_ property: Property, on descriptions: [XMLElement]) {
        let uri = property.namespace.uri
        for description in descriptions {
            for element in description.elements(forLocalName: property.name, uri: uri) {
                element.detach()
            }
            if let attribute = description.attribute(forLocalName: property.name, uri: uri),
               let name = attribute.name {
                description.removeAttribute(forName: name)
            }
        }
        guard !property.value.isEmpty, let first = descriptions.first else { return }

        // The description that already speaks the vocabulary, or the first
        // one taught to.
        let home = descriptions.first { $0.resolvePrefix(forNamespaceURI: uri) != nil } ?? first
        guard let prefix = prefix(for: property.namespace, on: home),
              let rdfPrefix = home.resolvePrefix(forNamespaceURI: rdf)
        else { return }

        let element = XMLElement(name: "\(prefix):\(property.name)")
        switch property.form {
        case .text:
            element.stringValue = property.value
        case .alternatives:
            let list = XMLElement(name: "\(rdfPrefix):Alt")
            let item = XMLElement(name: "\(rdfPrefix):li", stringValue: property.value)
            if let language = XMLNode.attribute(withName: "xml:lang", stringValue: "x-default") as? XMLNode {
                item.addAttribute(language)
            }
            list.addChild(item)
            element.addChild(list)
        case .sequence:
            let list = XMLElement(name: "\(rdfPrefix):Seq")
            list.addChild(XMLElement(name: "\(rdfPrefix):li", stringValue: property.value))
            element.addChild(list)
        }
        home.addChild(element)
    }

    /// The prefix a description spells a vocabulary with, declaring the
    /// customary one where it has none — under a name nothing else on the
    /// description is already using for some other vocabulary.
    private static func prefix(for namespace: Namespace, on description: XMLElement) -> String? {
        if let declared = description.resolvePrefix(forNamespaceURI: namespace.uri) { return declared }
        var candidate = namespace.customaryPrefix
        var attempt = 1
        while description.namespace(forPrefix: candidate) != nil, attempt < 10 {
            candidate = "\(namespace.customaryPrefix)\(attempt)"
            attempt += 1
        }
        guard let declaration = XMLNode.namespace(withName: candidate, stringValue: namespace.uri) as? XMLNode
        else { return nil }
        description.addNamespace(declaration)
        return candidate
    }

    /// Whitespace for the end of a packet, in the lines of a hundred spaces
    /// Adobe's own writers leave there.
    private static func padding(_ bytes: Int) -> String {
        let line = String(repeating: " ", count: 99) + "\n"
        var out = ""
        while out.utf8.count + line.utf8.count <= bytes { out += line }
        out += String(repeating: " ", count: max(bytes - out.utf8.count, 0))
        return out
    }
}
