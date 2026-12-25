import SwiftUI
import UniformTypeIdentifiers

/// The files waiting to become one PDF.
@MainActor
final class PDFCombineModel: ObservableObject, Identifiable {
    struct Item: Identifiable {
        let id = UUID()
        let source: PDFPageImporter.Source
        let isPicture: Bool
    }

    @Published var items: [Item] = []
    @Published var problem: String?

    var pageCount: Int { items.reduce(0) { $0 + $1.source.pages.count } }

    func add(_ urls: [URL]) {
        problem = nil
        for url in urls {
            do {
                guard let source = try PDFFileOpener.source(at: url) else { continue }
                items.append(Item(source: source, isPicture: UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true))
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "Combine Files"
        panel.message = "Choose the PDFs and pictures to put together. You can change their order next."
        panel.prompt = "Add"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.pdf, .image]
        if panel.runModal() == .OK { add(panel.urls) }
    }
}

struct PDFCombineSheet: View {
    @ObservedObject var model: PDFCombineModel
    /// Handed the finished document, or `nil` if it was called off.
    let finish: (Data?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Combine Files").font(.headline)
            Text("Drag the files into the order you want.")
                .font(.callout)
                .foregroundStyle(.secondary)

            List {
                ForEach(model.items) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.isPicture ? "photo" : "doc.richtext").foregroundStyle(.secondary)
                        Text(item.source.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(item.source.pages.count) \(item.source.pages.count == 1 ? "page" : "pages")")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button { model.items.removeAll { $0.id == item.id } } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Leave out \(item.source.name)")
                    }
                }
                .onMove { model.items.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: 240)
            .overlay {
                if model.items.isEmpty { Text("Drop PDFs or pictures here").foregroundStyle(.secondary) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                model.add(urls)
                return true
            }

            if let problem = model.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Button("Add Files…") { model.choose() }
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(model.items.isEmpty ? "Combine" : "Combine \(model.pageCount) \(model.pageCount == 1 ? "Page" : "Pages")") {
                    do {
                        finish(try PDFPageImporter.combine(model.items.map(\.source)))
                    } catch {
                        model.problem = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.items.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}
