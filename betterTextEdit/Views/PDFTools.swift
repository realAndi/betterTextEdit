import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// A tool that takes every drag on the page until it's put away.
enum PDFTool: Equatable {
    /// Marks an area to be redacted.
    case redact
    case pen, rectangle, oval

    var isDrawing: Bool { self != .redact }
}

/// The sheets that work on the document as a whole.
enum PDFSheet: String, Identifiable {
    case compress, passwords, hidden
    var id: String { rawValue }
}

/// What the PDF menu asks of whichever viewer is on screen. A menu item has no
/// view to aim at, so it says what it wants and the viewer does it.
enum PDFCommand {
    case insertPages, extractPages, splitPages, deletePages, rotateLeft, rotateRight
    case highlight, underline, strikeOut, note, draw(PDFTool)
    case edit, fillAndSign, makeSearchable
    case redact, redactSelection, compress, passwords, removeHidden
}

extension Notification.Name {
    /// Carries a `PDFCommand`.
    static let pdfCommand = Notification.Name("betterTextEdit.pdfCommand")
}

/// Asks which pages, starting from the one in view.
@MainActor
enum PDFPagePrompt {
    static func ask(_ title: String, _ explanation: String, button: String, page: Int, of count: Int) -> [Int]? {
        let field = NSTextField(string: "\(page + 1)")
        field.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        field.placeholderString = "1-3, 5"
        var isWrong = false
        while true {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = isWrong
                ? "This document has \(count) pages. Write the ones you want like this: 1-3, 5" : explanation
            alert.addButton(withTitle: button)
            alert.addButton(withTitle: "Cancel")
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if let pages = PDFPageOperations.pages(named: field.stringValue, of: count) { return pages }
            isWrong = true
        }
    }
}

// MARK: - Redacting

/// The bar under the page while areas are being marked.
///
/// Marking and removing are two steps on purpose. Everything here up to the
/// last button is only a drawing over the page, and the last button says what
/// it's about to do.
struct PDFRedactBar: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState
    @State private var phrase = ""
    @State private var alsoHidden = true
    @State private var isConfirming = false
    @State private var foundNothing = false

    private var count: Int { chrome.redactions.values.reduce(0) { $0 + $1.count } }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.fill")
                .foregroundStyle(.secondary)
            Text(count == 0 ? "Drag over anything to remove it." : "\(count) \(count == 1 ? "area" : "areas") marked")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)

            TextField("Mark every…", text: $phrase)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 170)
                .onSubmit(markEvery)
                .help("Type a name or a number and press Return to mark it wherever it appears")
            if foundNothing {
                Text("Not found").foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            if count > 0 {
                Button("Clear") { chrome.redactions = [:] }
                Button("Redact…") { isConfirming = true }
                    .keyboardShortcut(.defaultAction)
                    .popover(isPresented: $isConfirming, arrowEdge: .top) { confirmation }
            }
            Button(count > 0 ? "Cancel" : "Done") { chrome.tool = nil }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: phrase) { foundNothing = false }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove everything under \(count == 1 ? "this area" : "these \(count) areas")?")
                .font(.headline)
            Text("The words, pictures and drawing underneath are taken out of the document, along with every "
                + "earlier version kept inside it. You can undo this until you close the document. "
                + "Use Save As to keep the original.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Also remove its title, author and other hidden information", isOn: $alsoHidden)
                .font(.callout)
            HStack {
                Spacer()
                Button("Cancel") { isConfirming = false }
                    .keyboardShortcut(.cancelAction)
                Button("Redact") {
                    isConfirming = false
                    apply()
                }
                .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.automatic)
        }
        .padding(16)
        .frame(width: 360)
    }

    private func markEvery() {
        let found = session.areas(of: phrase.trimmingCharacters(in: .whitespaces), matchingCase: false)
        foundNothing = found.isEmpty && !phrase.isEmpty
        chrome.markForRedaction(found)
    }

    private func apply() {
        let areas = chrome.redactions
        guard session.redact(areas, removing: alsoHidden ? [.properties, .privateData, .hiddenLayers, .scripts] : []) else { return }
        chrome.tool = nil
        session.notice = "The marked content has been removed. It’s gone from the file once you save."
    }
}

// MARK: - Drawing

/// The bar under the page while a pen or a shape is in hand.
struct PDFDrawBar: View {
    @ObservedObject var chrome: PDFChromeState

    private static let inks = [
        PDFChromeState.Swatch(name: "Red", color: PDFColor(red: 0.86, green: 0.15, blue: 0.13)),
        PDFChromeState.Swatch(name: "Blue", color: PDFColor(red: 0.1, green: 0.34, blue: 0.82)),
        PDFChromeState.Swatch(name: "Green", color: PDFColor(red: 0.1, green: 0.55, blue: 0.24)),
        PDFChromeState.Swatch(name: "Black", color: .black),
    ]

    var body: some View {
        HStack(spacing: 10) {
            Picker("Tool", selection: Binding(get: { chrome.tool ?? .pen }, set: { chrome.tool = $0 })) {
                Label("Pen", systemImage: "pencil.tip").tag(PDFTool.pen)
                Label("Rectangle", systemImage: "rectangle").tag(PDFTool.rectangle)
                Label("Oval", systemImage: "oval").tag(PDFTool.oval)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .fixedSize()

            Divider().frame(height: 16)

            ForEach(Self.inks) { ink in
                Button { chrome.penColor = ink.color } label: {
                    Circle()
                        .fill(Color(red: ink.color.red, green: ink.color.green, blue: ink.color.blue))
                        .frame(width: 13, height: 13)
                        .overlay {
                            Circle().inset(by: -3).strokeBorder(Color.primary.opacity(chrome.penColor == ink.color ? 0.7 : 0), lineWidth: 1.5)
                        }
                        .contentShape(Rectangle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .help(ink.name)
                .accessibilityLabel(ink.name)
                .accessibilityAddTraits(chrome.penColor == ink.color ? .isSelected : [])
            }

            Divider().frame(height: 16)

            Picker("Thickness", selection: $chrome.penWidth) {
                Text("Thin").tag(CGFloat(1))
                Text("Medium").tag(CGFloat(2))
                Text("Thick").tag(CGFloat(4))
            }
            .labelsHidden()
            .fixedSize()

            Text(chrome.tool == .pen ? "Draw on the page." : "Drag to draw the shape.")
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 12)
            Button("Done") { chrome.tool = nil }
                .keyboardShortcut(.defaultAction)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pictures

/// The bar under the page while a picture on it is picked.
struct PDFPictureBar: View {
    @ObservedObject var session: PDFEditSession
    @ObservedObject var chrome: PDFChromeState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
            Text("Drag to move it, or a corner to resize it. Hold Shift to stretch it.")
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 12)
            Button("Replace…", action: replace)
            Button("Delete", role: .destructive) { chrome.deletePicture(in: session) }
            Button("Done") { chrome.selectedPicture = nil }
                .keyboardShortcut(.defaultAction)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func replace() {
        guard let picture = chrome.picture(in: session) else { return }
        let panel = NSOpenPanel()
        panel.title = "Replace Picture"
        panel.prompt = "Replace"
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chrome.selectedPicture = nil
        session.replacePicture(picture, with: url, on: session.pageIndex)
    }
}

extension PDFChromeState {
    /// Adds areas to the ones marked, leaving out any already there.
    func markForRedaction(_ areas: [Int: [CGRect]]) {
        for (page, boxes) in areas {
            let marked = redactions[page] ?? []
            redactions[page] = marked + boxes.filter { box in !marked.contains { $0.insetBy(dx: -0.5, dy: -0.5).contains(box) } }
        }
    }

    /// Takes a mark back: a click on one that's already there.
    func unmark(at point: CGPoint, on page: Int) {
        redactions[page]?.removeAll { $0.contains(point) }
        if redactions[page]?.isEmpty == true { redactions[page] = nil }
    }

    func picture(in session: PDFEditSession) -> PDFImagePlacer.Placement? {
        session.pictures(onPage: session.pageIndex).first { $0.id == selectedPicture }
    }

    func deletePicture(in session: PDFEditSession) {
        guard let picture = picture(in: session) else { return }
        selectedPicture = nil
        session.removePicture(picture, on: session.pageIndex)
    }
}
