import AppKit
import PDFKit
import SwiftUI

/// Setting a folder job up, watching it run, and reading what it came to.
///
/// One sheet for all three because they are one act. A batch is set up in a few
/// seconds, runs for minutes, and is worth exactly one glance afterwards — and
/// a design that moved to a second window for the running would be one where
/// the answer arrived somewhere the person had stopped looking.
///
/// Nothing here does any of the work. The whole of a batch is
/// `PDFBatchRunner.run`, which touches no main actor and knows nothing about a
/// window; this marshals the question, hands it over on a background queue, and
/// puts what comes back on screen.
@MainActor
final class PDFBatchModel: ObservableObject, Identifiable {
    let id = UUID()
    let folder: URL

    @Published var kind = PDFBatchRunner.Kind.makeSearchable
    @Published var includesSubfolders = false
    @Published var textForm = PDFBatchRunner.TextForm.markdown
    @Published var flattensAnnotations = true
    @Published var flattensFields = true
    @Published var presetID: UUID?

    /// The presets on this Mac, read when the sheet opens. A preset is made in
    /// another sheet in another window, so the list cannot change while this
    /// one is up.
    @Published private(set) var presets: [PDFDecorationPreset] = []

    /// The documents the run will work through, in the order it will reach
    /// them. Recomputed whenever the folder's extent changes, because the count
    /// under the picker is the only thing that says what "this folder" means.
    @Published private(set) var sources: [URL] = []

    @Published private(set) var isRunning = false
    /// How many documents have been reached, which is what the bar is drawn
    /// from.
    @Published private(set) var done = 0
    /// The one being worked on, by name.
    @Published private(set) var current: String?
    /// What the run came to, once it has.
    @Published private(set) var finished: PDFBatchRunner.Report?

    private var stop: PDFBatchStop?

    init(folder: URL) {
        self.folder = folder
        presets = PDFDecorationPresets.all()
        presetID = presets.first?.id
        reload()
    }

    // MARK: - The question

    func reload() {
        sources = PDFBatchRunner.pdfs(in: folder, includingSubfolders: includesSubfolders)
    }

    private var preset: PDFDecorationPreset? {
        presets.first { $0.id == presetID }
    }

    private var targets: PDFFlattener.Targets {
        var out: PDFFlattener.Targets = []
        if flattensAnnotations { out.insert(.annotations) }
        if flattensFields { out.insert(.fields) }
        return out
    }

    /// The operation as the fields have it, or nil where they do not yet
    /// describe one anybody could run.
    var operation: PDFBatchRunner.Operation? {
        switch kind {
        case .makeSearchable:
            return .makeSearchable(recognize: Self.recognizing)
        case .decorate:
            guard let preset else { return nil }
            return .decorate(preset)
        case .extractText:
            return .extractText(textForm)
        case .flatten:
            guard !targets.isEmpty else { return nil }
            return .flatten(targets)
        case .exportPagesAsImages:
            return .exportPagesAsImages(render: PDFBatchRasterizer().rendering)
        }
    }

    /// Asked of the obstacle rather than of the operation, because building an
    /// operation opens a renderer and a view redraws on every keystroke.
    var canStart: Bool { !isRunning && obstacle == nil }

    /// Why Start is unavailable. An unavailable button with nothing beside it
    /// is a dead end; this is the sentence that makes it a next step.
    var obstacle: String? {
        if sources.isEmpty {
            return includesSubfolders
                ? "There are no PDFs in this folder or the ones inside it."
                : "There are no PDFs in this folder. Try including the folders inside it."
        }
        switch kind {
        case .decorate where preset == nil:
            return presets.isEmpty
                ? "There are no presets yet. Open a PDF, set up a header, footer or watermark, and use Save as Preset…"
                : "Choose a preset."
        case .flatten where targets.isEmpty:
            return "Choose annotations, fields, or both."
        default:
            return nil
        }
    }

    // MARK: - Running it

    func start() {
        guard let operation, canStart else { return }

        let sources = sources
        let stop = PDFBatchStop()
        self.stop = stop
        isRunning = true
        finished = nil
        done = 0
        current = sources.first?.lastPathComponent

        Task {
            let report = await Self.perform(operation, over: sources, stopping: stop) { index, name in
                Task { @MainActor in
                    self.done = index
                    self.current = name
                }
            }
            self.finished = report
            self.done = report.outcomes.count
            self.current = nil
            self.isRunning = false
            self.stop = nil
        }
    }

    /// Asks it to stop after the document it is on.
    ///
    /// After rather than during: a document is one revision here as it is
    /// everywhere else, and half of one written to disk is a file that opens
    /// and is wrong.
    func cancel() {
        stop?.raise()
    }

    /// Off the main thread, and not as an optimisation: a folder of forty scans
    /// is minutes of work, and running it where the window is drawn would
    /// freeze the sheet for the length of the folder.
    private static func perform(
        _ operation: PDFBatchRunner.Operation,
        over sources: [URL],
        stopping stop: PDFBatchStop,
        noting: @escaping (Int, String) -> Void
    ) async -> PDFBatchRunner.Report {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: PDFBatchRunner.run(
                    operation,
                    over: sources,
                    progress: { index, url in noting(index, url.lastPathComponent) },
                    isCancelled: { stop.isRaised }
                ))
            }
        }
    }

    /// The recognizer the searchable operation is given.
    ///
    /// Rendering and Vision both, which is the whole of what the engine holds
    /// at arm's length — and it is held at arm's length here rather than
    /// avoided, so the batch reads a scan exactly the way the menu item does.
    private static let recognizing: PDFBatchRunner.Recognizing = { file, pages in
        guard let document = PDFDocument(data: Data(file.bytes)) else { return [:] }
        var out: [Int: [PDFRecognizedLine]] = [:]
        for index in pages {
            guard let page = document.page(at: index),
                  let reference = file.pageReference(at: index)
            else { continue }
            let turned = PDFOCRWriter.seen(page: reference, in: file)
            guard let image = PDFTextRecognizer.render(page, seenAs: turned) else { continue }
            out[index] = PDFTextRecognizer.read(image, seenAs: turned)
        }
        return out
    }

    // MARK: - Showing the folder

    func reveal() {
        guard let first = finished?.written.first else {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([first])
    }
}

// MARK: - The sheet

struct PDFBatchSheet: View {
    @ObservedObject var model: PDFBatchModel
    let close: () -> Void

    @State private var showsFailures = false

    private static let width: CGFloat = 540

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Batch Process Folder")
                .font(.headline)

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(model.folder.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(counted)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.callout)

            if let report = model.finished {
                results(report)
            } else if model.isRunning {
                running
            } else {
                setup
            }

            buttons
        }
        .padding(18)
        .frame(width: Self.width)
    }

    private var counted: String {
        model.sources.count == 1 ? "1 PDF" : "\(model.sources.count) PDFs"
    }

    // MARK: - Setting it up

    @ViewBuilder
    private var setup: some View {
        Picker("Operation", selection: $model.kind) {
            ForEach(PDFBatchRunner.Kind.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()

        options

        Toggle("Include folders inside this one", isOn: $model.includesSubfolders)
            .font(.callout)
            .onChange(of: model.includesSubfolders) { _, _ in model.reload() }

        note(model.kind.detail)

        note(
            "Everything is written beside the document it came from, under a name nothing "
                + "in the folder already has. No original is changed and nothing is replaced."
        )

        if let obstacle = model.obstacle {
            Text(obstacle)
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Whatever the picked operation still needs asking about.
    @ViewBuilder
    private var options: some View {
        switch model.kind {
        case .decorate:
            HStack(spacing: 8) {
                Text("Preset")
                    .foregroundStyle(.secondary)
                Picker("", selection: $model.presetID) {
                    ForEach(model.presets) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
                .disabled(model.presets.isEmpty)
                Spacer(minLength: 0)
            }
            .font(.callout)

        case .extractText:
            Picker("", selection: $model.textForm) {
                ForEach(PDFBatchRunner.TextForm.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

        case .flatten:
            HStack(spacing: 16) {
                Toggle("Annotations", isOn: $model.flattensAnnotations)
                Toggle("Form fields", isOn: $model.flattensFields)
                Spacer(minLength: 0)
            }
            .font(.callout)

        case .makeSearchable, .exportPagesAsImages:
            EmptyView()
        }
    }

    // MARK: - While it runs

    private var running: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: Double(model.done), total: Double(max(model.sources.count, 1)))
            HStack(spacing: 6) {
                Text(model.current ?? "")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text("\(model.done + 1) of \(model.sources.count)")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            note(
                "Stopping finishes the document it is on and leaves the rest alone. "
                    + "What has already been written stays written."
            )
        }
    }

    // MARK: - What it came to

    @ViewBuilder
    private func results(_ report: PDFBatchRunner.Report) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(headline(report))
                .font(.callout)

            if !report.skipped.isEmpty {
                note(skippedNote(report))
            }

            if !report.failures.isEmpty {
                DisclosureGroup(isExpanded: $showsFailures) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(report.failures, id: \.source) { outcome in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(outcome.source.lastPathComponent)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(outcome.message ?? "It couldn’t be read.")
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxHeight: 140)
                } label: {
                    Text(failed(report))
                        .font(.callout)
                }
            }
        }
    }

    private func headline(_ report: PDFBatchRunner.Report) -> String {
        let written = report.written.count
        let files = written == 1 ? "1 file" : "\(written) files"
        guard !report.wasCancelled else {
            return "Stopped after \(report.outcomes.count) of \(model.sources.count) — \(files) written."
        }
        return written == 0
            ? "Nothing to do: none of these \(report.outcomes.count) documents needed it."
            : "Done — \(files) written."
    }

    private func skippedNote(_ report: PDFBatchRunner.Report) -> String {
        let count = report.skipped.count
        let documents = count == 1 ? "One document" : "\(count) documents"
        return "\(documents) had nothing for this operation to do, and \(count == 1 ? "was" : "were") left alone."
    }

    private func failed(_ report: PDFBatchRunner.Report) -> String {
        let count = report.failures.count
        return count == 1
            ? "1 of \(report.outcomes.count) failed — details"
            : "\(count) of \(report.outcomes.count) failed — details"
    }

    // MARK: - The buttons

    private var buttons: some View {
        HStack(spacing: 8) {
            if model.finished != nil {
                Button("Show in Finder") { model.reveal() }
            }

            Spacer()

            if model.isRunning {
                Button("Stop") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
            } else if model.finished != nil {
                Button("Done") { close() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Start") { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canStart)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
