import AppKit
import Foundation

/// The files this app has opened, most recent first.
///
/// AppKit keeps a list like this already, but only really for document-based
/// apps, and reaching for `NSDocumentController` to get at it would hand AppKit
/// a say in the launch, the untitled document, and the review on quit — three
/// things this app deliberately decides for itself (see `AppDelegate`). The
/// whole feature is a short list of paths, so it is kept here instead.
@MainActor
final class RecentDocuments: ObservableObject {
    static let shared = RecentDocuments()

    /// Ten, which is what macOS itself keeps by default. A menu longer than
    /// that stops being quicker than the Open panel, which is the only reason
    /// it exists.
    private static let limit = 10

    /// Everything remembered, including files that aren't there at the moment.
    @Published private(set) var urls: [URL] = []

    /// The ones worth offering — those still on disk — named so they can be
    /// told apart. This is what the menu and the welcome screen read.
    @Published private(set) var entries: [Entry] = []

    private init() {
        urls = (UserDefaults.standard.array(forKey: SettingsKey.recentDocuments) as? [String] ?? [])
            .map { URL(fileURLWithPath: $0) }
        refresh()

        // A file can go while the app is in the background — dragged to the
        // Trash, renamed, its volume ejected — and nothing here would hear
        // about it. Coming back to the front is the moment to look again, so
        // the menu doesn't offer a row that leads nowhere.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// One file, ready to put in a menu.
    struct Entry: Identifiable {
        let url: URL
        /// What to call it. Usually the file name; see `rebuild`.
        let name: String
        /// The folder it's in, for the tooltip — the full path is too long to
        /// read at a glance and too useful to leave out entirely.
        let location: String

        var id: URL { url }
    }

    // MARK: - Changing the list

    /// Puts a file at the top of the list, whether or not it was already on it.
    func note(_ url: URL) {
        guard url.isFileURL else { return }
        let target = url.standardizedFileURL
        var updated = urls.filter { $0.standardizedFileURL != target }
        updated.insert(target, at: 0)
        urls = Array(updated.prefix(Self.limit))
        save()
        refresh()
    }

    /// Drops one file, for when it turns out not to be there any more.
    func forget(_ url: URL) {
        let target = url.standardizedFileURL
        guard urls.contains(where: { $0.standardizedFileURL == target }) else { return }
        urls.removeAll { $0.standardizedFileURL == target }
        save()
        refresh()
    }

    func clear() {
        urls = []
        save()
        refresh()
    }

    // MARK: - What to show

    /// Rebuilds the offered list, and publishes only if it actually changed —
    /// this runs on every activation, and rebuilding the menu each time the app
    /// comes forward would be work for nothing.
    private func refresh() {
        let present = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard present != entries.map(\.url) else { return }
        entries = Self.rebuild(present)
    }

    /// Names the files, disambiguating the ones that need it.
    ///
    /// Two files can share a name — every project has a README — and a menu of
    /// identical rows is no menu at all, so an ambiguous name carries the folder
    /// it came from and an unambiguous one stays short.
    private static func rebuild(_ urls: [URL]) -> [Entry] {
        var counts: [String: Int] = [:]
        for url in urls { counts[url.lastPathComponent, default: 0] += 1 }

        return urls.map { url in
            let file = url.lastPathComponent
            let folder = url.deletingLastPathComponent()
            let ambiguous = counts[file, default: 0] > 1 && !folder.lastPathComponent.isEmpty
            return Entry(
                url: url,
                name: ambiguous ? "\(file) — \(folder.lastPathComponent)" : file,
                // `/Users/someone/Notes` reads better as `~/Notes`, and a help
                // tag has no room to spare.
                location: (folder.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
            )
        }
    }

    private func save() {
        UserDefaults.standard.set(urls.map(\.path), forKey: SettingsKey.recentDocuments)
    }
}
