import CoreGraphics
import Foundation

/// Writes annotations into the file rather than over the view.
///
/// PDFKit will draw a highlight across a selection the moment it is asked to,
/// and what it draws belongs to the `PDFDocument` in memory: it is not in the
/// bytes, it is not in the file that gets saved, and it is gone the next time
/// the document is opened. An annotation that survives is an object in the
/// page's `/Annots` — a dictionary naming its rectangle, its subtype, its
/// colour, and what it covers.
///
/// The entry that decides whether anybody ever sees it is `/AP`. A reader is
/// permitted to build an appearance for an annotation that carries none, and
/// Acrobat does; almost nothing else does. Preview, Chrome and the readers on
/// phones draw the appearance stream, and draw nothing at all without one — so
/// every annotation written here that is meant to be seen carries one, whatever
/// its subtype. The exception is `/Link`, which is meant to be seen by nobody:
/// it is a region that answers a click, the spec asks it for no appearance, and
/// giving one an empty form would put an object per address in the file for
/// nothing to draw.
///
/// That appearance is a form XObject whose `/BBox` is the annotation's own
/// rectangle. A reader maps that box, transformed by `/Matrix`, onto `/Rect`;
/// stating the two as the same box and no matrix makes the map the identity,
/// so the operators inside the form are written in the same page coordinates
/// the caller stated the annotation in.
enum PDFAnnotationWriter {
    enum AnnotationError: LocalizedError {
        case notAPage
        case notAnAnnotation

        var errorDescription: String? {
            switch self {
            case .notAPage: "That page can’t be annotated."
            case .notAnAnnotation: "That annotation isn’t one this file can change."
            }
        }
    }

    // MARK: - What can be written

    /// The subtypes this engine writes, spelled the way the file spells them.
    enum Kind: String {
        case highlight = "Highlight"
        case underline = "Underline"
        case strikeOut = "StrikeOut"
        /// A sticky note. `/Text` is the subtype's name in the file and has
        /// nothing to do with the text on the page — it is an icon with a
        /// message behind it.
        case note = "Text"
        case ink = "Ink"
        case square = "Square"
        case circle = "Circle"
        /// A region of the page that answers a click by going somewhere. The
        /// one kind here that is not a mark: nothing about it is drawn.
        case link = "Link"

        /// Whether the kind marks up words already on the page, which is the
        /// family that states `/QuadPoints` and is placed by a selection rather
        /// than by a box.
        var marksUpText: Bool {
            self == .highlight || self == .underline || self == .strikeOut
        }

        /// Whether there is anything to see.
        ///
        /// Every other kind here carries an appearance because a reader that
        /// will not build one draws nothing at all. A link has nothing to draw
        /// — the spec asks it for no `/AP`, and every reader shows one by the
        /// pointer changing over it — so an appearance written for one would be
        /// an empty form per address that nothing ever looks at.
        var isDrawn: Bool { self != .link }

        /// Whether the kind is a *markup* annotation in the specification's
        /// sense: somebody's remark on the page, which carries an author, the
        /// dates it was made and changed, a subject, and a pop-up window to
        /// read it in. A link is none of that — it is a region that answers a
        /// click, and Acrobat's comments list does not show one.
        var isMarkup: Bool { self != .link }

        /// What Acrobat calls the kind in its comments list, which is what
        /// `/Subj` carries: the column a reviewer sorts by, and the word that
        /// appears above the note when it is opened.
        var subject: String {
            switch self {
            case .highlight: "Highlight"
            case .underline: "Underline"
            case .strikeOut: "Cross-Out"
            case .note: "Sticky Note"
            case .ink: "Pencil"
            case .square: "Rectangle"
            case .circle: "Oval"
            case .link: "Link"
            }
        }
    }

    /// One annotation, in page coordinates, before it is anything in the file.
    ///
    /// The three families put their geometry in different places because the
    /// file does: a text markup is a list of quadrilaterals, an ink is a list
    /// of strokes, and a note or a shape is one box. Only the one its kind
    /// means is ever read.
    struct Markup {
        let kind: Kind
        let color: PDFColor
        /// One box per line of the selection, for a text markup.
        let quads: [CGRect]
        /// The strokes an ink is made of, each a run of points.
        let strokes: [[CGPoint]]
        /// The box a note, a square, a circle or a link occupies.
        let box: CGRect
        /// Where a link goes, as the address itself rather than as the bytes
        /// `/URI` states it in. Empty for every kind that goes nowhere.
        let action: String
        /// What a reader shows when the annotation is opened, and whose it is.
        let contents: String
        let author: String
        /// How much of the page shows through, or nil to state nothing — which
        /// a reader takes as fully opaque.
        let opacity: CGFloat?
        /// How thick the line of an ink or a shape is drawn.
        let width: CGFloat

        private init(
            kind: Kind,
            color: PDFColor,
            quads: [CGRect] = [],
            strokes: [[CGPoint]] = [],
            box: CGRect = .zero,
            action: String = "",
            contents: String = "",
            author: String = "",
            opacity: CGFloat? = nil,
            width: CGFloat = 1
        ) {
            self.kind = kind
            self.color = color
            self.quads = quads
            self.strokes = strokes
            self.box = box
            self.action = action
            self.contents = contents
            self.author = author
            self.opacity = opacity
            self.width = width
        }

        /// A highlight, an underline or a strike-through over the boxes a
        /// selection covers.
        ///
        /// A highlight with nothing said about its opacity gets one anyway: a
        /// fully opaque one covers the very words it was drawn to mark, which
        /// is not a colour anybody meant to pick.
        static func markup(
            _ kind: Kind,
            over quads: [CGRect],
            color: PDFColor = PDFAnnotationWriter.highlightYellow,
            opacity: CGFloat? = nil
        ) -> Markup {
            Markup(
                kind: kind,
                color: color,
                quads: kind.marksUpText
                    ? quads.map(\.standardized).filter { $0.width > 0 && $0.height > 0 }
                    : [],
                opacity: opacity ?? (kind == .highlight ? PDFAnnotationWriter.highlightOpacity : nil)
            )
        }

        /// A sticky note, hanging from the point it was placed at.
        ///
        /// The icon is a fixed size in page points rather than a box anyone
        /// drew, because that is what every reader draws one at — a note zoomed
        /// to the size of the paragraph it comments on is not a note.
        static func note(
            at point: CGPoint,
            saying contents: String,
            by author: String = "",
            color: PDFColor = PDFAnnotationWriter.noteYellow
        ) -> Markup {
            Markup(
                kind: .note,
                color: color,
                box: CGRect(
                    x: point.x,
                    y: point.y - PDFAnnotationWriter.noteSize,
                    width: PDFAnnotationWriter.noteSize,
                    height: PDFAnnotationWriter.noteSize
                ),
                contents: contents,
                author: author
            )
        }

        /// Freehand: one run of points per stroke of the pen.
        static func ink(
            _ strokes: [[CGPoint]],
            color: PDFColor = .black,
            width: CGFloat = 1.5
        ) -> Markup {
            Markup(
                kind: .ink,
                color: color,
                strokes: strokes.filter { !$0.isEmpty },
                width: max(width, 0.1)
            )
        }

        /// A rectangle or an ellipse drawn in a box. `/Square` and `/Circle`
        /// are the only kinds this takes; anything else is a box with no shape
        /// to put in it and is written as nothing.
        static func shape(
            _ kind: Kind,
            in box: CGRect,
            color: PDFColor = .black,
            width: CGFloat = 1.5
        ) -> Markup {
            Markup(
                kind: kind,
                color: color,
                box: kind == .square || kind == .circle ? box.standardized : .zero,
                width: max(width, 0.1)
            )
        }

        /// A box that answers a click by sending the reader to an address.
        ///
        /// One box rather than the list a text markup takes, because `/Rect` is
        /// a rectangle and there is no `/QuadPoints` on a link: a rectangle
        /// drawn around two lines of a wrapped address takes in both margins
        /// and everything standing in them, so a wrapped address is several of
        /// these naming the same place.
        static func link(to url: String, over box: CGRect) -> Markup {
            Markup(kind: .link, color: .black, box: box.standardized, action: url)
        }
    }

    /// What a highlighter is when nobody has said otherwise, and how much of
    /// the page it lets through.
    static let highlightYellow = PDFColor(red: 1, green: 0.92, blue: 0.23)
    static let highlightOpacity: CGFloat = 0.4
    /// A note is drawn rather than filled through, so it is a warmer yellow
    /// than the one a highlighter lays over words.
    static let noteYellow = PDFColor(red: 1, green: 0.82, blue: 0.29)
    /// The side of a note's icon, in page points.
    static let noteSize: CGFloat = 20

    /// The window a reader opens a markup's text in, at the size Acrobat gives
    /// one.
    static let popupSize = CGSize(width: 180, height: 120)

    /// Whose an annotation is when nobody said.
    ///
    /// The name the comments panel signs with — the account's full name until
    /// somebody changes it — and the account's short name on a Mac that has
    /// no full one, because an annotation with no `/T` at all is one Acrobat
    /// lists under a blank author and sorts to the wrong end of the column.
    static var defaultAuthor: String {
        let preferred = PDFComments.author.trimmingCharacters(in: .whitespacesAndNewlines)
        return preferred.isEmpty ? NSUserName() : preferred
    }

    // MARK: - Putting them on a page

    /// Annotates one page and hands back the whole file.
    static func add(_ markups: [Markup], toPage index: Int, in file: PDFFile) throws -> Data {
        try add([index: markups], in: file)
    }

    /// Annotates several pages in one update, which is what a selection running
    /// across a page break asks for: one appended revision, one step to undo,
    /// rather than one of each per page.
    static func add(_ markups: [Int: [Markup]], in file: PDFFile) throws -> Data {
        var writer = PDFIncrementalWriter(file: file)
        for index in markups.keys.sorted() {
            guard let page = file.pageReference(at: index) else { throw AnnotationError.notAPage }
            try write(markups[index] ?? [], toPage: page, in: file, into: &writer)
        }
        return try writer.build()
    }

    /// Writes the annotations as objects and hangs them off the page, without
    /// building the file — for a caller batching them with other changes.
    ///
    /// A markup goes into `/Annots` with its pop-up right behind it, which is
    /// where Acrobat puts one. The two name each other — `/Popup` one way,
    /// `/Parent` the other — so the markup's number is claimed before either
    /// is written.
    static func write(
        _ markups: [Markup],
        toPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        var references: [PDFValue] = []
        let paper = file.cropBox(forPage: page)
        let stamp = PDFValue.string(Data(PDFDecorationWriter.stamp(Date()).utf8))

        for markup in markups {
            // Nothing to draw is not a failure: a selection that resolved to no
            // boxes on this page, or a stroke of no points, is an annotation
            // nobody would ever see and one the file is better without.
            guard let rect = rect(for: markup) else { continue }
            var annotation = dictionary(for: markup, in: rect, on: page, dated: stamp, into: &writer)

            let number = writer.allocate()
            let reference = PDFValue.reference(number: number, generation: 0)
            references.append(reference)
            if markup.kind.isMarkup {
                let popup = writer.add(.dictionary(
                    popup(beside: rect, of: reference, on: page, within: paper)
                ))
                annotation["Popup"] = popup
                references.append(popup)
            }
            writer.set(number, to: .dictionary(annotation))
        }
        try attach(references, toPage: page, in: file, into: &writer)
    }

    /// The window a reader opens a markup's text in: shut, beside the mark,
    /// and kept on the page.
    ///
    /// Acrobat synthesises one for a markup that has none, and other readers
    /// do not — so a highlight written without one has nowhere to be typed
    /// into in Preview, and shows in Acrobat with a pop-up the file never
    /// stated and the next writer cannot find. Placed to the right of the mark
    /// where the page has room, and pulled back inside the page where it does
    /// not, since a window off the paper is one nobody can open.
    private static func popup(
        beside rect: CGRect, of parent: PDFValue, on page: PDFValue, within paper: CGRect
    ) -> [String: PDFValue] {
        var origin = CGPoint(x: rect.maxX + 12, y: rect.maxY - popupSize.height)
        origin.x = min(origin.x, paper.maxX - popupSize.width)
        origin.y = min(origin.y, paper.maxY - popupSize.height)
        origin.x = max(origin.x, paper.minX)
        origin.y = max(origin.y, paper.minY)
        return [
            "Type": .name("Annot"),
            "Subtype": .name("Popup"),
            "Rect": rectangle(CGRect(origin: origin, size: popupSize)),
            "Parent": parent,
            "P": page,
            "Open": .bool(false),
        ]
    }

    /// A name no other annotation in any file has, which is what `/NM` is for:
    /// the handle a reader keeps across saves, and the one a reply made in
    /// another program is matched back to its parent by.
    private static func uniqueName() -> PDFValue {
        .string(Data(UUID().uuidString.lowercased().utf8))
    }

    /// Hangs annotations off a page's `/Annots`.
    ///
    /// Three shapes, and each is a different write. The page may state no
    /// `/Annots` at all, and gains one. It may name an *indirect* array, and
    /// then it is that object which has to be rewritten — at the generation it
    /// already carries, since every `/Annots 12 3 R` in the file names the pair
    /// and a replacement written at generation zero is one no reference reaches.
    /// Or it may hold the array directly, and then the page object itself is
    /// rewritten. Writing the page in the indirect case would leave the array
    /// behind exactly as it was and the new annotations unreachable.
    ///
    /// Read through the writer's pending updates first, so annotating a page
    /// that has already been rewritten in this batch sees it as the rewrite
    /// left it.
    static func attach(
        _ annotations: [PDFValue],
        toPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) throws {
        guard let number = page.referenceValue?.number else { throw AnnotationError.notAPage }
        guard !annotations.isEmpty else { return }

        func current(_ object: Int) -> PDFValue { writer.updates[object] ?? file.object(object) }

        var dictionary = current(number).dictionaryValue ?? [:]
        guard !dictionary.isEmpty else { throw AnnotationError.notAPage }

        switch dictionary["Annots"] ?? .null {
        case .null:
            dictionary["Annots"] = .array(annotations)
            writer.set(number, to: .dictionary(dictionary))

        case let .reference(existing, generation):
            if let items = current(existing).arrayValue {
                writer.set(existing, to: .array(items + annotations))
            } else {
                // A reference to something that is not an array. Against the
                // spec and not worth refusing over: what is there is left alone
                // and named from an array the page now states itself, spelled
                // with the generation the page spelled it with.
                dictionary["Annots"] = .array(
                    [.reference(number: existing, generation: generation)] + annotations
                )
                writer.set(number, to: .dictionary(dictionary))
            }

        case let .array(items):
            dictionary["Annots"] = .array(items + annotations)
            writer.set(number, to: .dictionary(dictionary))

        case let single:
            dictionary["Annots"] = .array([single] + annotations)
            writer.set(number, to: .dictionary(dictionary))
        }
    }

    // MARK: - Saying something back

    /// Where a conversation about an annotation stands, spelled the way
    /// `/State` spells it.
    ///
    /// These five are the Review model's, which is the one every reader shows a
    /// conversation under. There is a second, `Marked`, whose two states mean
    /// only "I have looked at this" — a private tick rather than an answer, and
    /// not what a panel with replies in it is for.
    enum Status: String, CaseIterable, Identifiable, Sendable {
        case accepted = "Accepted"
        case rejected = "Rejected"
        case cancelled = "Cancelled"
        case completed = "Completed"
        /// Explicitly nothing, which is not the same as never having said
        /// anything: it is how a status already given is taken back.
        case none = "None"

        var id: String { rawValue }
    }

    /// The state model those five belong to.
    static let reviewModel = "Review"

    /// Something said back to an annotation: a reply, a change of status, or
    /// both at once.
    struct Reply {
        let contents: String
        let author: String
        let status: Status?

        init(_ contents: String, by author: String = "", status: Status? = nil) {
            self.contents = contents.trimmingCharacters(in: .whitespacesAndNewlines)
            self.author = author
            self.status = status
        }

        /// A reply saying nothing and settling nothing, which is a revision
        /// appended to the file for no reason.
        var isEmpty: Bool { contents.isEmpty && status == nil }
    }

    /// Answers an annotation, and hands back the whole file.
    ///
    /// A reply is an annotation like any other — the file keeps conversations
    /// in `/Annots` rather than in some structure of its own — held to its
    /// parent by `/IRT` and standing at the same `/Rect`. `/RT /R` says it is a
    /// reply rather than one of a group; the two are spelled the same way and
    /// mean opposite things to a reader building a thread.
    ///
    /// It is the one annotation written here whose appearance draws nothing,
    /// deliberately. A reply does not appear on the page — it appears in the
    /// conversation under the annotation it answers — and a `/Text` carrying no
    /// `/AP` at all is one a reader is free to draw its own note icon for, so
    /// every reply would stack another icon on top of the one it is answering.
    /// An empty form is how the file says "nothing is drawn here" without
    /// hiding the annotation from the readers that list it.
    ///
    /// A reply given no author is signed the way a note is, rather than left
    /// anonymous: it takes the parent's subject, since it is about the same
    /// thing, and the default author, since it is by whoever is sitting here.
    static func reply(
        _ reply: Reply, to parent: PDFValue, onPage index: Int, in file: PDFFile
    ) throws -> Data {
        guard !reply.isEmpty else { throw PDFIncrementalWriter.WriteError.nothingToWrite }
        guard let number = parent.referenceValue?.number,
              let target = file.object(number).dictionaryValue, isAnnotation(target)
        else { throw AnnotationError.notAnAnnotation }
        guard let page = file.pageReference(at: index) else { throw AnnotationError.notAPage }

        var writer = PDFIncrementalWriter(file: file)
        let rect = self.rect(ofAnnotation: target, in: file)
        let stamp = PDFValue.string(Data(PDFDecorationWriter.stamp(Date()).utf8))
        let author = reply.author.isEmpty ? defaultAuthor : reply.author

        var annotation: [String: PDFValue] = [
            "Type": .name("Annot"),
            "Subtype": .name(Kind.note.rawValue),
            "Rect": rectangle(rect),
            "F": .integer(4),
            // The generation as the file states it, since `/IRT 12 3 R` and
            // `/IRT 12 0 R` name different objects and only one of them exists.
            "IRT": .reference(number: number, generation: file.generation(of: number)),
            "RT": .name("R"),
            "P": page,
            "M": stamp,
            "CreationDate": stamp,
            "NM": uniqueName(),
            "Subj": file.resolve(target["Subj"]).stringBytes.map { .string($0) }
                ?? .string(PDFMetadata.bytes(for: Kind.note.subject)),
            "Open": .bool(false),
            "AP": .dictionary([
                "N": writer.add(.stream(PDFObjectWriter.stream(Data(), extra: [
                    "Type": .name("XObject"),
                    "Subtype": .name("Form"),
                    "FormType": .integer(1),
                    "BBox": rectangle(rect),
                    "Resources": .dictionary([:]),
                ]))),
            ]),
        ]
        if !reply.contents.isEmpty {
            annotation["Contents"] = .string(PDFMetadata.bytes(for: reply.contents))
        }
        if !author.isEmpty {
            annotation["T"] = .string(PDFMetadata.bytes(for: author))
        }
        if let status = reply.status {
            annotation["State"] = .name(status.rawValue)
            annotation["StateModel"] = .name(reviewModel)
        }

        let reference = writer.add(.dictionary(annotation))
        try attach([reference], toPage: page, in: file, into: &writer)
        return try writer.build()
    }

    /// Retypes what an annotation says, leaving the rest of it exactly as it
    /// was.
    ///
    /// `/Contents` and the date it was last touched, and nothing else. The
    /// appearance is not rebuilt, because for every subtype this engine writes
    /// the appearance does not contain the words: a note's icon is an icon
    /// whatever is behind it, and a highlight is a colour over the page's own
    /// text. A `/FreeText` written by something else does draw its contents,
    /// and retyping one here would leave the file saying two different things —
    /// which is why the panel offers this only for what it can account for.
    static func setContents(_ text: String, of annotation: PDFValue, in file: PDFFile) throws -> Data {
        guard let number = annotation.referenceValue?.number,
              var dictionary = file.object(number).dictionaryValue, isAnnotation(dictionary)
        else { throw AnnotationError.notAnAnnotation }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An emptied note is one saying nothing rather than one saying "", the
        // same rule `/Info` follows: a `/Contents ()` is still a contents.
        dictionary["Contents"] = trimmed.isEmpty ? nil : .string(PDFMetadata.bytes(for: trimmed))
        dictionary["M"] = .string(Data(PDFDecorationWriter.stamp(Date()).utf8))

        var writer = PDFIncrementalWriter(file: file)
        writer.set(number, to: .dictionary(dictionary))
        return try writer.build()
    }

    /// Takes annotations out of the document, and everything said back to them.
    ///
    /// A parent takes its replies with it, however deep the chain runs. Leaving
    /// them would leave `/IRT` entries naming an object no page reaches — which
    /// is not a broken file, but is a conversation with its subject removed and
    /// a panel that has to invent somewhere to put it. It takes its pop-up
    /// too: a `/Popup` left behind with a `/Parent` nothing reaches is a
    /// window Acrobat may still open over the page, about nothing, and one
    /// Preflight reports as an annotation whose parent is missing.
    ///
    /// The objects themselves stay in the bytes. An incremental update can only
    /// append, so the way to remove an annotation is to rewrite the array that
    /// reaches it; the dictionary left behind is unreferenced, costs its own
    /// length, and is what makes the delete undoable by stepping back to the
    /// previous revision.
    static func delete(_ annotations: [PDFValue], in file: PDFFile) throws -> Data {
        let doomed = chain(from: Set(annotations.compactMap { $0.referenceValue?.number }), in: file)
        guard !doomed.isEmpty else { throw PDFIncrementalWriter.WriteError.nothingToWrite }

        var writer = PDFIncrementalWriter(file: file)
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            detach(doomed, fromPage: page, in: file, into: &writer)
        }
        return try writer.build()
    }

    /// The annotations named, plus everything that replies to any of them,
    /// plus everything that replies to those — and the pop-up of every one.
    private static func chain(from roots: Set<Int>, in file: PDFFile) -> Set<Int> {
        var doomed = roots
        var settled = roots.isEmpty
        // A conversation is a few deep. The cap is against a file whose `/IRT`
        // entries form a ring, which nothing sane writes and which would
        // otherwise be read until the array stopped growing — which it would,
        // but only after a pass per annotation.
        var rounds = 0
        while !settled, rounds < 64 {
            settled = true
            rounds += 1
            for index in 0 ..< file.pageCount {
                guard let page = file.pageReference(at: index) else { continue }
                for entry in annotations(ofPage: page, in: file) {
                    guard let number = entry.referenceValue?.number, !doomed.contains(number),
                          let dictionary = file.resolve(entry).dictionaryValue,
                          hangsOff(doomed, dictionary)
                    else { continue }
                    doomed.insert(number)
                    settled = false
                    // The pop-up is named from the parent as well as naming
                    // it, and a file may spell only one of the two.
                    if let popup = dictionary["Popup"]?.referenceValue?.number {
                        doomed.insert(popup)
                    }
                }
            }
            for number in Array(doomed) {
                guard let popup = file.object(number).dictionaryValue?["Popup"]?.referenceValue?.number,
                      !doomed.contains(popup)
                else { continue }
                doomed.insert(popup)
                settled = false
            }
        }
        return doomed
    }

    /// Whether an annotation goes with the ones on their way out: a reply to
    /// one of them, or the pop-up window of one of them.
    private static func hangsOff(_ doomed: Set<Int>, _ dictionary: [String: PDFValue]) -> Bool {
        if let parent = dictionary["IRT"]?.referenceValue?.number, doomed.contains(parent) { return true }
        guard dictionary["Subtype"]?.nameValue == "Popup",
              let parent = dictionary["Parent"]?.referenceValue?.number
        else { return false }
        return doomed.contains(parent)
    }

    /// Rewrites one page's `/Annots` without the annotations named.
    ///
    /// The same three shapes `attach` writes into, read the same way round: the
    /// page may state no array, name one that is an object of its own, or hold
    /// one directly. Getting the middle one wrong here rewrites the page and
    /// leaves the array — a file that opens, reads, and still has the
    /// annotation somebody deleted.
    ///
    /// A page nothing was taken from is not written at all, so deleting an
    /// annotation appends one page's worth of change rather than the whole
    /// document's.
    private static func detach(
        _ doomed: Set<Int>,
        fromPage page: PDFValue,
        in file: PDFFile,
        into writer: inout PDFIncrementalWriter
    ) {
        guard let number = page.referenceValue?.number else { return }
        func current(_ object: Int) -> PDFValue { writer.updates[object] ?? file.object(object) }
        guard var dictionary = current(number).dictionaryValue, !dictionary.isEmpty else { return }

        func survivors(_ items: [PDFValue]) -> [PDFValue]? {
            let kept = items.filter { !isDoomed($0, in: doomed, of: file) }
            return kept.count == items.count ? nil : kept
        }

        switch dictionary["Annots"] ?? .null {
        case let .reference(existing, _):
            guard let items = current(existing).arrayValue, let kept = survivors(items) else { return }
            writer.set(existing, to: .array(kept))

        case let .array(items):
            guard let kept = survivors(items) else { return }
            dictionary["Annots"] = .array(kept)
            writer.set(number, to: .dictionary(dictionary))

        // No array, or something in its place that is not one. Either way there
        // is nothing here to take an annotation out of.
        default:
            return
        }
    }

    /// Whether one entry of an `/Annots` is on its way out.
    private static func isDoomed(_ entry: PDFValue, in doomed: Set<Int>, of file: PDFFile) -> Bool {
        if let number = entry.referenceValue?.number { return doomed.contains(number) }
        // An annotation written straight into the array has no number for
        // `chain` to have reached, but it can still be a reply or a pop-up —
        // and one whose parent has gone has nothing left to hang under.
        guard let dictionary = file.resolve(entry).dictionaryValue else { return false }
        return hangsOff(doomed, dictionary)
    }

    /// Whether a dictionary is an annotation at all.
    ///
    /// `/Type /Annot` where it is stated, which it often isn't: the entry is
    /// optional and a great many writers leave it out. What is never left out
    /// is the pair that makes an annotation one — the subtype saying what kind
    /// it is, and the rectangle saying where it is. A font dictionary has a
    /// subtype too, and no rectangle, which is the whole of why this is asked:
    /// an object number arriving from somewhere other than a page's `/Annots`
    /// must not be written over as though it were a note.
    private static func isAnnotation(_ dictionary: [String: PDFValue]) -> Bool {
        if dictionary["Type"]?.nameValue == "Annot" { return true }
        return dictionary["Subtype"]?.nameValue != nil && dictionary["Rect"] != nil
    }

    /// A page's `/Annots` entries as the file wrote them — references kept as
    /// references, since the object number is the whole of an annotation's
    /// identity.
    static func annotations(ofPage page: PDFValue, in file: PDFFile) -> [PDFValue] {
        file.resolve(file.resolve(page).dictionaryValue?["Annots"] ?? .null).asArray
    }

    /// The rectangle an annotation already in the file occupies.
    ///
    /// A `/Rect` is required of every annotation, and a file that leaves one
    /// out is answered with an empty box at the origin rather than refused: a
    /// reply that stands nowhere is still a reply worth keeping, and it is
    /// never drawn anyway.
    private static func rect(ofAnnotation dictionary: [String: PDFValue], in file: PDFFile) -> CGRect {
        let box = file.resolve(dictionary["Rect"] ?? .null).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        guard box.count == 4 else { return .zero }
        return CGRect(
            x: min(box[0], box[2]), y: min(box[1], box[3]),
            width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
        )
    }

    // MARK: - The annotation itself

    /// The dictionary one markup becomes, with its appearance already written,
    /// in the rectangle `rect(for:)` gave it.
    ///
    /// Every markup carries what Acrobat's comments list is built from: who
    /// made it, when, when it was last touched, a name of its own and a
    /// subject. Acrobat writes all of them for every mark it makes, and a
    /// highlight arriving without them shows there under a blank author with
    /// no date, sorted to wherever blanks sort.
    private static func dictionary(
        for markup: Markup,
        in rect: CGRect,
        on page: PDFValue,
        dated stamp: PDFValue,
        into writer: inout PDFIncrementalWriter
    ) -> [String: PDFValue] {
        var annotation: [String: PDFValue] = [
            "Type": .name("Annot"),
            "Subtype": .name(markup.kind.rawValue),
            "Rect": rectangle(rect),
            // Bit 3 is Print. Without it a great many readers show the
            // annotation and leave it off the paper, which is not what anyone
            // means by marking a document up.
            "F": .integer(4),
            "C": components(markup.color),
            "P": page,
            "M": stamp,
            "NM": uniqueName(),
        ]
        if let opacity = markup.opacity { annotation["CA"] = .real(Double(opacity)) }
        if !markup.contents.isEmpty {
            annotation["Contents"] = .string(PDFMetadata.bytes(for: markup.contents))
        }
        if markup.kind.isMarkup {
            let author = markup.author.isEmpty ? defaultAuthor : markup.author
            if !author.isEmpty { annotation["T"] = .string(PDFMetadata.bytes(for: author)) }
            annotation["CreationDate"] = stamp
            annotation["Subj"] = .string(PDFMetadata.bytes(for: markup.kind.subject))
        }

        switch markup.kind {
        case .highlight, .underline, .strikeOut:
            annotation["QuadPoints"] = .array(markup.quads.flatMap(quadPoints))

        case .note:
            annotation["Name"] = .name("Note")
            // Print, and bits 4 and 5 — NoZoom and NoRotate — besides. A note
            // is an icon, not a mark on the page: it stays the same size when
            // the page is magnified and upright when the page is turned, which
            // is how Acrobat writes one and how every reader draws Acrobat's.
            annotation["F"] = .integer(28)
            // The window a reader would pop up beside the icon. Stated shut,
            // because a document that opens with every note already unfolded
            // over the page it annotates is unreadable.
            annotation["Open"] = .bool(false)

        case .ink:
            annotation["InkList"] = .array(markup.strokes.map { stroke in
                .array(stroke.flatMap { [number($0.x), number($0.y)] })
            })
            annotation["BS"] = border(width: markup.width)

        case .square, .circle:
            annotation["BS"] = border(width: markup.width)

        case .link:
            annotation["A"] = .dictionary([
                "S": .name("URI"),
                "URI": .string(uri(markup.action)),
            ])
            // Three zeros: no horizontal corner radius, no vertical, and no
            // width. A link that states no `/Border` at all gets the default
            // `[0 0 1]` instead, which is a black rectangle drawn around every
            // address on the page — and a document that grew a box around each
            // of its own web addresses is one nobody asked for.
            annotation["Border"] = .array([.integer(0), .integer(0), .integer(0)])
        }

        if markup.kind.isDrawn {
            annotation["AP"] = .dictionary([
                "N": writer.add(.stream(appearance(for: markup, in: rect))),
            ])
        }
        return annotation
    }

    /// The entries an annotation carries that describe the annotation itself
    /// rather than the mark: the ones a copy of it must not share.
    ///
    /// A copy on another page is a different annotation with the same
    /// appearance, and needs a name of its own; a structure-tree parent
    /// names the original's place in the tagging, and a copy claiming it
    /// would put two annotations in one slot of the structure.
    static func distinguish(_ copy: inout [String: PDFValue]) {
        if copy["NM"] != nil { copy["NM"] = uniqueName() }
        copy.removeValue(forKey: "StructParent")
    }

    /// A URI as the bytes `/URI` is stated in.
    ///
    /// The entry is an ASCII string and an address read off a page can carry
    /// anything a page can spell — an accented host, a path with a space in it.
    /// Everything outside the printable range goes out percent-encoded, which
    /// is the form a reader can hand straight to a browser rather than bytes it
    /// would have to guess the encoding of. `%` is itself printable and is left
    /// alone, so an address that already arrived encoded is not encoded twice.
    private static func uri(_ address: String) -> Data {
        var out = Data()
        for byte in Array(address.utf8) {
            if byte > 0x20, byte < 0x7F {
                out.append(byte)
            } else {
                out.append(contentsOf: Array(String(format: "%%%02X", byte).utf8))
            }
        }
        return out
    }

    /// The rectangle an annotation occupies, which every reader takes as the
    /// whole of what it may draw in. Nil where there is nothing to draw.
    private static func rect(for markup: Markup) -> CGRect? {
        switch markup.kind {
        case .highlight, .underline, .strikeOut:
            guard let first = markup.quads.first else { return nil }
            return markup.quads.dropFirst().reduce(first) { $0.union($1) }

        case .note, .square, .circle, .link:
            return markup.box.isEmpty ? nil : markup.box

        case .ink:
            let points = markup.strokes.flatMap { $0 }
            guard let first = points.first else { return nil }
            var box = CGRect(origin: first, size: .zero)
            for point in points.dropFirst() {
                box = box.union(CGRect(origin: point, size: .zero))
            }
            // A stroke is centred on its path and capped round at both ends, so
            // the ink reaches half a line width past the points on every side
            // and a rectangle drawn to the points alone clips it. Taken out a
            // whole width rather than half, since a rectangle a shade larger
            // than it needs to be costs nothing and a shade smaller shows.
            return box.insetBy(dx: -markup.width, dy: -markup.width)
        }
    }

    /// The four corners of one quadrilateral, in the order readers agree on
    /// rather than the one the specification states.
    ///
    /// The text says counterclockwise. Acrobat writes upper-left, upper-right,
    /// lower-left, lower-right — the origin-side edge last — and every reader
    /// worth writing for follows Acrobat rather than the text. A file written
    /// the other way round shows highlights turned inside out in some readers
    /// and correctly in others, which is the worst of both.
    private static func quadPoints(_ box: CGRect) -> [PDFValue] {
        [
            number(box.minX), number(box.maxY),
            number(box.maxX), number(box.maxY),
            number(box.minX), number(box.minY),
            number(box.maxX), number(box.minY),
        ]
    }

    /// Moves a text markup onto the boxes its words are in now.
    ///
    /// One that has only slid keeps the appearance it had, whoever drew it: an
    /// appearance is fitted to the rectangle, so it slides with it. One that is
    /// a different shape has it drawn again.
    static func place(
        _ annotation: inout [String: PDFValue], over boxes: [CGRect], from before: [CGRect],
        in file: PDFFile, into writer: inout PDFIncrementalWriter
    ) {
        let whole = boxes.dropFirst().reduce(boxes[0]) { $0.union($1) }
        let was = before.dropFirst().reduce(before.first ?? whole) { $0.union($1) }
        let stated = file.resolve(annotation["Rect"]).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        // As much round the words as there was, which is room for the ends of
        // a highlighter's stroke.
        var rect = whole
        if stated.count == 4, !before.isEmpty {
            let left = min(stated[0], stated[2]), right = max(stated[0], stated[2])
            let low = min(stated[1], stated[3]), high = max(stated[1], stated[3])
            rect = CGRect(
                x: whole.minX - (was.minX - left), y: whole.minY - (was.minY - low),
                width: whole.width + (was.minX - left) + (right - was.maxX),
                height: whole.height + (was.minY - low) + (high - was.maxY)
            )
        }
        annotation["Rect"] = rectangle(rect)
        if !before.isEmpty { annotation["QuadPoints"] = .array(boxes.flatMap(quadPoints)) }

        let slid = boxes.count == before.count && zip(boxes, before).allSatisfy {
            abs($0.width - $1.width) < 0.05
                && abs($0.minX - $1.minX - (boxes[0].minX - before[0].minX)) < 0.05
                && abs($0.minY - $1.minY - (boxes[0].minY - before[0].minY)) < 0.05
        }
        guard !slid, annotation["AP"] != nil else { return }
        guard let kind = file.resolve(annotation["Subtype"]).nameValue.flatMap(Kind.init) else {
            annotation.removeValue(forKey: "AP")
            return
        }
        let color = file.resolve(annotation["C"]).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        let markup = Markup.markup(kind, over: boxes, color: PDFColor.components(color) ?? highlightYellow)
        annotation["AP"] = .dictionary(["N": writer.add(.stream(appearance(for: markup, in: rect)))])
    }

    private static func border(width: CGFloat) -> PDFValue {
        .dictionary(["Type": .name("Border"), "S": .name("S"), "W": number(width)])
    }

    static func rectangle(_ box: CGRect) -> PDFValue {
        .array([number(box.minX), number(box.minY), number(box.maxX), number(box.maxY)])
    }

    private static func components(_ color: PDFColor) -> PDFValue {
        .array([number(color.red), number(color.green), number(color.blue)])
    }

    private static func number(_ value: CGFloat) -> PDFValue { .real(Double(value)) }

    // MARK: - What it looks like

    /// How thick the rule of an underline or a strike-through is, and where it
    /// sits in the box a line of text occupies — both as fractions of that
    /// box's height, so the rule under a heading is heavier than the one under
    /// a footnote.
    ///
    /// A strike-through does not cross the middle of the box. The box takes in
    /// the descenders and whatever leading the line was set with, and a rule
    /// through the middle of that runs below the letters it is meant to cross.
    private static let ruleThickness: CGFloat = 0.07
    private static let underlineHeight: CGFloat = 0.06
    private static let strikeOutHeight: CGFloat = 0.42

    /// The curve that turns four corners into an ellipse. There is no exact
    /// cubic for a circle; this is the constant that makes the error invisible.
    private static let kappa: CGFloat = 0.5523

    /// The form a reader draws in place of the annotation.
    private static func appearance(for markup: Markup, in rect: CGRect) -> PDFStream {
        var dictionary: [String: PDFValue] = [
            "Type": .name("XObject"),
            "Subtype": .name("Form"),
            "FormType": .integer(1),
            "BBox": rectangle(rect),
        ]
        var resources: [String: PDFValue] = [:]
        var body = ""

        switch markup.kind {
        case .highlight:
            // Two things keep the words underneath legible, because readers
            // disagree about which of them to honour. `/CA` is the annotation's
            // own opacity and is applied to the finished form; `/BM /Multiply`
            // is inside the form and darkens the page rather than covering it,
            // so a reader that ignores the first still draws a highlighter and
            // not a block of paint. The transparency group is what makes the
            // opacity apply to the form as a whole: without it, quads that
            // overlap where two lines meet are composited twice and show a
            // darker seam.
            resources["ExtGState"] = .dictionary([
                "BTEgs": .dictionary(["Type": .name("ExtGState"), "BM": .name("Multiply")]),
            ])
            dictionary["Group"] = .dictionary([
                "Type": .name("Group"), "S": .name("Transparency"), "CS": .name("DeviceRGB"),
            ])
            body = "/BTEgs gs\n" + filling(markup.color)
                + markup.quads.map(rectanglePath).joined() + "f\n"

        case .underline, .strikeOut:
            let height = markup.kind == .underline ? underlineHeight : strikeOutHeight
            body = filling(markup.color) + markup.quads.map { quad in
                let thickness = max(0.6, quad.height * ruleThickness)
                return rectanglePath(CGRect(
                    x: quad.minX, y: quad.minY + quad.height * height,
                    width: quad.width, height: thickness
                ))
            }.joined() + "f\n"

        case .note:
            body = icon(in: rect, color: markup.color)

        case .ink:
            body = stroking(markup.color, width: markup.width)
                + markup.strokes.map(strokePath).joined()

        case .square:
            let drawn = inset(rect, by: markup.width / 2)
            body = stroking(markup.color, width: markup.width) + rectanglePath(drawn) + "S\n"

        case .circle:
            let drawn = inset(rect, by: markup.width / 2)
            body = stroking(markup.color, width: markup.width) + ellipsePath(in: drawn) + "S\n"

        case .link:
            // Never asked for — a link is written with no `/AP` at all. Stated
            // rather than left to a `default`, so that a subtype added later
            // has to say what it draws instead of quietly drawing nothing.
            body = ""
        }

        dictionary["Resources"] = .dictionary(resources)
        return PDFObjectWriter.stream(Data(body.utf8), extra: dictionary)
    }

    /// A sticky note's icon: a rounded card in its own colour, outlined and
    /// ruled, which is what every reader draws and what makes one recognisable
    /// as a note rather than as a small yellow square.
    private static func icon(in rect: CGRect, color: PDFColor) -> String {
        let card = inset(rect, by: 1)
        let edge = darkened(color)
        let radius = card.height / 5

        var body = filling(color) + roundedPath(card, radius: radius) + "f\n"
        body += stroking(edge, width: 1) + roundedPath(card, radius: radius) + "S\n"

        // Three rules standing in for the writing on it, the last one short the
        // way a last line is.
        body += stroking(edge, width: max(0.5, card.height / 16))
        for (index, height) in [0.32, 0.5, 0.68].enumerated() {
            let y = card.minY + card.height * CGFloat(height)
            let end = card.maxX - card.width * (index == 2 ? 0.45 : 0.22)
            body += "\(number(card.minX + card.width * 0.22)) \(number(y)) m\n"
            body += "\(number(end)) \(number(y)) l\n"
        }
        return body + "S\n"
    }

    /// A colour dark enough to outline something filled with the colour it came
    /// from, whatever that colour was.
    private static func darkened(_ color: PDFColor) -> PDFColor {
        PDFColor(red: color.red * 0.5, green: color.green * 0.5, blue: color.blue * 0.5)
    }

    /// Shrinks a box without ever turning it inside out, which `insetBy` will
    /// happily do to a box narrower than twice the inset.
    private static func inset(_ box: CGRect, by amount: CGFloat) -> CGRect {
        let shrunk = box.insetBy(dx: min(amount, box.width / 3), dy: min(amount, box.height / 3))
        return shrunk.isEmpty ? box : shrunk
    }

    private static func number(_ value: CGFloat) -> String { PDFObjectWriter.number(value) }

    private static func filling(_ color: PDFColor) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) rg\n"
    }

    /// A stroking colour and the pen that draws it. Round caps and joins,
    /// because everything stroked here is either a hand-drawn line or a shape
    /// whose corners look drawn rather than cut.
    private static func stroking(_ color: PDFColor, width: CGFloat) -> String {
        "\(number(color.red)) \(number(color.green)) \(number(color.blue)) RG\n"
            + "\(number(width)) w\n1 J\n1 j\n"
    }

    private static func rectanglePath(_ box: CGRect) -> String {
        "\(number(box.minX)) \(number(box.minY)) \(number(box.width)) \(number(box.height)) re\n"
    }

    /// One stroke of ink. A stroke of a single point is drawn as a segment to
    /// itself, which a round cap turns into the dot the pen actually left.
    private static func strokePath(_ points: [CGPoint]) -> String {
        guard let first = points.first else { return "" }
        var body = "\(number(first.x)) \(number(first.y)) m\n"
        for point in points.dropFirst() {
            body += "\(number(point.x)) \(number(point.y)) l\n"
        }
        if points.count == 1 {
            body += "\(number(first.x)) \(number(first.y)) l\n"
        }
        return body + "S\n"
    }

    private static func ellipsePath(in box: CGRect) -> String {
        let x = box.midX, y = box.midY
        let rx = box.width / 2, ry = box.height / 2
        let cx = rx * kappa, cy = ry * kappa

        var body = "\(number(x + rx)) \(number(y)) m\n"
        func curve(_ ax: CGFloat, _ ay: CGFloat, _ bx: CGFloat, _ by: CGFloat, _ tx: CGFloat, _ ty: CGFloat) {
            body += "\(number(ax)) \(number(ay)) \(number(bx)) \(number(by)) "
                + "\(number(tx)) \(number(ty)) c\n"
        }
        curve(x + rx, y + cy, x + cx, y + ry, x, y + ry)
        curve(x - cx, y + ry, x - rx, y + cy, x - rx, y)
        curve(x - rx, y - cy, x - cx, y - ry, x, y - ry)
        curve(x + cx, y - ry, x + rx, y - cy, x + rx, y)
        return body + "h\n"
    }

    private static func roundedPath(_ box: CGRect, radius: CGFloat) -> String {
        let r = min(radius, min(box.width, box.height) / 2)
        guard r > 0 else { return rectanglePath(box) }
        let pull = r * (1 - kappa)

        var body = "\(number(box.minX + r)) \(number(box.minY)) m\n"
        func line(_ x: CGFloat, _ y: CGFloat) { body += "\(number(x)) \(number(y)) l\n" }
        func curve(_ ax: CGFloat, _ ay: CGFloat, _ bx: CGFloat, _ by: CGFloat, _ tx: CGFloat, _ ty: CGFloat) {
            body += "\(number(ax)) \(number(ay)) \(number(bx)) \(number(by)) "
                + "\(number(tx)) \(number(ty)) c\n"
        }
        line(box.maxX - r, box.minY)
        curve(box.maxX - pull, box.minY, box.maxX, box.minY + pull, box.maxX, box.minY + r)
        line(box.maxX, box.maxY - r)
        curve(box.maxX, box.maxY - pull, box.maxX - pull, box.maxY, box.maxX - r, box.maxY)
        line(box.minX + r, box.maxY)
        curve(box.minX + pull, box.maxY, box.minX, box.maxY - pull, box.minX, box.maxY - r)
        line(box.minX, box.minY + r)
        curve(box.minX, box.minY + pull, box.minX + pull, box.minY, box.minX + r, box.minY)
        return body + "h\n"
    }
}
