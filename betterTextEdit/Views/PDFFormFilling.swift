import AppKit
import SwiftUI

/// The strip under the page while the document's own form is being filled in.
///
/// It says what the mode is for, offers the tint that makes the boxes findable,
/// and steps through the fields in the order the file states them — which for a
/// long form is the only way to be sure none was missed, since a field can be
/// anywhere on any page and several of them are a few points across.
struct PDFFormBar: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $chrome.highlightsFields) {
                Label("Highlight Fields", systemImage: "square.on.square.dashed")
            }
            .toggleStyle(.button)
            .help("Tint every box on the page that can be filled in")

            Divider().frame(height: 16)

            Button {
                chrome.goToField(-1, among: fields, in: session)
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("The field before this one")
            .disabled(fillable < 2)

            Button {
                chrome.goToField(1, among: fields, in: session)
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("The next field")
            .disabled(fillable < 2)

            Spacer(minLength: 12)

            Text(hint)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Button("Done") { chrome.isFillingForm = false }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fields: [PDFFormReader.Field] { session.formFields }

    /// How many of them anybody can actually answer, which is what the two
    /// chevrons step through and what the count is worth printing about.
    private var fillable: Int { fields.count(where: \.isFillable) }

    private var hint: String {
        guard fillable > 0 else {
            return "This form’s fields are all locked or waiting for a signature."
        }
        return "Click a box to fill it in. \(fillable) \(fillable == 1 ? "field" : "fields") in this form."
    }
}

// MARK: - The field a click opens

/// The box a value is typed into, laid over the widget it belongs to.
///
/// Placed exactly over the field's own rectangle and drawn in the system's
/// field colours rather than the page's, so that what is being typed is plainly
/// a control and what is on the paper underneath is plainly the form. The
/// paragraph editor takes the opposite side of that trade — it is a live
/// preview of set type — and this is not: the value's real size, face and
/// placement are worked out from the rectangle at the moment it is written, and
/// approximating that on screen would be a preview of something else.
///
/// Return commits, Escape abandons, Tab finishes the field the way it does in
/// every other form. And — unlike the paragraph editor — losing focus commits
/// too: there is no format bar to reach for here, so a click anywhere else is
/// somebody moving on, and a form that silently drops what was typed on the way
/// is worse than one that guesses.
final class PDFFormFieldEditor: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    /// Whether Return breaks the line rather than finishing the field.
    var takesLineBreaks = false

    override func scrollWheel(with event: NSEvent) { (superview as? PDFEditingCanvas)?.pdfView.pass(event) }
    override func magnify(with event: NSEvent) { (superview as? PDFEditingCanvas)?.pdfView.pass(event) }

    /// Set while the field is being torn down, so the commit that focus loss
    /// would otherwise trigger doesn't run a second time on the way out.
    var isClosing = false

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(
            size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude)
        )
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false

        super.init(frame: .zero, textContainer: container)
        textContainerInset = .zero
        drawsBackground = true
        isRichText = false
        isEditable = true
        isSelectable = true
        allowsUndo = true
        isVerticallyResizable = false
        isHorizontallyResizable = false
        focusRingType = .none
        // A form is filled in with names, numbers and addresses, and a machine
        // that turns a hyphen into a dash in a postcode has changed the answer.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func insertNewline(_ sender: Any?) {
        guard takesLineBreaks else {
            onCommit?()
            return
        }
        super.insertNewline(sender)
    }

    /// Option-Return, which finishes a field of several lines — the one that
    /// has spent plain Return on breaking them.
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        guard takesLineBreaks else {
            super.insertNewline(sender)
            return
        }
        onCommit?()
    }

    /// Tab is how anybody moves through a form, so it finishes this field
    /// rather than putting a tab character into somebody's name.
    override func insertTab(_ sender: Any?) { onCommit?() }
    override func insertBacktab(_ sender: Any?) { onCommit?() }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// Focus moving elsewhere finishes the field.
    ///
    /// Deferred by a turn of the run loop rather than done here: what commits
    /// replaces the document and takes this view out of the hierarchy, and
    /// doing that while AppKit is still handing the keyboard over leaves the
    /// window pointing at a view that has gone.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        guard resigned, !isClosing else { return resigned }
        isClosing = true
        DispatchQueue.main.async { [weak self] in self?.onCommit?() }
        return resigned
    }
}
