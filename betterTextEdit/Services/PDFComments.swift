import CoreGraphics
import Foundation

/// The annotations a document already carries, read as the conversations they
/// are.
///
/// `PDFAnnotationWriter` is the half that puts marks into a file. This is the
/// half that reads them back out — and it is not the same list. A page's
/// `/Annots` holds everything a reader may draw over the paper: the links in a
/// table of contents, the fields of a form, the pop-up windows that belong to
/// other annotations. None of those is anybody's comment, and a panel that
/// listed them would bury the three notes somebody actually left under four
/// hundred link rectangles.
///
/// The conversation is the file's own. A reply is an annotation whose `/IRT`
/// names the one it answers, and a status is a reply carrying `/State` under
/// the `/StateModel` it belongs to — so the thread is reconstructed rather than
/// stored, and a document annotated in Acrobat and opened here shows the same
/// threads Acrobat shows.
///
/// Read out of the bytes on every ask rather than kept beside them. Every
/// commit replaces the file wholesale, and a `PDFAnnotation` held over from the
/// document it replaced describes an object this file may no longer reach.
enum PDFComments {
    /// One annotation, as much of it as a conversation has anything to say
    /// about.
    struct Comment: Identifiable, Equatable {
        /// The object it is, where it is one of its own.
        ///
        /// An annotation written straight into a page's array rather than
        /// named from it has no number, and nothing can be said back to it: an
        /// `/IRT` names an object, and there is no object here to name. Such a
        /// thing is shown and cannot be replied to, edited or deleted.
        let number: Int?
        /// The generation it carries, which is the other half of what a
        /// reference to it names: `12 3 R` and `12 0 R` are different objects,
        /// and an `/IRT` written at the wrong one names nothing.
        let generation: Int
        let page: Int
        /// Where it sits in its page's `/Annots`, which is the only identity an
        /// unnumbered one has.
        let position: Int

        /// The subtype as the file spells it, whether or not this engine writes
        /// that kind. A document arrives with `/Polygon`, `/Caret` and
        /// `/FileAttachment` in it, and every one of them is a comment somebody
        /// made.
        let subtype: String
        let contents: String
        let author: String
        /// When it was last touched, as the file spells it and as that reads.
        let modified: Date?
        /// The colour a reader draws it in, where it states one.
        let color: PDFColor?
        let rect: CGRect

        /// The annotation this one answers, by object number.
        let inReplyTo: Int?
        /// The state it puts the conversation into, where it is a reply that
        /// does that.
        let status: PDFAnnotationWriter.Status?

        var id: String { number.map { "#\($0)" } ?? "\(page):\(position)" }

        /// Whether the file can be told anything about this one — replied to,
        /// retyped, or taken out.
        var isAddressable: Bool { number != nil }

        /// The reference that names it, for the writer.
        var reference: PDFValue? {
            number.map { .reference(number: $0, generation: generation) }
        }

        /// Whether it is a status and nothing else, which reads as an act
        /// rather than as something somebody said.
        var isStatusOnly: Bool { status != nil && contents.isEmpty }
    }

    /// One conversation: an annotation, and everything said back to it.
    struct Thread: Identifiable {
        /// The annotation the conversation is about.
        let root: Comment
        /// Everything under it, in the order the tree nests them.
        let replies: [Reply]

        var id: String { root.id }
        var page: Int { root.page }

        /// Where the conversation stands, which is what its newest reply with
        /// anything to say about that says.
        ///
        /// Newest by the order the replies sit in the file rather than by their
        /// dates: `/M` is optional, is written by whoever made the reply, and
        /// is a claim rather than a fact — two readers on two machines with two
        /// clocks produce a pair of stamps whose order means nothing. An
        /// `/Annots` is appended to, so its order is the order things happened.
        var status: PDFAnnotationWriter.Status? {
            replies.last { $0.comment.status != nil }?.comment.status
        }
    }

    /// A reply and how far under the root of its thread it hangs.
    struct Reply: Identifiable {
        let comment: Comment
        /// One for a reply to the root, two for a reply to that, and so on.
        let depth: Int

        var id: String { comment.id }
    }

    /// The subtypes that are in `/Annots` and are not anybody's comment.
    ///
    /// A link is a destination, a widget is a form field, and a pop-up is the
    /// window another annotation opens rather than an annotation anybody made.
    /// The rest are the multimedia and prepress kinds, which are apparatus.
    private static let notComments: Set<String> = [
        "Link", "Popup", "Widget", "Movie", "Screen", "PrinterMark", "TrapNet",
        "Watermark", "3D", "Projection", "RichMedia",
    ]

    // MARK: - Reading

    /// Every comment in the document, page by page and in the order each page
    /// states them.
    static func read(_ file: PDFFile) -> [Comment] {
        var out: [Comment] = []
        for index in 0 ..< file.pageCount {
            guard let page = file.pageReference(at: index) else { continue }
            for (position, entry) in PDFAnnotationWriter.annotations(ofPage: page, in: file)
                .enumerated() {
                guard let comment = comment(entry, at: position, onPage: index, in: file) else {
                    continue
                }
                out.append(comment)
            }
        }
        return out
    }

    /// The document's comments gathered into the threads they belong to.
    static func threads(in file: PDFFile) -> [Thread] {
        threads(of: read(file))
    }

    /// The same, from comments already read — which is what makes the
    /// threading checkable without a file to hand.
    static func threads(of comments: [Comment]) -> [Thread] {
        var known = Set<Int>()
        for comment in comments { if let number = comment.number { known.insert(number) } }

        var children: [Int: [Comment]] = [:]
        var roots: [Comment] = []
        for comment in comments {
            // An `/IRT` naming an annotation this document doesn't have is an
            // orphan: the parent was deleted by something that left the reply
            // behind, or the file arrived that way. It stands on its own rather
            // than disappearing, since what it says is still what somebody
            // wrote.
            guard let parent = comment.inReplyTo, known.contains(parent) else {
                roots.append(comment)
                continue
            }
            children[parent, default: []].append(comment)
        }

        var seen = Set<String>()
        var threads: [Thread] = []

        func open(_ root: Comment) {
            guard seen.insert(root.id).inserted else { return }
            var replies: [Reply] = []
            gather(under: root, depth: 1, from: children, seen: &seen, into: &replies)
            threads.append(Thread(root: root, replies: replies))
        }

        for root in roots { open(root) }
        // A file whose `/IRT` entries form a ring has no root among them, and
        // every comment in it would otherwise be in no thread — a panel saying
        // "no comments" over a document with notes on it. Nothing sane writes
        // one; a document that arrives with one still has to be readable, so
        // whatever the roots didn't reach opens a conversation of its own.
        for comment in comments { open(comment) }
        return threads
    }

    /// Walks one annotation's replies, and theirs.
    ///
    /// Depth-first, so a reply to a reply sits under the reply it answers
    /// rather than at the bottom of the thread. `seen` is what stops a comment
    /// appearing twice, and what stops a file whose `/IRT` entries form a ring
    /// being walked until the stack runs out.
    private static func gather(
        under parent: Comment,
        depth: Int,
        from children: [Int: [Comment]],
        seen: inout Set<String>,
        into replies: inout [Reply]
    ) {
        guard depth < 32, let number = parent.number else { return }
        for child in children[number] ?? [] where seen.insert(child.id).inserted {
            replies.append(Reply(comment: child, depth: depth))
            gather(under: child, depth: depth + 1, from: children, seen: &seen, into: &replies)
        }
    }

    private static func comment(
        _ entry: PDFValue, at position: Int, onPage page: Int, in file: PDFFile
    ) -> Comment? {
        guard let dictionary = file.resolve(entry).dictionaryValue, !dictionary.isEmpty,
              let subtype = dictionary["Subtype"]?.nameValue, !notComments.contains(subtype)
        else { return nil }

        func text(_ key: String) -> String {
            guard let bytes = file.resolve(dictionary[key] ?? .null).stringBytes else { return "" }
            return PDFMetadata.string(from: bytes)
        }

        let reference = entry.referenceValue
        // `/M` is when it was last touched and `/CreationDate` when it was
        // made; a reader that shows one date shows the first where there is
        // one, since an edited note is dated by the edit.
        let stamp = text("M").isEmpty ? text("CreationDate") : text("M")

        return Comment(
            number: reference?.number,
            generation: reference?.generation ?? 0,
            page: page,
            position: position,
            subtype: subtype,
            contents: text("Contents"),
            author: text("T"),
            modified: stamp.isEmpty ? nil : PDFMetadata.date(from: stamp),
            color: PDFColor.components(
                file.resolve(dictionary["C"] ?? .null).asArray
                    .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            ),
            rect: rect(dictionary["Rect"], in: file),
            inReplyTo: dictionary["IRT"]?.referenceValue?.number,
            // A `/State` outside the model it belongs to is a state of
            // something else — the `Marked` model's private tick — and is not
            // where this conversation stands.
            status: dictionary["StateModel"]?.nameValue == PDFAnnotationWriter.reviewModel
                ? dictionary["State"]?.nameValue.flatMap(PDFAnnotationWriter.Status.init(rawValue:))
                : nil
        )
    }

    private static func rect(_ value: PDFValue?, in file: PDFFile) -> CGRect {
        let box = file.resolve(value ?? .null).asArray
            .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
        guard box.count == 4 else { return .zero }
        return CGRect(
            x: min(box[0], box[2]), y: min(box[1], box[3]),
            width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
        )
    }

    // MARK: - Whose they are

    private static let authorKey = "pdfCommentAuthor"

    /// The name replies and notes are signed with.
    ///
    /// The account's own to begin with, because that is who is sitting there,
    /// and changeable because a great many people review documents under a name
    /// their Mac has never heard of. Remembered rather than asked for again per
    /// document: it is who you are, not what this file is.
    static var author: String {
        get {
            let saved = UserDefaults.standard.string(forKey: authorKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty ? NSFullUserName() : saved
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            // Cleared rather than stored empty, so emptying the field goes back
            // to the account's name instead of signing everything with nothing.
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: authorKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: authorKey)
            }
        }
    }
}
