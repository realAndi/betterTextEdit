import AppKit
import Foundation
import PDFKit

/// What's done to a document as a whole: its pages traded with other files, its
/// passwords, its size, and what it gives away.
///
/// Every one of these is an edit like any other from the outside — checked by
/// opening it again, one step to undo, and nothing on disk until it's saved.
extension PDFEditSession {
    // MARK: - Pages from elsewhere

    /// Puts other files into this one, after a page. Pictures become pages of
    /// their own.
    func insertPages(from urls: [URL], after index: Int) {
        guard file != nil else { return }
        do {
            let sources = try urls.compactMap { try PDFFileOpener.source(at: $0) }
            let added = sources.reduce(0) { $0 + $1.pages.count }
            guard added > 0 else { return }
            commitPages(expecting: document.pageCount + added, showing: index + 1) {
                try PDFPageImporter.insert(sources, at: index + 1, in: $0)
            }
        } catch {
            report(error)
        }
    }

    func deletePages(_ pages: Set<Int>) {
        let left = document.pageCount - pages.count
        let showing = pageIndex - pages.filter { $0 < pageIndex }.count
        commitPages(expecting: left, showing: min(showing, max(left - 1, 0))) { try PDFPageOperations.delete(pages: pages, in: $0) }
    }

    /// Some of the pages as a document of their own, leaving this one as it is.
    func extract(_ pages: [Int]) -> Data? {
        // A document that can't be edited can still be copied from, if its
        // owner allows that much.
        guard let source = file ?? (try? PDFFile(data: data, password: password)), !source.isEncrypted,
              source.security.map({ $0.isOwner || $0.permissions.contains(.copy) }) ?? true
        else {
            errorMessage = "This document doesn’t allow its pages to be copied."
            return nil
        }
        do {
            return try PDFPageImporter.extract(pages, from: source)
        } catch {
            report(error)
            return nil
        }
    }

    // MARK: - Pictures

    func movePicture(_ picture: PDFImagePlacer.Placement, to frame: CGRect, on index: Int) {
        change(page: index) { try PDFImagePlacer.move(picture, to: frame, onPage: $0, in: $1) }
    }

    func removePicture(_ picture: PDFImagePlacer.Placement, on index: Int) {
        change(page: index) { try PDFImagePlacer.remove(picture, fromPage: $0, in: $1) }
    }

    func replacePicture(_ picture: PDFImagePlacer.Placement, with url: URL, on index: Int) {
        change(page: index) { try PDFImagePlacer.replace(picture, with: Data(contentsOf: url), onPage: $0, in: $1) }
    }

    private func change(page index: Int, _ rewrite: (PDFValue, PDFFile) throws -> Data) {
        guard let page = file?.pageReference(at: index) else { return }
        commitPages(expecting: nil, showing: pageIndex) { try rewrite(page, $0) }
    }

    // MARK: - Redacting

    /// Takes out everything under the areas marked, for good once it's saved,
    /// and whatever else is asked with it — as one step, since half of it isn't
    /// what anybody meant.
    @discardableResult
    func redact(_ areas: [Int: [CGRect]], removing kinds: PDFSanitizer.Kinds = []) -> Bool {
        let before = data
        commitPages(expecting: nil, showing: pageIndex) { file in
            let redacted = try PDFRedactor.redact(areas, in: file)
            return kinds.isEmpty ? redacted : try PDFSanitizer.clean(PDFFile(revision: redacted, of: file), of: kinds)
        }
        return data != before
    }

    /// Where a phrase is on every page, as areas to mark.
    func areas(of query: String, matchingCase: Bool) -> [Int: [CGRect]] {
        guard !query.isEmpty else { return [:] }
        var found: [Int: [CGRect]] = [:]
        for match in document.findString(query, withOptions: matchingCase ? [] : [.caseInsensitive]) {
            for line in match.selectionsByLine() {
                for page in line.pages {
                    let index = document.index(for: page), box = line.bounds(for: page)
                    guard index != NSNotFound, box.width > 0, box.height > 0 else { continue }
                    found[index, default: []].append(box)
                }
            }
        }
        return found
    }

    // MARK: - Hidden information

    func hiddenInformation() -> [PDFSanitizer.Kinds: Int] {
        file.map(PDFSanitizer.found) ?? [:]
    }

    func removeHidden(_ kinds: PDFSanitizer.Kinds) {
        commitPages(expecting: nil, showing: pageIndex) { try PDFSanitizer.clean($0, of: kinds) }
    }

    // MARK: - Size

    /// Brings the document's size down. Off the main thread, since a scanned
    /// book is a few hundred photographs to go through; if something else is
    /// edited meanwhile, this gives way to it.
    func compress(to quality: PDFCompressor.Quality) async {
        guard file != nil, !isBusy else { return }
        let bytes = data, password = password, pages = document.pageCount
        begin("Making the file smaller")
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try PDFCompressor.compress(PDFFile(data: bytes, password: password), to: quality) }
        }.value
        finish()
        guard data == bytes else { return }

        switch outcome {
        case let .failure(error): report(error)
        case let .success(result) where result.after < result.before:
            adopt(result.data, expecting: pages)
            guard errorMessage == nil else { return }
            func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
            let share = 100 - Int((Double(result.after) / Double(max(result.before, 1)) * 100).rounded())
            notice = "\(size(result.before)) is now \(size(result.after)), \(share)% smaller. Save to keep it."
        case .success: notice = "This file is already as small as it goes without losing quality."
        }
    }

    // MARK: - Passwords

    var isProtected: Bool { file?.security != nil || document.isEncrypted }

    /// Puts passwords on, or changes them. Without one to open it, anybody can
    /// read the document and only the owner can change it.
    func protect(opening: String, owner: String, allowing permissions: PDFSecurity.Permissions) {
        guard let file else { return }
        do {
            adopt(
                try PDFDocumentRewriter.rewrite(file, protecting: .new(user: opening, owner: owner, permissions: permissions)),
                password: owner
            )
        } catch {
            report(error)
        }
    }

    func removeProtection() {
        guard let file else { return }
        do {
            adopt(try PDFDocumentRewriter.rewrite(file, protecting: .none), password: "")
        } catch {
            report(error)
        }
    }
}

// MARK: - Opening files to take pages from

/// Opens whatever somebody picks to be combined: a PDF, asking for its password
/// if it has one, or a picture, which becomes a page.
@MainActor
enum PDFFileOpener {
    enum OpenError: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self { case let .unreadable(name): "“\(name)” couldn’t be read." }
        }
        var recoverySuggestion: String? { "It may be damaged, or not a PDF or a picture." }
    }

    /// `nil` when it needed a password and none was given.
    static func source(at url: URL) throws -> PDFPageImporter.Source? {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let name = url.deletingPathExtension().lastPathComponent
        guard let data = try? Data(contentsOf: url) else { throw OpenError.unreadable(url.lastPathComponent) }

        guard data.prefix(4096).range(of: Data("%PDF-".utf8)) != nil else {
            guard let made = try? PDFScanAssembly.document(from: [data]) else { throw OpenError.unreadable(url.lastPathComponent) }
            return PDFPageImporter.Source(try PDFFile(data: made), name: name)
        }
        var file = try PDFFile(data: data)
        if file.isEncrypted {
            guard let password = PDFPasswordPrompt.ask(for: url.lastPathComponent, accepting: {
                (try? PDFFile(data: data, password: $0).isEncrypted) == false
            }) else { return nil }
            file = try PDFFile(data: data, password: password)
        }
        return PDFPageImporter.Source(file, name: name)
    }
}

/// Asks for a password, up to three times.
@MainActor
enum PDFPasswordPrompt {
    static func ask(
        for name: String, saying explanation: String = "Enter its password to open it.", accepting isRight: (String) -> Bool
    ) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        for attempt in 0 ..< 3 {
            let alert = NSAlert()
            alert.messageText = "“\(name)” is password protected."
            alert.informativeText = attempt == 0 ? explanation : "That password didn’t work. Try again."
            alert.addButton(withTitle: "Unlock")
            alert.addButton(withTitle: "Cancel")
            field.stringValue = ""
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if isRight(field.stringValue) { return field.stringValue }
        }
        return nil
    }
}
