import SwiftUI

/// The rendered view of the Markdown being edited.
///
/// The parse belongs to the document's `MarkdownSession`, which redoes it off
/// the main actor a beat after the typing stops; this only draws the result.
struct MarkdownPreview: View {
    @ObservedObject var session: MarkdownSession
    /// Where relative links and pictures start from.
    let directory: URL?
    /// Ticks or unticks the box on a line of the source.
    let toggleTask: (Int) -> Void

    @ObservedObject private var themes = ThemeStore.shared
    @AppStorage(SettingsKey.windowSurface) private var surfaceRaw = WindowSurface.glass.rawValue

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(session.parsed.blocks) { block in
                        MarkdownBlockView(block: block)
                    }
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.vertical, 34)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .onReceive(session.sourceScrolled.removeDuplicates()) { line in
                guard let block = session.parsed.blocks.last(where: { $0.line <= line }) ?? session.parsed.blocks.first
                else { return }
                scroller.scrollTo(block.id, anchor: .top)
            }
            .environment(\.openURL, OpenURLAction { follow($0, scroller) })
        }
        .environment(\.markdownContext, MarkdownContext(directory: directory, toggleTask: toggleTask))
        // The preview follows the source pane exactly, so a split view reads as
        // one document rather than two panes from different apps: the theme's
        // ink either way, and a background only when the source has one. Under
        // glass both sides are clear and the window's wash shows through both.
        .foregroundStyle(themes.current.followsSystem ? Color.primary : themes.current.foregroundColor)
        .background(paintsCanvas ? themes.current.backgroundColor : Color.clear)
    }

    private var paintsCanvas: Bool {
        (WindowSurface(rawValue: surfaceRaw) ?? .glass) == .solid && !themes.current.followsSystem
    }

    /// A link to a heading goes there, a link to a file opens it in a tab, and
    /// a link to the web goes to the browser. Anything else — an address that
    /// would set some other app going — does nothing.
    private func follow(_ url: URL, _ scroller: ScrollViewProxy) -> OpenURLAction.Result {
        if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { return .systemAction }
        if let file = MarkdownDocument.localFile(for: url, in: directory) {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue
            else { return .discarded }
            AppModel.shared.open(file)
            return .handled
        }
        guard url.scheme == nil, let slug = url.fragment(percentEncoded: false)?.lowercased(),
              let heading = session.parsed.headings.first(where: { $0.slug == slug })
        else { return .discarded }
        withAnimation { scroller.scrollTo(heading.id, anchor: .top) }
        return .handled
    }
}

/// What the blocks need to know about the document they're in.
private struct MarkdownContext {
    var directory: URL?
    var toggleTask: (Int) -> Void = { _ in }
}

private extension EnvironmentValues {
    @Entry var markdownContext = MarkdownContext()
}

// MARK: - Blocks

private struct MarkdownBlockView: View {
    let block: MarkdownDocument.Block

    var body: some View {
        switch block.kind {
        case let .heading(level, text):
            VStack(alignment: .leading, spacing: 8) {
                MarkdownText(text: text)
                    .font(headingFont(level))
                    .fontWeight(level < 3 ? .bold : .semibold)
                    .accessibilityAddTraits(.isHeader)
                if level <= 2 { Divider() }
            }
            .padding(.top, level == 1 ? 8 : 3)

        case let .paragraph(text):
            MarkdownText(text: text)
                .font(.body)
                .lineSpacing(4)

        case let .quote(children):
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(.tertiary)
                    .frame(width: 3)
                MarkdownBlocksView(blocks: children, spacing: 10)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)

        case let .code(language, code):
            MarkdownCodeView(language: language, code: code)

        case let .frontMatter(yaml):
            Text(yaml)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

        case let .list(ordered, items):
            MarkdownListView(items: items, ordered: ordered)

        case .rule:
            Divider().padding(.vertical, 5)

        case let .table(columns, header, rows):
            MarkdownTableView(columns: columns, header: header, rows: rows)

        case let .html(source):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(MarkdownHTMLTag.images(in: source).enumerated()), id: \.offset) { _, piece in
                    if case let .image(url, alt) = piece { MarkdownImage(url: url, alt: alt) }
                }
                let words = MarkdownHTMLTag.text(in: source)
                if !words.isEmpty { Text(words).textSelection(.enabled) }
            }

        case let .footnote(label, text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(label).").monospacedDigit()
                MarkdownText(text: text)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    /// The system type scale, used as-is. Heading levels map onto the styles
    /// macOS already ships rather than onto invented point sizes.
    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .largeTitle
        case 2: .title
        case 3: .title2
        case 4: .title3
        case 5: .headline
        default: .subheadline
        }
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownDocument.Block]
    let spacing: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(blocks) { MarkdownBlockView(block: $0) }
        }
    }
}

private struct MarkdownListView: View {
    let items: [MarkdownDocument.Item]
    let ordered: Bool
    @Environment(\.markdownContext) private var context

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    marker(for: item)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 20, alignment: .trailing)
                    MarkdownBlocksView(blocks: item.blocks, spacing: 8)
                }
                .font(.body)
            }
        }
    }

    @ViewBuilder
    private func marker(for item: MarkdownDocument.Item) -> some View {
        if let isDone = item.isDone {
            Button { context.toggleTask(item.line) } label: {
                Image(systemName: isDone ? "checkmark.square.fill" : "square")
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDone ? "Done" : "Not done")
            .accessibilityHint("Changes the task in the document")
        } else {
            Text(ordered ? "\(item.number)." : "•").monospacedDigit()
        }
    }
}

private struct MarkdownCodeView: View {
    let language: String
    let code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !language.isEmpty {
                HStack {
                    Text(language.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.08))
                Divider()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(14)
            }
        }
        .background(Color.secondary.opacity(0.075))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.separator.opacity(0.6))
        }
    }
}

private struct MarkdownTableView: View {
    let columns: [MarkdownDocument.Alignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            row(header).fontWeight(.semibold)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(rows.indices, id: \.self) { row(rows[$0]) }
        }
        .font(.callout)
        .padding(12)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
    }

    private func row(_ cells: [AttributedString]) -> some View {
        GridRow {
            ForEach(columns.indices, id: \.self) { column in
                MarkdownText(text: cells[column])
                    .gridColumnAlignment(alignment(of: columns[column]))
            }
        }
    }

    private func alignment(of column: MarkdownDocument.Alignment) -> HorizontalAlignment {
        switch column {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}

// MARK: - Text and pictures

/// A run of text, with any pictures in it given lines of their own.
private struct MarkdownText: View {
    let text: AttributedString

    var body: some View {
        let pieces = text.markdownPieces
        if pieces.count == 1, case let .text(only) = pieces[0] {
            Text(only).textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case let .text(text): Text(text).textSelection(.enabled)
                    case let .image(url, alt): MarkdownImage(url: url, alt: alt)
                    }
                }
            }
        }
    }
}

private struct MarkdownImage: View {
    let url: URL
    let alt: String
    @Environment(\.markdownContext) private var context
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: image.size.width)
                    .accessibilityLabel(alt)
            } else if failed {
                Label(alt.isEmpty ? url.lastPathComponent : alt, systemImage: "photo")
                    .foregroundStyle(.secondary)
                    .help("“\(url.relativeString)” couldn’t be loaded")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            let loaded = await Self.load(url, in: context.directory)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    private static func load(_ url: URL, in directory: URL?) async -> NSImage? {
        if let file = MarkdownDocument.localFile(for: url, in: directory) {
            let data = await Task.detached { try? Data(contentsOf: file, options: .mappedIfSafe) }.value
            return data.flatMap(NSImage.init(data:))
        }
        guard ["http", "https"].contains(url.scheme?.lowercased()),
              let (data, _) = try? await URLSession.shared.data(from: url)
        else { return nil }
        return NSImage(data: data)
    }
}
