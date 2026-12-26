import CoreGraphics
import Foundation

/// Headers, footers, page numbers and watermarks — and, the harder half, taking
/// them off again.
///
/// Everything else this engine writes is meant to become part of the document.
/// A decoration is not: it is stamped on, and the whole point of stamping is
/// that it comes off. Which makes the writing the easy part and the *finding*
/// the design problem, because the file is closed, the app quits, and a week
/// later something has to be able to look at those bytes and say which of the
/// things drawn on page 4 were put there by us and which by whoever wrote the
/// document. Nothing about a stream of operators answers that. Text drawn at
/// the top of a page is text drawn at the top of a page.
///
/// So the answer is not in the operators at all, it is in the page dictionary.
/// PDF has an extension point for exactly this — `/PieceInfo`, a dictionary
/// keyed by application, where a producer may keep private data about a page
/// that other readers pass over untouched. Acrobat keeps its own header and
/// footer state there; Illustrator keeps the editable artwork behind a
/// flattened page there. Ours holds the object numbers the append was written
/// as and when we appended it:
///
///     /PieceInfo << /betterTextEdit << /Decor 42 0 R /Open 41 0 R
///                                      /LastModified (D:…) >> >>
///
/// One decoration per page, named once. `/Decor` draws it; `/Open` is the `q`
/// the append puts in front of the page's own content so that what is drawn
/// starts from the state the page opened in, and it is named because a `Q` and
/// the `q` it pops have to leave together — every append writes an identical
/// one, and nothing else in the file says which belongs to which. Removing is
/// then exact rather than heuristic: the page's `/Contents` is rewritten
/// without those objects and the entry is dropped. Nobody else's entry is read, moved or removed — a page
/// carrying Illustrator's private data and ours carries Illustrator's
/// afterwards.
///
/// One stream per page is also why a page has one decoration rather than a pile
/// of them. The header, the footer and the watermark are written together and
/// come off together, and applying to a page that already carries one replaces
/// what was there — which is what "update" is, and why it is not a third
/// operation: it is a remove and an apply inside a single revision, so a
/// changed header is one step to undo rather than two.
///
/// What does not come off is the bytes. This engine appends and never rewrites,
/// so the stream object for a decoration that has been removed is still sitting
/// in the file, named by nothing. That is the honest cost of a format where the
/// original is always a prefix of what is saved, and it is the same cost a
/// deleted page pays. Reclaiming it needs a writer that builds the file afresh,
/// which is a different thing to have and not this.
enum PDFDecorationWriter {
    /// The name our private data goes under in `/PieceInfo`.
    ///
    /// A data name is meant to identify the producer, and it is the only thing
    /// standing between our decorations and somebody else's. It must never
    /// change: a file stamped by one version of the app has to be strippable by
    /// the next, and the entry is all either of them has to go on.
    static let producer = "betterTextEdit"

    enum DecorationError: LocalizedError {
        case nothingToDraw
        case noFont

        var errorDescription: String? {
            switch self {
            case .nothingToDraw: "There is nothing in that header, footer or watermark to put on the page."
            case .noFont: "No font was picked to set that header, footer or watermark in."
            }
        }
    }

    // MARK: - What a decoration is

    /// One edge of the page: three slots, as every word processor has offered
    /// since they were called running heads.
    ///
    /// Three rather than one because the three things that go at the top of a
    /// page — what this document is, what section this is, which page this is —
    /// want to be at three different places on the same line, and a single
    /// field with tabs in it is how a word processor spells that badly.
    struct Band: Equatable, Codable {
        var left = ""
        var centred = ""
        var right = ""

        /// Nothing anyone would see. Spaces count as nothing: a slot holding
        /// one is a slot somebody tabbed into and left.
        var isEmpty: Bool {
            !slots.contains { $0.text.contains(where: { !$0.isWhitespace }) }
        }

        var slots: [(text: String, alignment: PDFTextBlock.Alignment)] {
            [(left, .left), (centred, .centred), (right, .right)]
        }
    }

    /// The thing written diagonally across the page.
    ///
    /// Text or a picture, never both: a watermark is one mark, and two of them
    /// crossing each other in the middle of a page is not a design anybody
    /// asked for.
    struct Watermark: Equatable, Codable {
        enum Content: Equatable, Codable {
            case text(String)
            /// The picture's bytes as they came off disk — a JPEG stays a JPEG
            /// on the way in, which is `PDFImageWriter`'s business rather than
            /// this one's.
            case image(Data)
        }

        var content: Content
        /// Anticlockwise from the horizontal, in degrees. Forty-five is the
        /// angle a watermark is expected at, and the one that fits the longest
        /// word across the most paper.
        var angle: CGFloat = 45
        /// How much of what is under it still shows through.
        var opacity: CGFloat = 0.18
        /// Cap height and then some, for text. A watermark is read at a glance
        /// or not at all.
        var size: CGFloat = 64
        /// How much of the page a picture covers, as a fraction of each side.
        var scale: CGFloat = 0.6
        var color = PDFColor.gray(0.5)

        var isEmpty: Bool {
            switch content {
            case let .text(text): !text.contains { !$0.isWhitespace }
            case let .image(bytes): bytes.isEmpty
            }
        }
    }

    /// Everything one page's decoration draws.
    ///
    /// Codable so that a decoration can be saved as a preset and handed to a
    /// batch that runs with nothing on screen — see `PDFDecorationPreset`.
    struct Decoration: Equatable, Codable {
        var header = Band()
        var footer = Band()
        var watermark: Watermark?

        /// The face all of it is set in, watermark included.
        ///
        /// One face for the whole decoration, and one embedding of it for the
        /// whole document — a font program is hundreds of kilobytes, and a
        /// hundred-page report stamped with a per-page copy of Helvetica is a
        /// file nobody can mail.
        var font: PDFFontEmbedder.Choice?
        var size: CGFloat = 9
        var color = PDFColor.gray(0.3)
        /// How far in from the edge of the page the header and footer sit. Half
        /// an inch, which is where a printer's margin already is.
        var margin: CGFloat = 36

        var isEmpty: Bool {
            header.isEmpty && footer.isEmpty && (watermark.map(\.isEmpty) ?? true)
        }

        /// Whether anything here has to be set in a font.
        var hasText: Bool {
            if !header.isEmpty || !footer.isEmpty { return true }
            if case .text = watermark?.content { return !(watermark?.isEmpty ?? true) }
            return false
        }

        /// Every string this decoration puts on one page, tokens already
        /// substituted — which is what a single shared embedding has to be
        /// built from, since page 9 asks for glyphs page 8 did not.
        func strings(page: Int, of count: Int) -> [String] {
            var out: [String] = []
            for band in [header, footer] {
                for slot in band.slots where slot.text.contains(where: { !$0.isWhitespace }) {
                    out.append(substituting(slot.text, page: page, of: count))
                }
            }
            if case let .text(text)? = watermark?.content, watermark?.isEmpty == false {
                out.append(substituting(text, page: page, of: count))
            }
            return out
        }
    }

    /// Which pages get one.
    enum Pages: Equatable, Codable {
        case all
        case odd
        case even
        /// Inclusive, and stated the way a print dialog states it: page numbers
        /// as the reader counts them, from one.
        case range(Int, Int)

        /// The four choices with the numbers left out.
        ///
        /// A picker compares its selection against the tag on each row, and a
        /// tag carrying the numbers in the fields would stop matching the
        /// moment either of them was typed into — so the choice and the
        /// numbers are held apart, and only brought together at the point of
        /// asking which pages are meant.
        enum Kind: String, CaseIterable, Identifiable {
            case all
            case odd
            case even
            case range

            var id: String { rawValue }

            var title: String {
                switch self {
                case .all: "All pages"
                case .odd: "Odd pages"
                case .even: "Even pages"
                case .range: "Pages"
                }
            }
        }

        init(_ kind: Kind, first: Int = 1, last: Int = 1) {
            switch kind {
            case .all: self = .all
            case .odd: self = .odd
            case .even: self = .even
            case .range: self = .range(first, last)
            }
        }

        /// The indices this names in a document of `count` pages.
        ///
        /// Indices rather than page numbers, because everything below this line
        /// counts from zero and everything above it counts from one, and the
        /// conversion has to happen in exactly one place.
        func indices(of count: Int) -> [Int] {
            switch self {
            case .all: return Array(0 ..< count)
            case .odd: return (0 ..< count).filter { $0 % 2 == 0 }
            case .even: return (0 ..< count).filter { $0 % 2 == 1 }
            case let .range(first, last):
                // Clamped at both ends and then checked, because a range can
                // name pages a document has not got: a preset made against a
                // long report and run over a one-page invoice says pages 5 to
                // 8 of a document with one, and a range whose start has been
                // clamped past its own end is a crash rather than an empty
                // answer.
                let low = max(min(first, last), 1) - 1
                let high = min(max(first, last), count)
                return low < high ? Array(low ..< high) : []
            }
        }
    }

    // MARK: - Tokens

    /// What `<<page>>` and `<<pages>>` are replaced by.
    ///
    /// Neither token is a prefix of the other once its closing brackets are
    /// counted — `<<page>>` and `<<pages>>` differ at the sixth character — so
    /// the two substitutions cannot eat each other and their order does not
    /// matter.
    static func substituting(_ text: String, page: Int, of count: Int) -> String {
        text
            .replacingOccurrences(of: "<<page>>", with: String(page))
            .replacingOccurrences(of: "<<pages>>", with: String(count))
    }

    // MARK: - Finding ours

    /// The object number of the decoration stream a page carries, or nil.
    static func stream(onPage page: PDFValue, in file: PDFFile) -> Int? {
        let pieces = file.resolve(file.resolve(page).dictionaryValue?["PieceInfo"] ?? .null)
        guard let ours = pieces.dictionaryValue?[producer] else { return nil }
        return file.resolve(ours).dictionaryValue?["Decor"]?.referenceValue?.number
    }

    /// Which pages carry one.
    static func decoratedPages(in file: PDFFile) -> [Int] {
        (0 ..< file.pageCount).filter { index in
            guard let page = file.pageReference(at: index) else { return false }
            return stream(onPage: page, in: file) != nil
        }
    }

    /// Whether any page does, which is the question a menu item asks — and it
    /// stops at the first page that answers rather than collecting them all.
    static func isDecorated(_ file: PDFFile) -> Bool {
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            if stream(onPage: page, in: file) != nil { return true }
        }
        return false
    }

    // MARK: - Putting one on

    /// Decorates a range of pages, and hands back the whole file.
    ///
    /// One revision for all of them. Not for tidiness: a font embedded once and
    /// named from forty pages is one font program in the file, and forty
    /// separate writes could not share it — each would build on the bytes the
    /// last produced, with no way to reach back into the object it wrote. It is
    /// also what makes stamping a document one step to undo.
    ///
    /// A page that already carries a decoration of ours has it taken off first,
    /// in this same revision. That is the whole of "update": there is no third
    /// operation, because a decoration that is changed is a decoration that is
    /// removed and put back, and doing it in one write is what stops the file
    /// having a version in it where the header is gone and the new one is not
    /// there yet.
    static func apply(_ decoration: Decoration, to pages: [Int], in file: PDFFile) throws -> Data {
        guard !decoration.isEmpty else { throw DecorationError.nothingToDraw }
        let indices = ordered(pages, in: file)
        guard !indices.isEmpty else { throw PDFPageOperations.PageError.noSuchPage }

        var writer = PDFIncrementalWriter(file: file)

        // Every glyph every page will ask for, before a byte is written. One
        // embedding has to carry all of them, and page 10 needs a "1" and a "0"
        // that page 9 never wanted.
        var setter: PDFTextSetter?
        var fontReference: PDFValue?
        if decoration.hasText {
            guard let choice = decoration.font else { throw DecorationError.noFont }
            guard let made = PDFTextSetter(font: choice, original: PDFFontInfo()) else {
                throw PDFTextRewriter.RewriteError.unsupportedFont(choice.displayName)
            }
            var glyphs: [CGGlyph: String] = [:]
            for index in indices {
                for text in decoration.strings(page: index + 1, of: file.pageCount) {
                    guard let setting = made.set(text) else {
                        throw PDFTextRewriter.RewriteError.cannotEncode(text, font: made.displayName)
                    }
                    glyphs.merge(setting.mapping) { current, _ in current }
                }
            }
            guard let reference = PDFFontEmbedder.embed(
                postScriptName: choice.postScriptName, usedGlyphs: glyphs, into: &writer
            ) else { throw PDFTextRewriter.RewriteError.unsupportedFont(choice.displayName) }
            fontReference = reference
            setter = made
        }

        // A watermark with nothing in it is skipped rather than refused: a
        // header going on beside it is still a decoration worth writing, and
        // asking the image writer to read no bytes would fail as though the
        // picture were damaged.
        var picture: PDFImageWriter.Embedded?
        var stateReference: PDFValue?
        if let watermark = decoration.watermark, !watermark.isEmpty {
            if case let .image(bytes) = watermark.content {
                picture = try PDFImageWriter.embed(bytes, into: &writer)
            }
            // The transparency it is drawn under, as one object the pages
            // share. `/ca` is what a fill obeys and `/CA` what a stroke does; a
            // watermark only fills, and stating both costs nothing and spares
            // the next thing that draws through this state a surprise.
            if watermark.opacity < 1 {
                stateReference = writer.add(.dictionary([
                    "Type": .name("ExtGState"),
                    "CA": .real(Double(watermark.opacity)),
                    "ca": .real(Double(watermark.opacity)),
                ]))
            }
        }

        let stamp = stamp(Date())
        for index in indices {
            guard let page = file.pageReference(at: index) else { continue }
            try clear(page, in: file, into: &writer)

            var names = Names()
            if let fontReference {
                names.font = try PDFPageResources.add(
                    fontReference, to: "Font", ofPage: page, in: file, into: &writer
                )
            }
            if let stateReference {
                names.state = try PDFPageResources.add(
                    stateReference, to: "ExtGState", ofPage: page, in: file, into: &writer
                )
            }
            if let picture {
                names.image = try PDFPageResources.add(
                    picture.reference, to: "XObject", ofPage: page, in: file, into: &writer
                )
            }

            let body = operators(
                decoration,
                on: turned(file.cropBox(forPage: page), by: file.inherited("Rotate", forPage: page).intValue ?? 0),
                page: index + 1, of: file.pageCount,
                setter: setter, names: names, picture: picture?.size
            )
            let appended = try PDFContentAppender.append(body, toPage: page, in: file, into: &writer)
            try record(appended, at: stamp, onPage: page, in: file, into: &writer)
        }
        return try writer.build()
    }

    // MARK: - Taking one off

    /// Strips our decorations from a range of pages, and hands back the whole
    /// file.
    ///
    /// Throws `nothingToWrite` when none of them carried one, which is the
    /// answer rather than an accident: a page stamped by some other application
    /// has a `/PieceInfo` of its own and this must leave it exactly as it found
    /// it, so a document full of somebody else's private data comes back byte
    /// for byte unchanged.
    static func remove(from pages: [Int], in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        for index in ordered(pages, in: file) {
            guard let page = file.pageReference(at: index) else { continue }
            try clear(page, in: file, into: &writer)
        }
        return try writer.build()
    }

    // MARK: - The page's own record

    /// Names the streams we just appended, under our own key and nobody else's.
    ///
    /// Both of them. An append is a `q` in front of the page's content and a
    /// `Q` with the drawing after it, and a record naming only the second is a
    /// record a removal cannot act on: every append leaves an identical `q`,
    /// and one that is left behind is a graphics state the page never pops.
    /// Naming the number makes it exact — the alternative is guessing which
    /// `q` was ours, and guessing wrong takes somebody else's.
    private static func record(
        _ streams: PDFContentAppender.Appended,
        at stamp: String,
        onPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        guard let number = page.referenceValue?.number,
              var dictionary = (writer.updates[number] ?? file.object(number)).dictionaryValue,
              !dictionary.isEmpty
        else { throw PDFContentAppender.AppendError.notAPage }

        // Written onto the page rather than through whatever `/PieceInfo` may
        // be a reference to. A duplicated page names its original's dictionary,
        // and stamping one of the two must not stamp both.
        var pieces = file.resolve(dictionary["PieceInfo"] ?? .null).dictionaryValue ?? [:]
        pieces[producer] = .dictionary([
            // Generation zero is not an assumption: the streams were allocated
            // by this revision, and a number no earlier revision used has no
            // other generation it could have.
            "Decor": .reference(number: streams.body, generation: 0),
            "Open": .reference(number: streams.opening, generation: 0),
            "LastModified": .string(Data(stamp.utf8)),
        ])
        dictionary["PieceInfo"] = .dictionary(pieces)
        writer.set(number, to: .dictionary(dictionary))
    }

    /// Takes our streams out of a page's `/Contents` and our entry out of its
    /// `/PieceInfo`, leaving everything else in both exactly as it was.
    ///
    /// A page with nothing of ours on it is not written at all, which is what
    /// lets a remove over a whole document produce no revision rather than an
    /// empty one.
    private static func clear(
        _ page: PDFValue, in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) throws {
        guard let number = page.referenceValue?.number,
              var dictionary = (writer.updates[number] ?? file.object(number)).dictionaryValue,
              !dictionary.isEmpty
        else { throw PDFContentAppender.AppendError.notAPage }

        var pieces = file.resolve(dictionary["PieceInfo"] ?? .null).dictionaryValue ?? [:]
        guard let ours = pieces[producer] else { return }

        pieces.removeValue(forKey: producer)
        // A `/PieceInfo` holding nothing is a dictionary saying that no
        // application has private data here, which is what "no `/PieceInfo`"
        // already says and says more plainly.
        if pieces.isEmpty {
            dictionary.removeValue(forKey: "PieceInfo")
        } else {
            dictionary["PieceInfo"] = .dictionary(pieces)
        }

        let recorded = file.resolve(ours).dictionaryValue ?? [:]
        // A stamp written before this file recorded its opening stream names
        // only the one; there is nothing to look up for the other and nothing
        // is guessed at.
        let streams = Set(["Decor", "Open"].compactMap { recorded[$0]?.referenceValue?.number })
        if !streams.isEmpty {
            dictionary["Contents"] = contents(of: dictionary, in: file, without: streams)
        }
        writer.set(number, to: .dictionary(dictionary))
    }

    /// A page's content with our own streams taken out of it.
    ///
    /// Both halves of the append go, because both were recorded: the `q` that
    /// holds the page's own content and the `Q` that pops it. Taking one and
    /// leaving the other would leave the page a graphics state deeper at its
    /// end than at its start — invisible, cumulative over every update, and
    /// past the spec's stack limit of 28 after a couple of dozen of them.
    /// Removing the pair leaves any other application's appends nesting
    /// exactly as they did.
    private static func contents(
        of page: [String: PDFValue], in file: PDFFile, without streams: Set<Int>
    ) -> PDFValue {
        func kept(_ items: [PDFValue]) -> PDFValue {
            .array(items.filter { !streams.contains($0.referenceValue?.number ?? -1) })
        }

        switch page["Contents"] ?? .null {
        case let .array(items):
            return kept(items)
        case let .reference(number, generation):
            // A reference to an array of streams. The array object itself is
            // left alone — a duplicated page names the very same one — and the
            // page is given a shortened list of its own instead.
            if let items = file.object(number).arrayValue { return kept(items) }
            // A reference to one stream, which is never ours: an append gives
            // the page an array of its own, so a page whose whole content is a
            // single object has nothing here to take out.
            return .reference(number: number, generation: generation)
        case let other:
            return other
        }
    }

    // MARK: - Where a decoration goes

    /// The page as the reader is shown it, and the way back to the page's own
    /// coordinates.
    struct Turned: Equatable {
        /// The visible page in the coordinates it is *seen* in: origin at its
        /// bottom left, wider than it is tall if that is how it appears.
        var box: CGRect
        /// Seen coordinates to page coordinates.
        var transform: CGAffineTransform
    }

    /// Where a decoration is laid out for a page turned by `/Rotate`.
    ///
    /// The one thing on a page whose position is not chosen by a person. A
    /// picture is dropped where it was dragged and a mark where it was clicked,
    /// so both are already in the coordinates the reader was looking at; a
    /// header is at the top of the page by definition, and on a page turned a
    /// quarter the top of the page is one of its long sides. Laid out in the
    /// page's own space it would run down the left-hand edge, which is not
    /// where anybody put it.
    ///
    /// So the layout happens in the space the reader sees and one `cm` carries
    /// the result back. `/Rotate` turns the page clockwise for display, so the
    /// transform here is the anticlockwise one that undoes it.
    static func turned(_ crop: CGRect, by degrees: Int) -> Turned {
        let box = crop.standardized
        switch quarter(degrees) {
        case 90:
            return Turned(
                box: CGRect(x: 0, y: 0, width: box.height, height: box.width),
                transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: box.maxX, ty: box.minY)
            )
        case 180:
            return Turned(
                box: CGRect(x: 0, y: 0, width: box.width, height: box.height),
                transform: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: box.maxX, ty: box.maxY)
            )
        case 270:
            return Turned(
                box: CGRect(x: 0, y: 0, width: box.height, height: box.width),
                transform: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: box.minX, ty: box.maxY)
            )
        default:
            return Turned(
                box: CGRect(x: 0, y: 0, width: box.width, height: box.height),
                transform: CGAffineTransform(translationX: box.minX, y: box.minY)
            )
        }
    }

    /// `/Rotate` is a multiple of 90 and may be negative or several turns over.
    private static func quarter(_ degrees: Int) -> Int {
        let turns = ((degrees / 90) % 4 + 4) % 4
        return turns * 90
    }

    // MARK: - Operators

    /// The resource names one page answers to for this decoration.
    private struct Names {
        var font: String?
        var state: String?
        var image: String?
    }

    /// Everything one page's decoration draws, as one stream's worth of
    /// operators.
    private static func operators(
        _ decoration: Decoration,
        on turned: Turned,
        page: Int,
        of count: Int,
        setter: PDFTextSetter?,
        names: Names,
        picture: CGSize?
    ) -> Data {
        var body = "q\n"
        if turned.transform != .identity { body += matrix(turned.transform) + " cm\n" }

        // The watermark first, so that a header sharing its corner is legible
        // over it rather than under it. Both are in the same stream and the
        // same stream is appended after the page's own content, which is what
        // makes this a stamp: nothing the document draws can cover it.
        if let watermark = decoration.watermark, !watermark.isEmpty {
            body += self.operators(
                watermark, on: turned.box, page: page, of: count,
                setter: setter, names: names, picture: picture
            )
        }
        body += bands(decoration, on: turned.box, page: page, of: count, setter: setter, names: names)

        return Data((body + "Q\n").utf8)
    }

    /// The header and the footer, both set from one text object.
    ///
    /// One `BT` for all six slots because they share everything a text object
    /// carries — the face, the size, the colour — and differ only in where the
    /// pen starts, which is a `Tm` apiece.
    private static func bands(
        _ decoration: Decoration,
        on box: CGRect,
        page: Int,
        of count: Int,
        setter: PDFTextSetter?,
        names: Names
    ) -> String {
        guard let setter, let font = names.font, decoration.size > 0 else { return "" }

        // Held to the page: a margin wider than half the sheet would put the
        // left slot to the right of the right one.
        let margin = max(0, min(decoration.margin, min(box.width, box.height) / 2))
        let column = box.insetBy(dx: margin, dy: 0)

        var lines: [(origin: CGPoint, text: String)] = []
        for (band, y) in [
            (decoration.header, box.maxY - margin),
            (decoration.footer, box.minY + margin),
        ] {
            for slot in band.slots where slot.text.contains(where: { !$0.isWhitespace }) {
                // Not wrapped, and deliberately. A running head is one line —
                // it is what the page is, not what the page says — and a slot
                // long enough to need a second line would push that line into
                // the body text, which is worse than the same slot running into
                // its neighbour.
                let text = substituting(slot.text, page: page, of: count)
                let width = (setter.width(of: text) ?? 0) / 1000 * decoration.size
                let x = switch slot.alignment {
                case .left, .justified: column.minX
                case .centred: column.midX - width / 2
                case .right: column.maxX - width
                }
                lines.append((CGPoint(x: x, y: y), text))
            }
        }
        guard !lines.isEmpty else { return "" }

        var out = "q\nBT\n"
        // Spacing, scale, rise and render mode all outlive the `ET` of whatever
        // set them, and a page's streams are one program: a scan with an OCR
        // layer under it leaves `3 Tr` in force, under which every one of these
        // lines would be written into the file correctly and drawn to nobody.
        out += "0 Tc 0 Tw 100 Tz 0 Ts 0 Tr\n"
        out += "\(PDFObjectWriter.escaped(name: font)) \(number(decoration.size)) Tf\n"
        out += fill(decoration.color)
        for line in lines {
            guard let setting = setter.set(line.text) else { continue }
            out += "1 0 0 1 \(number(line.origin.x)) \(number(line.origin.y)) Tm\n"
            out += "<" + setting.bytes.map { String(format: "%02X", $0) }.joined() + "> Tj\n"
        }
        return out + "ET\nQ\n"
    }

    /// The watermark, turned about the middle of the page.
    ///
    /// The rotation is a `cm` rather than a text matrix so that the same few
    /// lines place a word and a picture, and so that what is being rotated is
    /// plainly the mark rather than the glyphs inside it.
    private static func operators(
        _ watermark: Watermark,
        on box: CGRect,
        page: Int,
        of count: Int,
        setter: PDFTextSetter?,
        names: Names,
        picture: CGSize?
    ) -> String {
        let turn = CGAffineTransform(rotationAngle: watermark.angle * .pi / 180)
            .concatenating(CGAffineTransform(translationX: box.midX, y: box.midY))

        var out = "q\n"
        if let state = names.state { out += "\(PDFObjectWriter.escaped(name: state)) gs\n" }
        out += matrix(turn) + " cm\n"

        switch watermark.content {
        case let .text(text):
            guard let setter, let font = names.font, watermark.size > 0 else { return "" }
            let said = substituting(text, page: page, of: count)
            guard let setting = setter.set(said) else { return "" }
            let width = setting.width / 1000 * watermark.size
            out += "BT\n0 Tc 0 Tw 100 Tz 0 Ts 0 Tr\n"
            out += "\(PDFObjectWriter.escaped(name: font)) \(number(watermark.size)) Tf\n"
            out += fill(watermark.color)
            // Centred on the middle of the page both ways, which for the
            // vertical means the middle of the letters rather than the
            // baseline: a line of type sits mostly above its baseline, so the
            // baseline goes below the centre by about a third of the size.
            out += "1 0 0 1 \(number(-width / 2)) \(number(-watermark.size * 0.35)) Tm\n"
            out += "<" + setting.bytes.map { String(format: "%02X", $0) }.joined() + "> Tj\n"
            out += "ET\n"

        case .image:
            guard let name = names.image, let size = picture,
                  size.width > 0, size.height > 0, watermark.scale > 0
            else { return "" }
            // Enlarged as readily as reduced, unlike a picture dropped on a
            // page: a watermark is asked for at a size, and a logo of two
            // hundred pixels asked to cover half a sheet is meant to cover half
            // a sheet.
            let fit = min(
                box.width * watermark.scale / size.width,
                box.height * watermark.scale / size.height
            )
            let width = size.width * fit
            let height = size.height * fit
            out += "\(number(width)) 0 0 \(number(height)) "
                + "\(number(-width / 2)) \(number(-height / 2)) cm\n"
            out += "\(PDFObjectWriter.escaped(name: name)) Do\n"
        }

        return out + "Q\n"
    }

    // MARK: - Spelling

    /// A date the way a PDF states one: `D:YYYYMMDDHHmmSSOHH'mm'`.
    ///
    /// Written out here rather than through a formatter because the offset is
    /// the half every writer gets wrong — an apostrophe missing, a bare `Z`,
    /// the minutes dropped — and `PDFMetadata.date(from:)` is the reader that
    /// has to be able to read it back.
    static func stamp(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )

        func pad(_ value: Int?, _ width: Int) -> String {
            String(format: "%0\(width)d", value ?? 0)
        }

        let offset = zone.secondsFromGMT(for: date)
        let sign = offset < 0 ? "-" : "+"
        let minutes = abs(offset) / 60
        return "D:\(pad(parts.year, 4))\(pad(parts.month, 2))\(pad(parts.day, 2))"
            + "\(pad(parts.hour, 2))\(pad(parts.minute, 2))\(pad(parts.second, 2))"
            + "\(sign)\(pad(minutes / 60, 2))'\(pad(minutes % 60, 2))'"
    }

    /// The pages to write, in order and each of them once. A range given twice
    /// would otherwise be stamped twice, and the second stamp would strip the
    /// first.
    private static func ordered(_ pages: [Int], in file: PDFFile) -> [Int] {
        Array(Set(pages.filter { $0 >= 0 && $0 < file.pageCount })).sorted()
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }

    private static func fill(_ color: PDFColor) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) rg\n"
    }

    private static func matrix(_ transform: CGAffineTransform) -> String {
        "\(number(transform.a)) \(number(transform.b)) \(number(transform.c)) "
            + "\(number(transform.d)) \(number(transform.tx)) \(number(transform.ty))"
    }
}
