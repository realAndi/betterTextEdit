import AppKit
import SwiftUI

/// A file browser for the folder the current document lives in.
///
/// Hidden by default — it appears with ⌃⌘S, or the button at the left of the
/// toolbar. Folders load their contents the first time they're opened rather
/// than up front, so pointing this at a large tree costs nothing until you go
/// looking.
///
/// The tree is kept in ``FileTree`` and handed to the list already flattened
/// into one row per visible line. That matters twice over: a `LazyVStack` only
/// virtualises its *direct* children, so a nested view per folder would build
/// every descendant eagerly; and reading a folder is disk work, which belongs
/// off the main actor.
struct FileSidebar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var themes = ThemeStore.shared
    @StateObject private var tree = FileTree()

    static let width: CGFloat = 240

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(width: Self.width)
        // No background of its own.
        //
        // The window's canvas already runs the full width behind this, so the
        // only way the sidebar can be *guaranteed* to match it — in every
        // surface, under every theme — is to let it through rather than paint
        // an approximation of it. Painting the system's `.sidebar` material
        // here is what made the sidebar a different colour from the editor the
        // moment a theme was chosen.
        //
        // What's left is the recess: a whisper of the theme's own canvas colour
        // laid over the window's, so the panel still reads as set back from the
        // editor without leaving the theme's palette. Shared with the tab band,
        // so the two recessed regions are the same depth.
        .background(themes.current.recess)
        .onAppear { tree.point(at: model.sidebarRoot) }
        .onChange(of: model.sidebarRoot) { _, root in tree.point(at: root) }
        // A file can arrive, be renamed, or be thrown away while the app is in
        // the background — Save As from another app, a build, a `git checkout`.
        // Coming back to the front is the moment to look again, which is the
        // same trigger `RecentDocuments` uses for the same reason.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            tree.reloadVisible()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            tree.reloadVisible()
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let root = model.sidebarRoot {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(root.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root.path(percentEncoded: false))
            } else {
                Text("No Folder")
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                tree.reloadVisible(force: true)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(model.sidebarRoot == nil)
            .help("Look at this folder again")
            .accessibilityLabel("Reload folder")

            Button {
                model.chooseSidebarFolder()
            } label: {
                Image(systemName: "folder.badge.gearshape")
            }
            .buttonStyle(.borderless)
            .help("Choose a folder")
            .accessibilityLabel("Choose folder")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    /// The open files, worked out once for the whole list rather than once per
    /// row — a row that answered this for itself would walk every open document
    /// on every render, for every row on screen.
    private var openURLs: Set<URL> {
        Set(model.documents.compactMap { ($0.url ?? $0.sourceURL)?.standardizedFileURL })
    }

    private var selectedURL: URL? {
        guard let document = model.selectedDocument else { return nil }
        return (document.url ?? document.sourceURL)?.standardizedFileURL
    }

    @ViewBuilder
    private var content: some View {
        if model.sidebarRoot != nil {
            let open = openURLs
            let selected = selectedURL
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(tree.rows) { row in
                        FileRowView(
                            row: row,
                            isOpen: open.contains(row.entry.url.standardizedFileURL),
                            isSelected: selected == row.entry.url.standardizedFileURL,
                            activate: { activate(row) },
                            useAsRoot: { model.sidebarRoot = row.entry.url },
                            reload: { tree.reload(row.entry.url) }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        } else {
            VStack(spacing: 10) {
                Text("Open a file, or choose a folder to browse.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Choose Folder…") { model.chooseSidebarFolder() }
                    .controlSize(.small)
            }
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private func activate(_ row: FileTreeRow) {
        if row.entry.isDirectory {
            tree.toggle(row.entry.url)
        } else {
            model.open(row.entry.url)
        }
    }
}

// MARK: - One row

private struct FileRowView: View {
    let row: FileTreeRow
    let isOpen: Bool
    let isSelected: Bool
    let activate: () -> Void
    let useAsRoot: () -> Void
    let reload: () -> Void

    @State private var hovering = false

    private var entry: FileEntry { row.entry }

    var body: some View {
        Button(action: activate) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                    .frame(width: 10)
                    .opacity(entry.isDirectory ? 1 : 0)

                Image(systemName: icon)
                    .imageScale(.small)
                    .foregroundStyle(entry.isDirectory ? Color.secondary : FileLanguage.detect(for: entry.url).tint)
                    .frame(width: 14)

                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(isOpen ? .medium : .regular)

                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.leading, CGFloat(row.depth) * 12 + 8)
            .padding(.trailing, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(background)
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        // A real button rather than a tap gesture on a stack: that is what puts
        // the row in the accessibility tree with a name and a role, and what
        // lets Full Keyboard Access reach it at all. `.plain` keeps the look.
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(entry.name)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(entry.isDirectory ? "Shows or hides what is in this folder" : "Opens this file")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(entry.url.path(percentEncoded: false))
        .contextMenu {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
            if entry.isDirectory {
                Button("Reload") { reload() }
                Button("Use as Sidebar Folder") { useAsRoot() }
            }
        }
    }

    private var accessibilityValue: String {
        guard entry.isDirectory else { return isOpen ? "Open" : "" }
        return row.isExpanded ? "Expanded" : "Collapsed"
    }

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.22) }
        return hovering ? Color.primary.opacity(0.06) : .clear
    }

    private var icon: String {
        if entry.isDirectory { return row.isExpanded ? "folder.fill" : "folder" }
        return FileLanguage.detect(for: entry.url).symbol
    }
}

// MARK: - The tree

/// One thing in a folder, with everything the browser needs about it read once.
///
/// `isDirectory` is carried rather than looked up, because the alternative is a
/// `stat` per row per render — and, inside a sort comparator, two `stat`s per
/// comparison.
struct FileEntry: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool

    var id: URL { url }
}

/// One line of the browser: an entry, how deep it sits, and whether it is open.
struct FileTreeRow: Identifiable, Hashable, Sendable {
    let entry: FileEntry
    let depth: Int
    let isExpanded: Bool

    var id: URL { entry.url }
}

/// Reading a folder off the disk. Pure and free of the main actor, so it can be
/// handed to a detached task as-is.
enum FolderReader {
    private static let keys: [URLResourceKey] = [.isDirectoryKey, .nameKey]

    /// The contents of one folder, sorted for display.
    ///
    /// The resource values are prefetched by `contentsOfDirectory`, so reading
    /// them back per entry is a cache hit rather than another trip to the disk;
    /// asking for them inside the comparator instead is what made sorting a
    /// large folder take the better part of a second.
    nonisolated static func contents(of url: URL) -> [FileEntry] {
        let found = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )
        let entries = (found ?? []).map { child -> FileEntry in
            let values = try? child.resourceValues(forKeys: Set(keys))
            return FileEntry(
                url: child,
                name: values?.name ?? child.lastPathComponent,
                isDirectory: values?.isDirectory ?? false
            )
        }
        return sorted(entries)
    }

    /// Folders first, then by name the way the Finder orders them.
    nonisolated static func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { left, right in
            if left.isDirectory != right.isDirectory { return left.isDirectory }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    nonisolated static func entry(for url: URL) -> FileEntry {
        let values = try? url.resourceValues(forKeys: Set(keys))
        return FileEntry(
            url: url,
            name: values?.name ?? url.lastPathComponent,
            isDirectory: values?.isDirectory ?? true
        )
    }
}

/// Turning a tree of loaded folders into the flat list the browser draws.
///
/// Kept separate from the store and free of any state of its own: given the
/// same root, the same folders and the same set of open ones it always produces
/// the same rows, which is what makes the layout something that can be reasoned
/// about rather than watched.
enum FileTreeLayout {
    /// Deep enough for any real tree, and a backstop against a symlink that
    /// points at one of its own ancestors.
    static let maximumDepth = 32

    static func rows(
        root: FileEntry,
        children: [URL: [FileEntry]],
        expanded: Set<URL>
    ) -> [FileTreeRow] {
        var rows: [FileTreeRow] = []
        append(root, depth: 0, into: &rows, children: children, expanded: expanded)
        return rows
    }

    private static func append(
        _ entry: FileEntry,
        depth: Int,
        into rows: inout [FileTreeRow],
        children: [URL: [FileEntry]],
        expanded: Set<URL>
    ) {
        let isExpanded = entry.isDirectory && expanded.contains(entry.url)
        rows.append(FileTreeRow(entry: entry, depth: depth, isExpanded: isExpanded))
        guard isExpanded, depth < maximumDepth, let contents = children[entry.url] else { return }
        for child in contents {
            append(child, depth: depth + 1, into: &rows, children: children, expanded: expanded)
        }
    }
}

/// What the browser is showing, and the loading behind it.
@MainActor
final class FileTree: ObservableObject {
    /// Every visible line, in order. One array so the `LazyVStack` drawing it
    /// can actually virtualise.
    @Published private(set) var rows: [FileTreeRow] = []

    private var root: FileEntry?
    private var children: [URL: [FileEntry]] = [:]
    private var expanded: Set<URL> = []
    /// Bumped whenever the root changes, so a load already in flight for the
    /// old tree can be recognised as stale and dropped.
    private var generation = 0
    /// When the last background-triggered reload ran. Becoming active and
    /// becoming key arrive together — and every popover in the window is a key
    /// window of its own — so the automatic path is throttled rather than
    /// re-reading the tree each time one of them opens.
    private var lastAutomaticReload = ContinuousClock.now

    /// Points the browser at a folder. Re-pointing at the one already shown is
    /// a no-op, so a re-render doesn't throw away what's open.
    func point(at url: URL?) {
        guard let url else {
            root = nil
            children = [:]
            expanded = []
            rows = []
            return
        }
        guard root?.url.standardizedFileURL != url.standardizedFileURL else { return }

        generation += 1
        children = [:]
        expanded = [url]
        let entry = FileEntry(url: url, name: url.lastPathComponent, isDirectory: true)
        root = entry
        rebuild()
        load(url)
    }

    func toggle(_ url: URL) {
        if expanded.contains(url) {
            expanded.remove(url)
            rebuild()
        } else {
            expanded.insert(url)
            rebuild()
            // Always re-read on the way open, so a folder that was collapsed
            // while files came and went is right when it comes back.
            load(url)
        }
    }

    /// Re-reads one folder, whether or not it is open.
    func reload(_ url: URL) {
        load(url)
    }

    /// Re-reads everything on screen.
    ///
    /// `force` is the Reload button, which should work the instant it is
    /// pressed; the automatic callers are throttled, because activation and key
    /// window arrive as a pair.
    func reloadVisible(force: Bool = false) {
        guard root != nil else { return }
        if !force {
            let now = ContinuousClock.now
            guard now - lastAutomaticReload > .milliseconds(1500) else { return }
            lastAutomaticReload = now
        }
        for url in expanded { load(url) }
    }

    private func load(_ url: URL) {
        let token = generation
        Task { [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                FolderReader.contents(of: url)
            }.value
            self?.received(entries, for: url, token: token)
        }
    }

    private func received(_ entries: [FileEntry], for url: URL, token: Int) {
        guard token == generation else { return }
        guard children[url] != entries else { return }
        children[url] = entries
        // A folder that has gone since it was opened shouldn't keep its
        // disclosure — or the memory of what used to be inside it.
        let present = Set(entries.map(\.url.standardizedFileURL))
        let parent = url.standardizedFileURL
        // Over a copy of the keys: the loop writes to the dictionary it is
        // walking.
        for child in Array(children.keys)
        where child.standardizedFileURL != parent
            && child.deletingLastPathComponent().standardizedFileURL == parent
            && !present.contains(child.standardizedFileURL) {
            children.removeValue(forKey: child)
            expanded.remove(child)
        }
        rebuild()
    }

    private func rebuild() {
        guard let root else {
            rows = []
            return
        }
        rows = FileTreeLayout.rows(root: root, children: children, expanded: expanded)
    }
}
