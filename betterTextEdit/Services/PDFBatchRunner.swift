import Foundation

/// Running one of the document operations over a folder of files, with nothing
/// on screen and nobody watching.
///
/// Everything else in this engine is reached through `PDFEditSession`: a
/// document is open, an edit is made against the version on screen, and what
/// comes back is checked by reopening it before anybody sees it. None of that
/// applies to forty files in a folder. There is no document open, no version to
/// check an edit against, and no screen — so this goes underneath the session
/// entirely and talks to the writers directly: a `PDFFile` in, an operation, and
/// bytes out.
///
/// Which is also why there is no AppKit in here. The point of the split is that
/// the whole of what a batch *does* is testable without a window server, a font
/// panel or a document; the two operations that genuinely need something more —
/// recognizing words off a photograph, and drawing a page to a picture — take
/// that something as a function they are handed. Vision and PDFKit stay in the
/// application, the tests inject values of their own, and what is exercised
/// underneath either of them is the same code that ships.
///
/// Nothing here overwrites anything. Every output is written beside the file it
/// came from under a name nothing in the folder already has, which is the only
/// safe rule for a command that runs over files nobody is looking at: a batch
/// that got its operation wrong has cost a folder of extra files, not a folder
/// of originals.
enum PDFBatchRunner {
    // MARK: - What can be run

    /// The operations offered, with the numbers and the functions left out.
    ///
    /// A picker compares its selection against the tag on each row, and an
    /// operation carrying a preset — or a closure, which is not comparable at
    /// all — would stop matching the moment anything else about it was
    /// touched. So what is picked from is this, and only at the point of
    /// running is it brought together with the rest.
    enum Kind: String, CaseIterable, Identifiable {
        case makeSearchable
        case decorate
        case extractText
        case flatten
        case exportPagesAsImages

        var id: String { rawValue }

        var title: String {
            switch self {
            case .makeSearchable: "Make Searchable (OCR)"
            case .decorate: "Add Header, Footer or Watermark"
            case .extractText: "Extract Text"
            case .flatten: "Flatten Annotations & Fields"
            case .exportPagesAsImages: "Export Pages as Images"
            }
        }

        /// What a file turns into, said the way the folder will show it.
        var detail: String {
            switch self {
            case .makeSearchable:
                "Reads the words off every page that has none and writes them into a copy as text nobody can see. Pages that already carry text are left alone."
            case .decorate:
                "Stamps a saved preset onto a copy of each document. Presets are made with Save as Preset… in the Header & Footer and Watermark sheets."
            case .extractText:
                "Writes each document's words out beside it, with the headings and lists its own layout states."
            case .flatten:
                "Draws annotations and filled-in fields into the page of a copy, so nothing can drop them later."
            case .exportPagesAsImages:
                "Writes one picture per page beside each document."
            }
        }
    }

    /// How an extracted document is spelled.
    ///
    /// Both of these are a pure function of the same block model, which is what
    /// makes two formats one operation. Rich Text is deliberately not among
    /// them: it is written by AppKit, and a batch that needed AppKit to run
    /// would be a batch that could not be tested without one.
    enum TextForm: String, CaseIterable, Identifiable {
        case markdown
        case plain

        var id: String { rawValue }

        var title: String {
            switch self {
            case .markdown: "Markdown"
            case .plain: "Plain Text"
            }
        }

        var pathExtension: String {
            switch self {
            case .markdown: "md"
            case .plain: "txt"
            }
        }
    }

    /// What a recognizer read off the pages it was asked about.
    ///
    /// Injected for the reason `PDFOCRWriter` states at length: what does the
    /// reading is a system service wanting a rendered bitmap and the better
    /// part of a second per page, and none of that belongs underneath a file
    /// writer.
    typealias Recognizing = (PDFFile, [Int]) -> [Int: [PDFRecognizedLine]]

    /// One page of a document as a picture, in whatever format the caller
    /// writes.
    ///
    /// One page at a time rather than the whole document at once. A page
    /// rendered for printing is several megabytes of samples, and a folder of
    /// long scans held a document at a time would be a batch that ran out of
    /// memory somewhere around file nine.
    typealias Rendering = (PDFFile, Int) -> Data?

    /// One operation, with everything it needs to run.
    enum Operation {
        case makeSearchable(recognize: Recognizing)
        case decorate(PDFDecorationPreset)
        case extractText(TextForm)
        case flatten(PDFFlattener.Targets)
        case exportPagesAsImages(render: Rendering)

        var kind: Kind {
            switch self {
            case .makeSearchable: .makeSearchable
            case .decorate: .decorate
            case .extractText: .extractText
            case .flatten: .flatten
            case .exportPagesAsImages: .exportPagesAsImages
            }
        }

        /// What this puts in parentheses after a document's name, or nil where
        /// what it writes is not itself a PDF.
        ///
        /// The suffix is load-bearing rather than decorative: the outputs land
        /// in the folder they came from, so the next run over the same folder
        /// finds them, and a name is the only thing distinguishing a document
        /// from a copy of it this command made. See `isOwnOutput(_:of:)`.
        var suffix: String? {
            switch self {
            case .makeSearchable: "searchable"
            case .decorate: "stamped"
            case .flatten: "flattened"
            case .extractText, .exportPagesAsImages: nil
            }
        }
    }

    // MARK: - What one document turns into

    /// One file waiting to be written, named but not yet placed.
    struct Product {
        /// The base name, without an extension and without a folder — where it
        /// lands is the run's business rather than the operation's.
        var name: String
        var pathExtension: String
        var bytes: Data
    }

    /// Works one document, handing each output over as it is made.
    ///
    /// Handed over rather than collected, because of the pictures. Every other
    /// operation produces exactly one file and could as well return it; a
    /// hundred-page scan exported as images produces a hundred, and holding
    /// them is holding the whole document as uncompressed pages.
    ///
    /// An operation with nothing to do on this document produces nothing and
    /// throws nothing. That is not the same as a failure and must not be
    /// reported as one: a folder where nine documents in ten already have a
    /// text layer is the ordinary case for making scans searchable, and a run
    /// that called those nine failures would bury the one that actually broke.
    static func produce(
        _ operation: Operation, in file: PDFFile, named base: String,
        each hand: (Product) throws -> Void
    ) throws {
        switch operation {
        case let .makeSearchable(recognize):
            // The pages worth showing a recognizer, asked of the engine rather
            // than of the caller — `PDFOCRWriter.apply` skips a page that
            // already says something whatever it is handed, and asking twice is
            // how a document ends up with every word in it twice.
            let pages = PDFOCRWriter.pagesWithoutText(in: file)
            guard !pages.isEmpty else { return }
            let recognized = recognize(file, pages).filter { !$0.value.isEmpty }
            guard !recognized.isEmpty else { return }

            do {
                try hand(Product(
                    name: named(base, operation),
                    pathExtension: "pdf",
                    bytes: try PDFOCRWriter.apply(recognized, in: file)
                ))
            } catch PDFIncrementalWriter.WriteError.nothingToWrite {
                // Every line was dropped — too unsure, or lying over words the
                // page already draws. Nothing to write is nothing to do.
                return
            }

        case let .decorate(preset):
            guard !preset.decoration.isEmpty else { return }
            // A preset scoped to pages 5 through 8 applied to a document of two
            // is a preset that has nothing to say about this document, which is
            // a skip rather than a refusal.
            let pages = preset.pages.indices(of: file.pageCount)
            guard !pages.isEmpty else { return }
            try hand(Product(
                name: named(base, operation),
                pathExtension: "pdf",
                bytes: try PDFDecorationWriter.apply(preset.decoration, to: pages, in: file)
            ))

        case let .extractText(form):
            let blocks = PDFStructuredText.read(file)
            guard !blocks.isEmpty else { return }
            let text = switch form {
            case .markdown: PDFStructuredText.markdown(blocks)
            case .plain: PDFStructuredText.plain(blocks)
            }
            guard text.contains(where: { !$0.isWhitespace }) else { return }
            try hand(Product(
                name: named(base, operation),
                pathExtension: form.pathExtension,
                bytes: Data(text.utf8)
            ))

        case let .flatten(targets):
            guard !targets.isEmpty, PDFFlattener.has(targets, in: file) else { return }
            try hand(Product(
                name: named(base, operation),
                pathExtension: "pdf",
                bytes: try PDFFlattener.flatten(targets, in: file)
            ))

        case let .exportPagesAsImages(render):
            let count = file.pageCount
            guard count > 0 else { return }
            // Padded to the document's own width, so a folder of a hundred
            // pages sorts in the Finder in the order it was printed in.
            let digits = String(count).count
            for index in 0 ..< count {
                guard let bytes = render(file, index), !bytes.isEmpty else { continue }
                let number = String(format: "%0\(digits)d", index + 1)
                try hand(Product(
                    name: "\(base) page \(number)", pathExtension: "png", bytes: bytes
                ))
            }
        }
    }

    /// The same, held whole — which is what a test wants to look at and what a
    /// run deliberately does not do.
    static func products(
        _ operation: Operation, in file: PDFFile, named base: String
    ) throws -> [Product] {
        var out: [Product] = []
        try produce(operation, in: file, named: base) { out.append($0) }
        return out
    }

    private static func named(_ base: String, _ operation: Operation) -> String {
        guard let suffix = operation.suffix else { return base }
        return "\(base) (\(suffix))"
    }

    // MARK: - What there is to run over

    /// Every PDF in a folder, in a settled order.
    ///
    /// Not recursive by default, and the choice is offered rather than assumed:
    /// a folder of scans is flat, and a folder somebody points at their whole
    /// Documents directory is not something to walk into by accident.
    ///
    /// Sorted by path so that two runs over an unchanged folder do the same
    /// work in the same order — the file system answers in no order at all, and
    /// a progress bar that visited files in a different order each time would
    /// be one nobody could follow.
    static func pdfs(in folder: URL, includingSubfolders: Bool) -> [URL] {
        let manager = FileManager.default
        var found: [URL] = []

        if includingSubfolders {
            // Packages are skipped whole. A `.pages` or `.rtfd` bundle is a
            // folder with files in it as far as an enumerator is concerned, and
            // the PDF inside one belongs to the document rather than to the
            // folder somebody picked.
            guard let walk = manager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return [] }
            for case let url as URL in walk where isPDF(url) { found.append(url) }
        } else {
            guard let entries = try? manager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            found = entries.filter(isPDF)
        }

        return found.sorted { $0.path < $1.path }
    }

    private static func isPDF(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "pdf"
    }

    /// Whether a file in the folder is one this operation wrote on an earlier
    /// run.
    ///
    /// Outputs land beside their originals, so a second run finds them — and
    /// for the operations that write a PDF, finding one means working it again:
    /// "Report (stamped) (stamped).pdf", and four of those by Thursday. The
    /// name is the only evidence there is, and it is evidence the run itself
    /// created, so it is enough.
    ///
    /// The operations that write something other than a PDF cannot hit this at
    /// all — a run never reads back a `.md` or a `.png` — and say so by having
    /// no suffix.
    static func isOwnOutput(_ url: URL, of operation: Operation) -> Bool {
        guard let suffix = operation.suffix else { return false }
        var name = url.deletingPathExtension().lastPathComponent
        // `unique(named:extension:in:)` resolves a collision by numbering after
        // the suffix rather than before it, so an output that had to dodge a
        // name already taken is "Report (stamped) 2" — which has to be read as
        // this operation's own or the next run stamps it again.
        if let space = name.lastIndex(of: " ") {
            let trailing = name[name.index(after: space)...]
            if !trailing.isEmpty, trailing.allSatisfy(\.isNumber) {
                name = String(name[..<space])
            }
        }
        return name.hasSuffix(" (\(suffix))")
    }

    // MARK: - Where an output lands

    /// A name nothing in the folder already has, resolved the way the Finder
    /// resolves one — "name.pdf", then "name 2.pdf", "name 3.pdf", and on.
    ///
    /// The whole of the no-overwriting rule is here, and it is a rule rather
    /// than a courtesy. A batch runs over files nobody has open and nobody is
    /// watching; a name that collided would replace a document silently, and
    /// the second run of the same batch would replace the results of the first.
    static func unique(named name: String, extension suffix: String, in folder: URL) -> URL {
        var url = folder.appendingPathComponent(name).appendingPathExtension(suffix)
        var next = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(next)").appendingPathExtension(suffix)
            next += 1
        }
        return url
    }

    // MARK: - The run

    /// What one document's turn came to.
    struct Outcome {
        var source: URL
        /// What was written, in the order it was written. More than one only
        /// for the operation that writes a picture per page.
        var written: [URL] = []
        /// What stopped it, or nil.
        var failure: (any Error)?

        /// A document the operation had nothing to do on: not a failure, and
        /// not something written either.
        var isSkipped: Bool { failure == nil && written.isEmpty }

        /// What went wrong, said the way the rest of the app says it.
        var message: String? {
            guard let failure else { return nil }
            let stated = failure.localizedDescription
            guard let recovery = (failure as? LocalizedError)?.recoverySuggestion else {
                return stated
            }
            return stated + " " + recovery
        }
    }

    /// What the whole run came to.
    struct Report {
        var outcomes: [Outcome] = []
        /// Whether it was stopped rather than finished. The outcomes are the
        /// documents that were reached, which is what makes a stopped run
        /// something to report rather than something to throw away.
        var wasCancelled = false

        var failures: [Outcome] { outcomes.filter { $0.failure != nil } }
        var skipped: [Outcome] { outcomes.filter(\.isSkipped) }
        var written: [URL] { outcomes.flatMap(\.written) }
    }

    /// Works every document in turn, writing what comes out beside it.
    ///
    /// One document is entirely independent of the next, which settles both of
    /// the questions a batch has to answer. A file that will not open, or will
    /// not be written, stops that file and nothing else — a folder of forty
    /// should not lose the thirty-nine that worked because of the one that did
    /// not — so every failure is caught, kept against the file it belongs to,
    /// and reported at the end rather than thrown.
    ///
    /// And stopping is between files rather than inside one. A document is one
    /// revision here as it is everywhere else in this engine: half a flatten
    /// written to disk is a file that opens and is wrong, so the smallest thing
    /// that can be abandoned is a whole document. The pause between two of them
    /// is a fraction of a second, which is as responsive as Stop needs to be.
    ///
    /// Off whatever thread the caller likes: nothing here touches the main
    /// actor, and the two closures are called wherever this is.
    static func run(
        _ operation: Operation,
        over sources: [URL],
        progress: (Int, URL) -> Void = { _, _ in },
        isCancelled: () -> Bool = { false }
    ) -> Report {
        var report = Report()

        for (done, source) in sources.enumerated() {
            if isCancelled() {
                report.wasCancelled = true
                return report
            }
            progress(done, source)

            var outcome = Outcome(source: source)
            defer { report.outcomes.append(outcome) }

            guard !isOwnOutput(source, of: operation) else { continue }

            do {
                let file = try PDFFile(contentsOf: source)
                // Refused here rather than left to the writer. Every string and
                // stream in an encrypted file is ciphered under a key this
                // parser does not derive, so what would come out is not a
                // failed edit but a plausible-looking wrong one.
                guard !file.isEncrypted else { throw PDFFile.ReadError.encrypted }

                let base = source.deletingPathExtension().lastPathComponent
                let folder = source.deletingLastPathComponent()
                try produce(operation, in: file, named: base) { product in
                    let url = unique(
                        named: product.name, extension: product.pathExtension, in: folder
                    )
                    try product.bytes.write(to: url, options: .atomic)
                    // Recorded as each one lands, so a document that failed
                    // halfway through its pictures reports the ones that are
                    // actually on disk.
                    outcome.written.append(url)
                }
            } catch {
                outcome.failure = error
            }
        }

        return report
    }
}

/// Whether a run has been asked to stop, in a box two threads can look into.
///
/// The run happens off the main thread and Stop is pressed on it, so the
/// question and the answer are asked on different threads, and a plain `Bool`
/// read across two of them is undefined however obviously it appears to work.
/// `Task.isCancelled` would serve where the run is a task; this exists because
/// the run is a dispatch — the shape the rest of this app uses for work that is
/// synchronous and long — and because a test wants to raise it at a moment of
/// its own choosing rather than hope a cancellation lands between two files.
final class PDFBatchStop: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    init() {}

    var isRaised: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }

    func raise() {
        lock.lock()
        defer { lock.unlock() }
        raised = true
    }
}
