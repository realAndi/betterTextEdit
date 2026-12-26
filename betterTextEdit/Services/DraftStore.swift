import Foundation

/// Unsaved text, kept safe from a crash.
///
/// Shortly after the typing stops, whatever hasn't been saved is written to
/// Application Support, and it's taken away again the moment it's saved or
/// deliberately thrown away. So anything still there at launch is work the last
/// session never got to finish with, and it comes back as unsaved tabs.
///
/// The file being edited is never touched: a draft isn't a save.
struct DraftStore: Sendable {
    struct Draft: Codable, Equatable, Sendable {
        var id: UUID
        /// The file it belongs to, if it has one.
        var path: String?
        var name: String
        var text: String
        var language: String?
        var encoding: String
        var byteOrderMark: Bool
        var lineEnding: String
        /// When the file on disk was last known to be written, so that a draft
        /// of a file that has moved on since can say so.
        var fileModified: Date?
    }

    let folder: URL

    static let standard = DraftStore(
        folder: URL.applicationSupportDirectory.appendingPathComponent("betterTextEdit/Drafts", isDirectory: true)
    )

    private func file(for id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    func save(_ draft: Draft) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(draft).write(to: file(for: draft.id), options: .atomic)
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(for: id))
    }

    func removeAll() {
        for draft in all() { remove(draft.id) }
    }

    enum Change: Sendable {
        case save(Draft)
        case remove(UUID)
        case removeAll
    }

    /// One at a time and in order, so a draft that's saved and then discarded
    /// can't be put back by the slower of the two.
    private static let queue = DispatchQueue(label: "betterTextEdit.drafts", qos: .utility)

    func enqueue(_ change: Change) {
        Self.queue.async { perform(change) }
    }

    /// The same, but done by the time it returns — for when the app is quitting.
    func finish(_ change: Change) {
        Self.queue.sync { perform(change) }
    }

    private func perform(_ change: Change) {
        switch change {
        case let .save(draft): try? save(draft)
        case let .remove(id): remove(id)
        case .removeAll: removeAll()
        }
    }

    /// Everything left over, oldest first. A draft that can't be read is left
    /// where it is rather than thrown away.
    func all() -> [Draft] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> (Date, Draft)? in
                guard let data = try? Data(contentsOf: url),
                      let draft = try? JSONDecoder().decode(Draft.self, from: data) else { return nil }
                return (FileStamp(url)?.modified ?? .distantPast, draft)
            }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
    }
}
