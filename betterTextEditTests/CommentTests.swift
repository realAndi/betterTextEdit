import CoreGraphics
import Foundation
import PDFKit
import Testing

/// The conversation a PDF keeps about itself: replies, statuses, retyping, and
/// taking a comment back out.
///
/// None of this is a structure of the application's. A reply is an annotation
/// whose `/IRT` names the one it answers; a status is a reply carrying `/State`
/// under `/StateModel /Review`. So the thread is not stored anywhere — it is
/// reconstructed from what the file already says, and a document threaded in
/// Acrobat threads the same way here. That is the promise this suite is for,
/// and it fails silently otherwise: an `/IRT` written at the wrong generation,
/// or a reply the panel invents and the file never spelled, produces a
/// conversation that is perfectly readable in betterTextEdit and empty in
/// everything else.
///
/// Deleting is the other half, and the dangerous one. `/Annots` is three
/// different writes wearing one name — absent, an array of the page's own, or
/// an array that is an object — and taking an annotation out of the middle one
/// by rewriting the page leaves the array exactly as it was: a file that opens,
/// reads, and still has the comment somebody deleted. All three are stated
/// below.
@Suite("Comments")
struct CommentTests {
    // MARK: - Fixtures

    /// The note every conversation here is about.
    private static let note = PDFValue.reference(number: 6, generation: 0)

    private static let noteBody = """
    << /Type /Annot /Subtype /Text /Rect [300 692 320 712] /F 4 /C [1 0.82 0.29] \
    /Contents (Check this figure.) /T (A Reader) /M (D:20240102030405+00'00') \
    /Name /Note /Open false >>
    """

    private static let body = """
    BT
    /F1 12 Tf
    72 700 Td
    (There is something on this page worth talking about.) Tj
    ET
    """

    /// One page holding its annotations in an array written into the page
    /// itself — object 6 is the note.
    private static func direct(generation: Int = 0) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [6 \(generation) R] >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            noteBody,
        ], generations: [0, 0, 0, 0, 0, generation]).data()
    }

    /// One page naming an array that is an object of its own — the shape every
    /// file written by Acrobat has, and the one where rewriting the page
    /// instead of the array loses the deletion.
    private static func indirect(generation: Int = 0) -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots 7 \(generation) R >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            noteBody,
            "[6 0 R]",
        ], generations: [0, 0, 0, 0, 0, 0, generation]).data()
    }

    /// One page with no `/Annots` at all, and therefore nothing to delete.
    private static func bare() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]).data()
    }

    /// A page carrying everything that is in an `/Annots` and is nobody's
    /// comment, beside one that is.
    private static func mixed() -> Data {
        HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R \
            /Annots [6 0 R 7 0 R 8 0 R 9 0 R] >>
            """,
            HandBuiltPDF.stream("", body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            noteBody,
            "<< /Type /Annot /Subtype /Link /Rect [72 700 300 712] >>",
            "<< /Type /Annot /Subtype /Popup /Rect [340 660 500 760] /Parent 6 0 R >>",
            "<< /Type /Annot /Subtype /Widget /Rect [72 100 200 120] /FT /Tx >>",
        ]).data()
    }

    // MARK: - Reading the file back

    /// A page's annotations in the file as it now stands, read out of the bytes
    /// rather than out of PDFKit.
    private struct Read {
        let file: PDFFile
        let page: PDFValue
        /// `/Annots` exactly as the file states it — references kept as
        /// references, since an object number is the whole of an annotation's
        /// identity.
        let entries: [PDFValue]
        let annotations: [[String: PDFValue]]
        /// The ones that are objects of their own, with their numbers.
        let objects: [(number: Int, dictionary: [String: PDFValue])]

        init?(data: Data, page index: Int = 0) {
            guard let file = try? PDFFile(data: data), let page = file.pageReference(at: index)
            else { return nil }
            self.file = file
            self.page = page
            entries = PDFAnnotationWriter.annotations(ofPage: page, in: file)
            annotations = entries.compactMap { file.resolve($0).dictionaryValue }
            objects = entries.compactMap { entry in
                guard let number = entry.referenceValue?.number,
                      let dictionary = file.resolve(entry).dictionaryValue
                else { return nil }
                return (number, dictionary)
            }
        }

        var replies: [[String: PDFValue]] { annotations.filter { $0["IRT"] != nil } }

        /// The one the fixtures came with.
        var parent: [String: PDFValue] { file.object(6).dictionaryValue ?? [:] }

        func text(_ value: PDFValue?) -> String {
            guard let bytes = file.resolve(value ?? .null).stringBytes else { return "" }
            return PDFMetadata.string(from: bytes)
        }

        func numbers(_ value: PDFValue?) -> [CGFloat] {
            file.resolve(value ?? .null).asArray.compactMap {
                file.resolve($0).doubleValue.map { CGFloat($0) }
            }
        }
    }

    private static func reply(
        _ text: String,
        by author: String = "A Reviewer",
        status: PDFAnnotationWriter.Status? = nil,
        to parent: PDFValue = note,
        in document: Data
    ) throws -> Data {
        try PDFAnnotationWriter.reply(
            PDFAnnotationWriter.Reply(text, by: author, status: status),
            to: parent, onPage: 0, in: PDFFile(data: document)
        )
    }

    // MARK: - Saying something back

    @Test("A reply names the annotation it answers, and stands where it stands")
    func replyNamesItsParent() throws {
        let original = Self.direct()
        let updated = try Self.reply("Agreed — that figure is from the wrong quarter.", in: original)
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Read(data: updated))
        #expect(read.annotations.count == 2, "the reply did not reach the page")
        let reply = try #require(read.replies.first)

        #expect(reply["Subtype"]?.nameValue == "Text")
        #expect(reply["IRT"]?.referenceValue?.number == 6, "the reply answers nothing")
        // `/R` is a reply; `/Group` is one of a set of annotations moved
        // together. The two are spelled in the same entry and mean opposite
        // things to a reader building a thread.
        #expect(reply["RT"]?.nameValue == "R")
        #expect(read.text(reply["Contents"]) == "Agreed — that figure is from the wrong quarter.")
        #expect(read.text(reply["T"]) == "A Reviewer")
        // A reply stands where the annotation it answers stands, which is what
        // a reader that draws threads beside the page lines them up by.
        #expect(read.numbers(reply["Rect"]) == read.numbers(read.parent["Rect"]))
        #expect(PDFMetadata.date(from: read.text(reply["M"])) != nil, "the reply is undated")
    }

    @Test("A reply names its parent at the generation the file gave it")
    func replyNamesTheGeneration() throws {
        let original = Self.direct(generation: 4)
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 6) == 4, "the fixture is not generational")

        let updated = try PDFAnnotationWriter.reply(
            PDFAnnotationWriter.Reply("Noted.", by: "A Reviewer"),
            to: .reference(number: 6, generation: 4), onPage: 0, in: file
        )
        let read = try #require(Read(data: updated))
        let reply = try #require(read.replies.first)
        // `12 3 R` and `12 0 R` name different objects, and only one of them is
        // in this file — a reply written at generation zero answers nothing.
        #expect(reply["IRT"]?.referenceValue?.generation == 4)
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }

    @Test("A reply with nothing in it is no revision at all")
    func emptyRepliesAreRefused() throws {
        let file = try PDFFile(data: Self.direct())
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFAnnotationWriter.reply(
                PDFAnnotationWriter.Reply("   ", by: "A Reviewer"),
                to: Self.note, onPage: 0, in: file
            )
        }
    }

    @Test("A reply is not drawn on the page")
    func replyDrawsNothing() throws {
        let original = Self.direct()
        let updated = try Self.reply("This is not for the page.", in: original)

        // The specification is explicit that a reply appears in the
        // conversation under its parent rather than on the paper — and a
        // `/Text` carrying no appearance at all is one a reader may draw its
        // own note icon for, which would stack another icon on the one being
        // answered with every reply. So the reply carries an appearance that
        // paints nothing, and the only way to check that is to look at the page.
        let before = try #require(RenderedPage(data: original, page: 0))
        let after = try #require(RenderedPage(data: updated, page: 0))
        #expect(
            after.differences(from: before, ignoring: .zero) == 0,
            "the reply was drawn on the page it was made about"
        )
    }

    // MARK: - Where the conversation stands

    @Test("A status is a reply the file itself can be read for")
    func statusIsWritten() throws {
        let original = Self.direct()
        let updated = try Self.reply("", status: .accepted, in: original)
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Read(data: updated))
        let status = try #require(read.replies.first)
        #expect(status["State"]?.nameValue == "Accepted")
        #expect(status["StateModel"]?.nameValue == "Review")
        #expect(status["IRT"]?.referenceValue?.number == 6)
        // A status settles the conversation rather than adding to it, and an
        // empty `/Contents` is a message saying nothing rather than no message.
        #expect(status["Contents"] == nil)
        #expect(read.text(status["T"]) == "A Reviewer")
    }

    @Test("The status a thread stands at is the newest one said about it")
    func newestStatusWins() throws {
        var data = try Self.reply("", status: .rejected, in: Self.direct())
        data = try Self.reply("On second thought.", by: "A Reviewer", status: .accepted, in: data)

        let file = try PDFFile(data: data)
        let threads = PDFComments.threads(in: file)
        #expect(threads.count == 1, "the statuses were read as conversations of their own")
        #expect(threads[0].status == .accepted)
        #expect(threads[0].replies.count == 2)
        // The first is an act and the second is both — one of them reads as a
        // line about what somebody did, the other as something they said.
        #expect(threads[0].replies[0].comment.isStatusOnly)
        #expect(!threads[0].replies[1].comment.isStatusOnly)
    }

    @Test("A status outside the model it belongs to is not where this stands")
    func statusOutsideItsModelIsIgnored() throws {
        let data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Contents 4 0 R /Annots [6 0 R 7 0 R] >>
            """,
            HandBuiltPDF.stream("", Self.body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            Self.noteBody,
            // The other state model, whose two states mean "I have looked at
            // this" — a private tick, not an answer to anybody.
            """
            << /Type /Annot /Subtype /Text /Rect [300 692 320 712] /IRT 6 0 R /RT /R \
            /StateModel (Marked) /State /Marked /T (A Reader) >>
            """,
        ]).data()

        let threads = PDFComments.threads(in: try PDFFile(data: data))
        #expect(threads.count == 1)
        #expect(threads[0].replies.count == 1, "the tick was not read as a reply")
        #expect(threads[0].status == nil, "a private tick was read as an answer")
    }

    // MARK: - Retyping

    @Test("Retyping a comment survives being reopened, and disturbs nothing else")
    func contentsAreRewritten() throws {
        let original = Self.direct()
        let updated = try PDFAnnotationWriter.setContents(
            "The figure is right; the caption isn’t.", of: Self.note, in: PDFFile(data: original)
        )
        #expect(updated.prefix(original.count) == original, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(updated, pages: 1))

        let read = try #require(Read(data: updated))
        #expect(read.annotations.count == 1, "retyping a comment added one")
        let note = read.parent
        #expect(read.text(note["Contents"]) == "The figure is right; the caption isn’t.")
        // Everything the annotation was is still what it is.
        #expect(read.numbers(note["Rect"]) == [300, 692, 320, 712])
        #expect(read.text(note["T"]) == "A Reader")
        #expect(note["Name"]?.nameValue == "Note")
        #expect(note["Subtype"]?.nameValue == "Text")
        #expect(read.numbers(note["C"]) == [1, 0.82, 0.29])
        // Except when it was last touched, which is what that entry is for.
        #expect(read.text(note["M"]) != "D:20240102030405+00'00'")
        #expect(PDFMetadata.date(from: read.text(note["M"])) != nil, "the new date won't read")
    }

    @Test("A retyped comment keeps the generation it was written at")
    func retypingKeepsTheGeneration() throws {
        let original = Self.direct(generation: 4)
        let updated = try PDFAnnotationWriter.setContents(
            "Rewritten.", of: .reference(number: 6, generation: 4), in: PDFFile(data: original)
        )
        let appended = String(decoding: updated.dropFirst(original.count), as: UTF8.self)
        #expect(appended.contains("6 4 obj"), "the annotation went out at a generation nothing names")

        let read = try #require(Read(data: updated))
        #expect(!read.file.isRepaired, "the appended section did not read back")
        #expect(read.file.generation(of: 6) == 4, "the rewrite changed the annotation's identity")
        #expect(read.text(read.parent["Contents"]) == "Rewritten.")
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }

    @Test("Emptying a comment leaves it saying nothing rather than saying nothing at length")
    func emptiedContentsAreRemoved() throws {
        let updated = try PDFAnnotationWriter.setContents(
            "   ", of: Self.note, in: PDFFile(data: Self.direct())
        )
        let read = try #require(Read(data: updated))
        // A `/Contents ()` is still a contents, and a reader would show an
        // empty message where there is none.
        #expect(read.parent["Contents"] == nil)
        #expect(PageUnderTest.reopens(updated, pages: 1))
    }

    @Test("Something that is not an annotation is refused rather than written over")
    func retypingSomethingElseIsRefused() throws {
        let file = try PDFFile(data: Self.direct())
        // Object 5 is the font.
        #expect(throws: PDFAnnotationWriter.AnnotationError.self) {
            _ = try PDFAnnotationWriter.setContents(
                "Not a comment.", of: .reference(number: 5, generation: 0), in: file
            )
        }
    }

    // MARK: - Taking one back out

    @Test("Deleting a comment takes its whole conversation with it")
    func deleteTakesTheReplies() throws {
        var data = try Self.reply("First.", in: Self.direct())
        let first = try #require(Read(data: data)?.objects.first { $0.dictionary["IRT"] != nil })
        data = try Self.reply(
            "Reply to the reply.",
            to: .reference(number: first.number, generation: 0),
            in: data
        )

        let before = try #require(Read(data: data))
        #expect(before.annotations.count == 3, "the conversation was not built")

        let deleted = try PDFAnnotationWriter.delete([Self.note], in: PDFFile(data: data))
        #expect(deleted.prefix(data.count) == data, "the original is no longer a prefix")
        #expect(PageUnderTest.reopens(deleted, pages: 1))

        let after = try #require(Read(data: deleted))
        #expect(after.annotations.isEmpty, "the conversation outlived what it was about")
        #expect(PDFComments.threads(in: after.file).isEmpty)
        // PDFKit's own count, off the same bytes.
        #expect(PDFDocument(data: deleted)?.page(at: 0)?.annotations.isEmpty == true)
    }

    @Test("Deleting a reply leaves the comment it was about")
    func deletingAReplyLeavesTheParent() throws {
        let data = try Self.reply("A passing thought.", in: Self.direct())
        let reply = try #require(Read(data: data)?.objects.first { $0.dictionary["IRT"] != nil })

        let deleted = try PDFAnnotationWriter.delete(
            [.reference(number: reply.number, generation: 0)], in: PDFFile(data: data)
        )
        let after = try #require(Read(data: deleted))
        #expect(after.annotations.count == 1)
        #expect(after.text(after.parent["Contents"]) == "Check this figure.")
        #expect(PageUnderTest.reopens(deleted, pages: 1))
    }

    // MARK: - /Annots, which is three writes wearing one name

    @Test("An array written into the page is rewritten without the comment")
    func directAnnotsSurviveADelete() throws {
        let original = Self.direct()
        let deleted = try PDFAnnotationWriter.delete([Self.note], in: PDFFile(data: original))
        #expect(PageUnderTest.reopens(deleted, pages: 1))

        let read = try #require(Read(data: deleted))
        #expect(read.entries.isEmpty, "the page still names the comment")
        #expect(read.file.resolve(read.page).dictionaryValue?["Annots"] != nil,
                "the page lost the entry rather than the annotation")
    }

    @Test("An array of its own is rewritten rather than the page")
    func indirectAnnotsSurviveADelete() throws {
        let original = Self.indirect()
        let deleted = try PDFAnnotationWriter.delete([Self.note], in: PDFFile(data: original))
        #expect(PageUnderTest.reopens(deleted, pages: 1))

        let read = try #require(Read(data: deleted))
        #expect(read.entries.isEmpty, "the comment is still in the array")
        // The page goes on naming the same array. Rewriting the page instead
        // would leave object 7 exactly as it was — a file that opens, reads,
        // and still has the comment somebody deleted.
        let stated = try #require(read.file.resolve(read.page).dictionaryValue?["Annots"])
        #expect(stated.referenceValue?.number == 7, "the page stopped naming its own array")
        #expect(read.file.object(7).arrayValue?.isEmpty == true)
    }

    @Test("A rewritten array of its own keeps the generation it was written at")
    func indirectAnnotsKeepTheirGeneration() throws {
        let original = Self.indirect(generation: 3)
        let file = try PDFFile(data: original)
        #expect(file.generation(of: 7) == 3, "the fixture is not generational")

        let deleted = try PDFAnnotationWriter.delete([Self.note], in: file)
        let appended = String(decoding: deleted.dropFirst(original.count), as: UTF8.self)
        #expect(appended.contains("7 3 obj"), "the array went out at a generation nothing names")

        let read = try #require(Read(data: deleted))
        #expect(!read.file.isRepaired, "the appended section did not read back")
        #expect(read.file.generation(of: 7) == 3)
        #expect(read.entries.isEmpty)
        #expect(PageUnderTest.reopens(deleted, pages: 1))
    }

    @Test("A page with no /Annots has nothing to delete, and is not written")
    func absentAnnotsAreLeftAlone() throws {
        let file = try PDFFile(data: Self.bare())
        // Not an error anybody needs telling about — but not a revision either:
        // an appended section that changes nothing is a document with something
        // to save and nothing in it.
        #expect(throws: PDFIncrementalWriter.WriteError.self) {
            _ = try PDFAnnotationWriter.delete(
                [.reference(number: 6, generation: 0)], in: file
            )
        }
    }

    @Test("A delete touches only the pages it takes something from")
    func untouchedPagesAreNotRewritten() throws {
        let original = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 7 0 R] /Count 2 /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [6 0 R] >>",
            HandBuiltPDF.stream("", Self.body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            Self.noteBody,
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [8 0 R] >>",
            Self.noteBody,
        ]).data()

        let deleted = try PDFAnnotationWriter.delete([Self.note], in: PDFFile(data: original))
        #expect(PageUnderTest.reopens(deleted, pages: 2))

        let appended = String(decoding: deleted.dropFirst(original.count), as: UTF8.self)
        #expect(!appended.contains("7 0 obj"), "a page nothing was taken from was rewritten")

        #expect(try #require(Read(data: deleted, page: 0)).entries.isEmpty)
        #expect(try #require(Read(data: deleted, page: 1)).entries.count == 1)
    }

    // MARK: - What the panel is shown

    @Test("Everything about a comment comes off the annotation itself")
    func commentsAreReadFromTheFile() throws {
        let comments = PDFComments.read(try PDFFile(data: Self.direct()))
        #expect(comments.count == 1)
        let comment = try #require(comments.first)

        #expect(comment.number == 6)
        #expect(comment.page == 0)
        #expect(comment.subtype == "Text")
        #expect(comment.contents == "Check this figure.")
        #expect(comment.author == "A Reader")
        #expect(comment.rect == CGRect(x: 300, y: 692, width: 20, height: 20))
        #expect(comment.color?.matches(PDFColor(red: 1, green: 0.82, blue: 0.29)) == true)
        #expect(comment.isAddressable)
        #expect(comment.inReplyTo == nil)

        // `D:20240102030405+00'00'`, which is the form every writer gets the
        // first half of right and the offset of wrong.
        let date = try #require(comment.modified)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        #expect(calendar.component(.year, from: date) == 2024)
        #expect(calendar.component(.month, from: date) == 1)
        #expect(calendar.component(.hour, from: date) == 3)
    }

    @Test("What is in /Annots and is nobody's comment is not one")
    func apparatusIsNotACommment() throws {
        let comments = PDFComments.read(try PDFFile(data: Self.mixed()))
        // A link is a destination, a widget is a form field, and a pop-up is
        // the window another annotation opens. A column listing them would bury
        // the one note somebody left under the table of contents.
        #expect(comments.map(\.subtype) == ["Text"])
    }

    @Test("An annotation the page holds directly is shown and cannot be answered")
    func unnumberedAnnotationsAreReadOnly() throws {
        let data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R \
            /Annots [<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /Contents (In the page.) >>] >>
            """,
            HandBuiltPDF.stream("", Self.body),
        ]).data()

        let comments = PDFComments.read(try PDFFile(data: data))
        #expect(comments.count == 1)
        // There is no object for an `/IRT` to name, so nothing can be said back
        // to it and nothing can be taken out of an array without it.
        #expect(comments[0].number == nil)
        #expect(!comments[0].isAddressable)
        #expect(comments[0].reference == nil)
        #expect(comments[0].contents == "In the page.")
    }

    // MARK: - Building the tree

    @Test("Replies nest under the reply they answer, not under the thread")
    func repliesNest() throws {
        var data = try Self.reply("First.", in: Self.direct())
        let first = try #require(Read(data: data)?.objects.first { $0.dictionary["IRT"] != nil })
        data = try Self.reply(
            "Under the first.", to: .reference(number: first.number, generation: 0), in: data
        )
        data = try Self.reply("Under the note.", in: data)

        let threads = PDFComments.threads(in: try PDFFile(data: data))
        #expect(threads.count == 1, "a reply was read as a conversation of its own")
        let thread = try #require(threads.first)
        #expect(thread.root.number == 6)
        #expect(thread.replies.map(\.comment.contents) == [
            "First.", "Under the first.", "Under the note.",
        ])
        // Depth-first, so a reply to a reply sits under the reply it answers
        // rather than at the bottom of the thread.
        #expect(thread.replies.map(\.depth) == [1, 2, 1])
    }

    @Test("A reply whose parent this document doesn't have stands on its own")
    func orphanedRepliesGoTopLevel() throws {
        let data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Contents 4 0 R /Annots [6 0 R] >>
            """,
            HandBuiltPDF.stream("", Self.body),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            // `/IRT` naming an object this document does not reach: the parent
            // was deleted by something that left the reply behind.
            """
            << /Type /Annot /Subtype /Text /Rect [300 692 320 712] /IRT 40 0 R /RT /R \
            /Contents (Left behind.) /T (A Reader) >>
            """,
        ]).data()

        let threads = PDFComments.threads(in: try PDFFile(data: data))
        // What it says is still what somebody wrote, so it is shown rather than
        // dropped for having nowhere to hang.
        #expect(threads.count == 1)
        #expect(threads[0].root.contents == "Left behind.")
        #expect(threads[0].replies.isEmpty)
    }

    @Test("A ring of replies is read rather than followed forever")
    func cyclicRepliesTerminate() throws {
        let data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] \
            /Contents 4 0 R /Annots [5 0 R 6 0 R] >>
            """,
            HandBuiltPDF.stream("", Self.body),
            "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /IRT 6 0 R /Contents (A) >>",
            "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /IRT 5 0 R /Contents (B) >>",
        ]).data()

        // Nothing sane writes this, and every annotation in it has a parent —
        // so neither is a root and the tree has nowhere to start. What must not
        // happen is the pair vanishing: a column saying "no comments" over a
        // page with two notes on it is worse than a thread nested oddly.
        let threads = PDFComments.threads(in: try PDFFile(data: data))
        #expect(threads.count == 1)
        #expect(threads[0].root.contents == "A")
        #expect(threads[0].replies.map(\.comment.contents) == ["B"])
    }

    @Test("A conversation is built, answered, settled and taken back out, a revision at a time")
    func theWholeConversation() throws {
        // Every step is what the session commits: one incremental update, with
        // the file it was made from still a prefix of it, and a document PDFKit
        // and the engine both reopen. A step that isn't is one the session
        // would throw away rather than put on screen.
        func step(_ made: Data, from original: Data) throws {
            #expect(made.prefix(original.count) == original, "the original is no longer a prefix")
            #expect(PageUnderTest.reopens(made, pages: 1))
        }

        var data = Self.direct()
        var previous = data

        data = try Self.reply("Which quarter is this?", by: "A Reviewer", in: data)
        try step(data, from: previous)
        previous = data

        data = try PDFAnnotationWriter.setContents(
            "Check this figure — which quarter?", of: Self.note, in: PDFFile(data: data)
        )
        try step(data, from: previous)
        previous = data

        data = try Self.reply("", by: "A Reader", status: .completed, in: data)
        try step(data, from: previous)
        previous = data

        let settled = PDFComments.threads(in: try PDFFile(data: data))
        #expect(settled.count == 1)
        #expect(settled[0].root.contents == "Check this figure — which quarter?")
        #expect(settled[0].replies.count == 2)
        #expect(settled[0].status == .completed)

        data = try PDFAnnotationWriter.delete([Self.note], in: PDFFile(data: data))
        try step(data, from: previous)
        #expect(PDFComments.threads(in: try PDFFile(data: data)).isEmpty)
        // Four revisions, four steps to undo — not one write that quietly did
        // several things.
        #expect(
            String(decoding: data, as: UTF8.self)
                .components(separatedBy: "startxref").count - 1 == 5
        )
    }

    @Test("Comments are grouped by the page they are on, in reading order")
    func commentsCarryTheirPage() throws {
        let data = HandBuiltPDF(objects: [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 /MediaBox [0 0 612 792] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [6 0 R] >>",
            HandBuiltPDF.stream("", Self.body),
            "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [7 0 R] >>",
            "<< /Type /Annot /Subtype /Text /Rect [10 10 30 30] /Contents (On the first.) >>",
            "<< /Type /Annot /Subtype /Highlight /Rect [10 10 30 30] /C [1 1 0] >>",
        ]).data()

        let comments = PDFComments.read(try PDFFile(data: data))
        #expect(comments.map(\.page) == [0, 1])
        #expect(comments.map(\.subtype) == ["Text", "Highlight"])
        // A highlight almost never carries `/Contents` — it is a colour over
        // words somebody wanted to come back to, not a message — and is still
        // a comment worth listing.
        #expect(comments[1].contents.isEmpty)
    }
}
