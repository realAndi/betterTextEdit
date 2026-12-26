import SwiftUI

/// The PDF menu: what can be done to the document on screen, in the order it's
/// usually wanted.
struct PDFCommands: Commands {
    @ObservedObject var model: AppModel

    private var session: PDFEditSession? { model.selectedDocument?.pdfSession }
    private var canEdit: Bool { model.selection.kind == .pdf && session?.canEdit == true }

    var body: some Commands {
        CommandMenu("PDF") {
            Group {
                item("Edit Text and Pictures", .edit).keyboardShortcut("e", modifiers: [.command, .option])
                item("Fill & Sign", .fillAndSign)
                Divider()
                item("Highlight", .highlight).keyboardShortcut("h", modifiers: [.command, .control])
                item("Underline", .underline).keyboardShortcut("u", modifiers: [.command, .control])
                item("Strike Through", .strikeOut)
                item("Add Note", .note).keyboardShortcut("n", modifiers: [.command, .control])
                item("Draw", .draw(.pen))
                Divider()
                item("Insert Pages from File…", .insertPages)
            }
            .disabled(!canEdit)
            Group {
                item("Extract Pages…", .extractPages)
                item("Split into Files…", .splitPages)
            }
            .disabled(model.selection.kind != .pdf)
            Group {
                item("Rotate Left", .rotateLeft).keyboardShortcut("l", modifiers: .command)
                item("Rotate Right", .rotateRight).keyboardShortcut("r", modifiers: .command)
                item("Delete Pages…", .deletePages)
                Divider()
                item("Make Searchable (OCR)…", .makeSearchable)
                item("Redact…", .redact)
                item("Remove Hidden Information…", .removeHidden)
                item("Reduce File Size…", .compress)
                item("Password…", .passwords)
            }
            .disabled(!canEdit)
        }
    }

    private func item(_ title: String, _ command: PDFCommand) -> some View {
        Button(title) { NotificationCenter.default.post(name: .pdfCommand, object: command) }
    }
}
