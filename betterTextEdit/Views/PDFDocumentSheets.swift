import SwiftUI

// The sheets that act on a whole document: how large it is, who can open it,
// and what it gives away.

// MARK: - Making it smaller

struct PDFCompressSheet: View {
    @ObservedObject var session: PDFEditSession
    @Environment(\.dismiss) private var dismiss
    @State private var quality = PDFCompressor.Quality.balanced

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Reduce File Size").font(.headline)
            Text("This document is \(ByteCountFormatter.string(fromByteCount: Int64(session.data.count), countStyle: .file)). "
                + "Pictures are brought down to the detail they need. Text and drawing stay as sharp as they are.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("Quality", selection: $quality) {
                ForEach(PDFCompressor.Quality.allCases) { quality in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title(quality))
                        Text(detail(quality)).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(quality)
                    .padding(.vertical, 2)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Reduce") {
                    dismiss()
                    Task { await session.compress(to: quality) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func title(_ quality: PDFCompressor.Quality) -> String {
        switch quality {
        case .best: "Best quality"
        case .balanced: "Balanced"
        case .smallest: "Smallest"
        }
    }

    private func detail(_ quality: PDFCompressor.Quality) -> String {
        switch quality {
        case .best: "Good enough to print"
        case .balanced: "Good on any screen, and small enough to email"
        case .smallest: "For reading on a screen. Photographs will look softer"
        }
    }
}

// MARK: - Passwords

struct PDFPasswordSheet: View {
    @ObservedObject var session: PDFEditSession
    @Environment(\.dismiss) private var dismiss

    @State private var locksOpening = true
    @State private var opening = ""
    @State private var openingAgain = ""
    @State private var locksChanges = false
    @State private var owner = ""
    @State private var ownerAgain = ""
    @State private var allowsPrinting = true
    @State private var allowsCopying = false
    @State private var allowsForms = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Protect with a Password").font(.headline)

            Toggle("Ask for a password to open it", isOn: $locksOpening)
            if locksOpening { fields("Password", $opening, $openingAgain) }

            Toggle("Ask for a different password to change it", isOn: $locksChanges)
            if locksChanges {
                fields("Owner password", $owner, $ownerAgain)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Without it, people can still:").foregroundStyle(.secondary)
                    Toggle("Print", isOn: $allowsPrinting)
                    Toggle("Copy text and pictures", isOn: $allowsCopying)
                    Toggle("Fill in forms and comment", isOn: $allowsForms)
                }
                .font(.callout)
                .padding(.leading, 20)
            }

            Text(problem ?? "There’s no way to recover a forgotten password.")
                .font(.caption)
                .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                if session.isProtected {
                    Button("Remove Password") {
                        dismiss()
                        session.removeProtection()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Protect", action: protect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isReady)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func fields(_ label: String, _ password: Binding<String>, _ again: Binding<String>) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text(label).gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                SecureField("", text: password)
            }
            GridRow {
                Text("Again").foregroundStyle(.secondary)
                SecureField("", text: again)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(.leading, 20)
    }

    // MARK: Checking

    private var isReady: Bool {
        (locksOpening || locksChanges) && problem == nil
            && (!locksOpening || (!opening.isEmpty && opening == openingAgain))
            && (!locksChanges || (!owner.isEmpty && owner == ownerAgain))
    }

    private var problem: String? {
        let used = [locksOpening ? opening : "", locksChanges ? owner : ""]
        // Readers don't agree on how to spell anything else as a key — macOS's
        // own won't open a file locked with an accented letter, whoever made
        // it. A password that works here and not there is a locked-out reader.
        if used.contains(where: { $0.contains { !$0.isASCII || $0.asciiValue.map { $0 < 32 || $0 == 127 } ?? true } }) {
            return "Use only plain letters, numbers and symbols, so the password works in every PDF reader."
        }
        if locksOpening, !openingAgain.isEmpty, opening != openingAgain { return "The two passwords to open it don’t match." }
        if locksChanges, !ownerAgain.isEmpty, owner != ownerAgain { return "The two owner passwords don’t match." }
        if locksOpening, locksChanges, !opening.isEmpty, opening == owner {
            return "Use a different password for changes, or anyone who can open it can change it."
        }
        return nil
    }

    private func protect() {
        var allowed: PDFSecurity.Permissions = [.extractForAccessibility]
        if allowsPrinting { allowed.formUnion([.print, .printInFull]) }
        if allowsCopying { allowed.insert(.copy) }
        if allowsForms { allowed.formUnion([.fillForms, .annotate]) }
        dismiss()
        session.protect(
            opening: locksOpening ? opening : "",
            // With only one password, it does everything.
            owner: locksChanges ? owner : opening,
            allowing: locksChanges ? allowed : .all
        )
        if session.errorMessage == nil { session.notice = "Save the document to put its password on." }
    }
}

// MARK: - What it gives away

struct PDFHiddenSheet: View {
    @ObservedObject var session: PDFEditSession
    @Environment(\.dismiss) private var dismiss
    @State private var found: [PDFSanitizer.Kinds: Int]?
    @State private var chosen: PDFSanitizer.Kinds = []

    private var kinds: [PDFSanitizer.Kinds] { PDFSanitizer.Kinds.all.filter { found?[$0] != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove Hidden Information").font(.headline)
            if kinds.isEmpty {
                Text("There’s nothing in this document that isn’t on its pages.")
                    .foregroundStyle(.secondary)
            } else {
                Text("This document carries more than what’s on its pages. Choose what to take out before you share it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(kinds, id: \.self) { kind in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(kind) },
                            set: { if $0 { chosen.insert(kind) } else { chosen.remove(kind) } }
                        )) {
                            HStack {
                                Text(kind.title)
                                Spacer()
                                Text("\(found?[kind] ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(kinds.isEmpty ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !kinds.isEmpty {
                    Button("Remove") {
                        dismiss()
                        session.removeHidden(chosen)
                        if session.errorMessage == nil { session.notice = "Removed. Save the document to keep it that way." }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .padding(18)
        .frame(width: 400)
        .onAppear {
            let found = session.hiddenInformation()
            self.found = found
            // Comments are often the point of a document, so they're kept
            // unless asked for.
            chosen = PDFSanitizer.Kinds(found.keys.filter { $0 != .comments })
        }
    }
}
