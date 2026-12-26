import PDFKit
import SwiftUI

/// The document's comments, grouped by the page they are on, with the
/// conversation under each one.
///
/// The third thing the sidebar can be. The thumbnails are where the document is
/// organised and the bookmarks are how it is navigated; this is where it is
/// discussed — every note, highlight and shape somebody left in the file,
/// whichever application left it, with what was said back to each.
///
/// Nothing here holds a `PDFAnnotation`. Every commit hands back a whole new
/// `PDFDocument` off freshly written bytes, and an annotation object from the
/// one it replaced describes something this file may no longer reach — the same
/// trap the thumbnail column has, answered the same way: what is shown is read
/// out of the session again whenever the document it came from is not the
/// document on screen.
struct PDFCommentsPanel: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState

    @StateObject private var index = PDFCommentIndex()

    /// The name replies are signed with, as the field holds it. Written back to
    /// where it is remembered when the field is done with rather than on every
    /// keystroke, so a half-typed name is never what the next note is signed
    /// with.
    @State private var author = PDFComments.author
    @State private var isNamingAuthor = false
    @FocusState private var namingFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if index.threads.isEmpty {
                nothing
            } else {
                list
            }
        }
        .onChange(of: ObjectIdentifier(session.document), initial: true) { _, _ in
            index.read(from: session)
        }
    }

    // MARK: - Who is speaking

    /// One place to say who you are, rather than a name field on every reply.
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)

            if isNamingAuthor {
                TextField("Your name", text: $author)
                    .textFieldStyle(.roundedBorder)
                    .focused($namingFocus)
                    .onSubmit { finishNaming() }
                    .onChange(of: namingFocus) { _, focused in
                        if !focused { finishNaming() }
                    }
            } else {
                Button {
                    isNamingAuthor = true
                    namingFocus = true
                } label: {
                    Text(author)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("What your replies and notes are signed with. Click to change it.")
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: 30)
    }

    private func finishNaming() {
        PDFComments.author = author
        // Read back rather than kept, so emptying the field shows the account's
        // own name — which is what an emptied one falls back to.
        author = PDFComments.author
        isNamingAuthor = false
    }

    // MARK: - The comments

    private var nothing: some View {
        VStack(spacing: 6) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.title2)
            Text("No comments")
            Text("Highlight some text or leave a note, and it appears here.")
                .font(.caption)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(index.pages, id: \.self) { page in
                    Section {
                        ForEach(index.threads(on: page)) { thread in
                            PDFCommentThreadView(
                                thread: thread, session: session, chrome: chrome, author: author
                            )
                            Divider()
                        }
                    } header: {
                        Text("Page \(page + 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(.bar)
                    }
                }
            }
        }
    }
}

// MARK: - One conversation

/// An annotation, everything said back to it, and the two things that can be
/// said next: a reply, and where the conversation stands.
///
/// The thread opens when it is picked, which is the same act that jumps the
/// page to it — so the reply field and the status picker belong to whichever
/// comment the page is showing, and a column of forty notes is a column of
/// forty notes rather than forty reply boxes.
private struct PDFCommentThreadView: View {
    let thread: PDFComments.Thread
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState
    let author: String

    @State private var reply = ""
    /// The comment whose words are open for retyping, and what has been typed
    /// over them. Only one at a time: a thread with two open fields is one
    /// nobody can tell apart.
    @State private var editing: String?
    @State private var edited = ""

    private var isOpen: Bool { chrome.selectedComment == thread.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row(thread.root, depth: 0)
            if isOpen { actions }
            ForEach(thread.replies) { entry in
                row(entry.comment, depth: entry.depth)
            }
            if isOpen { replyField }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isOpen ? Color.accentColor.opacity(0.1) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { chrome.reveal(thread.root) }
    }

    // MARK: A comment

    @ViewBuilder
    private func row(_ comment: PDFComments.Comment, depth: Int) -> some View {
        Group {
            // A reply that only settles the conversation is an act rather than
            // something somebody said, and reads as one line instead of as a
            // message with nothing in it.
            if comment.isStatusOnly {
                Text(verbatim: "\(who(comment)) marked this \(comment.status?.rawValue ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    glyph(comment)
                    VStack(alignment: .leading, spacing: 2) {
                        if editing == comment.id {
                            retypeField(comment)
                        } else {
                            Text(preview(comment))
                                .font(.callout)
                                .lineLimit(isOpen ? nil : 3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        byline(comment, depth: depth)
                    }
                }
            }
        }
        .padding(.leading, indent(depth))
        .contentShape(Rectangle())
        .contextMenu { menu(for: comment) }
    }

    /// The type glyph in the colour the annotation is drawn in, which is what
    /// makes a column of comments scannable: the shape says what kind of mark
    /// it was, the colour says which of the four highlighters made it.
    private func glyph(_ comment: PDFComments.Comment) -> some View {
        Image(systemName: Self.symbol(for: comment.subtype))
            .font(.system(size: 12))
            .frame(width: 16, height: 16)
            .foregroundStyle(comment.color.map { Color($0) } ?? Color.secondary)
    }

    private func byline(_ comment: PDFComments.Comment, depth: Int) -> some View {
        HStack(spacing: 6) {
            Text(who(comment))
                .lineLimit(1)
                .truncationMode(.tail)
            if let date = comment.modified {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if depth == 0, let status = thread.status, status != .none {
                badge(status)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func badge(_ status: PDFAnnotationWriter.Status) -> some View {
        Text(status.rawValue)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Self.tint(of: status).opacity(0.18), in: Capsule())
            .foregroundStyle(Self.tint(of: status))
    }

    /// The two things worth reaching for on the open conversation: where it
    /// stands, and what becomes of the comment it is about.
    ///
    /// Under the root rather than beside every line, because a status belongs
    /// to the conversation and not to any one message in it — and because a
    /// column of forty notes with a picker on each is a column nobody can read.
    private var actions: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(PDFAnnotationWriter.Status.allCases) { status in
                    Button(status.rawValue) {
                        session.setStatus(status, on: thread.root, as: author)
                    }
                }
            } label: {
                Label(thread.status?.rawValue ?? "Status", systemImage: "checkmark.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Say where this conversation stands")

            Spacer(minLength: 0)

            if canRetype(thread.root) {
                Button("Edit") { beginEditing(thread.root) }
            }
            // No confirmation, and deliberately: this is one step on the same
            // undo stack every other edit lands on, and a dialog in front of
            // something that undoes with one keystroke is a dialog that trains
            // people to dismiss dialogs.
            Button("Delete", role: .destructive) { session.deleteComment(thread.root) }
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .padding(.leading, 22)
        .disabled(!thread.root.isAddressable)
    }

    /// What can be done to one line of the conversation.
    ///
    /// Retyping is offered for your own words only — a note is somebody's
    /// sentence, and putting different words behind their name is not an edit.
    /// Deleting is offered for anything: taking a mark off a document you are
    /// reading is what reading a document is for.
    @ViewBuilder
    private func menu(for comment: PDFComments.Comment) -> some View {
        Button("Edit") { beginEditing(comment) }
            .disabled(!canRetype(comment))
        Button("Delete", role: .destructive) { session.deleteComment(comment) }
            .disabled(!comment.isAddressable)
    }

    private func canRetype(_ comment: PDFComments.Comment) -> Bool {
        comment.isAddressable && !comment.isStatusOnly && who(comment) == author
    }

    private func beginEditing(_ comment: PDFComments.Comment) {
        edited = comment.contents
        editing = comment.id
    }

    private func retypeField(_ comment: PDFComments.Comment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("", text: $edited, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1 ... 6)
                .font(.callout)
                .onSubmit { commitEdit(comment) }
            HStack(spacing: 8) {
                Button("Save") { commitEdit(comment) }
                Button("Cancel") { editing = nil }
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
    }

    private func commitEdit(_ comment: PDFComments.Comment) {
        editing = nil
        session.setComment(edited, on: comment)
    }

    // MARK: Saying something back

    private var replyField: some View {
        HStack(alignment: .bottom, spacing: 4) {
            TextField("Reply", text: $reply, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1 ... 4)
                .font(.callout)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 16))
            }
            .buttonStyle(.plain)
            .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Reply to this comment")
        }
        .padding(.leading, indent(1))
        // Nothing can be said back to an annotation the page holds directly
        // rather than by reference: a reply names its parent by object number,
        // and one written into the array has none.
        .disabled(!thread.root.isAddressable)
    }

    private func send() {
        let text = reply
        reply = ""
        session.reply(text, to: thread.root, as: author)
    }

    // MARK: Spelling

    /// Deeper than a few levels the indent would leave no room for the words it
    /// is indenting, which is the rule the bookmarks column already follows.
    private func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 4)) * 14 }

    private func who(_ comment: PDFComments.Comment) -> String {
        comment.author.isEmpty ? "Anonymous" : comment.author
    }

    /// What the row says when the annotation itself says nothing.
    ///
    /// A highlight almost never carries `/Contents` — it is a colour over words
    /// somebody wanted to come back to, not a message — so a list showing only
    /// what was typed would show a column of blanks.
    private func preview(_ comment: PDFComments.Comment) -> String {
        comment.contents.isEmpty ? Self.name(for: comment.subtype) : comment.contents
    }

    private static func name(for subtype: String) -> String {
        switch subtype {
        case "Highlight": "Highlighted"
        case "Underline": "Underlined"
        case "StrikeOut": "Struck through"
        case "Text": "Note"
        case "FreeText": "Text"
        case "Ink": "Drawing"
        case "Square": "Rectangle"
        case "Circle": "Ellipse"
        default: subtype
        }
    }

    private static func symbol(for subtype: String) -> String {
        switch subtype {
        case "Highlight": "highlighter"
        case "Underline": "underline"
        case "StrikeOut": "strikethrough"
        case "Text": "note.text"
        case "FreeText": "textformat"
        case "Ink": "scribble"
        case "Square": "square"
        case "Circle": "circle"
        case "Line": "line.diagonal"
        case "Polygon", "PolyLine": "hexagon"
        case "Stamp": "seal"
        case "FileAttachment": "paperclip"
        case "Caret": "text.cursor"
        default: "bubble.left"
        }
    }

    private static func tint(of status: PDFAnnotationWriter.Status) -> Color {
        switch status {
        case .accepted: .green
        case .rejected: .red
        case .cancelled: .orange
        case .completed: .blue
        case .none: .secondary
        }
    }
}

// MARK: - What is being shown

/// The document's threads as they were when the document on screen was made.
///
/// Reading them walks every page's `/Annots`, which is not something to do
/// inside a view update — and there is no reason to: the answer only changes
/// when the document does. So it is read once per document, keyed to the object
/// itself, exactly as the thumbnails are.
@MainActor
private final class PDFCommentIndex: ObservableObject {
    @Published private(set) var threads: [PDFComments.Thread] = []
    private var source: ObjectIdentifier?

    /// The pages that have anything on them, in order.
    var pages: [Int] {
        var seen = Set<Int>()
        return threads.map(\.page).filter { seen.insert($0).inserted }
    }

    func threads(on page: Int) -> [PDFComments.Thread] {
        threads.filter { $0.page == page }
    }

    func read(from session: PDFEditSession) {
        let document = ObjectIdentifier(session.document)
        guard source != document else { return }
        source = document
        threads = session.comments
    }
}

private extension Color {
    init(_ color: PDFColor) {
        self.init(red: color.red, green: color.green, blue: color.blue)
    }
}
