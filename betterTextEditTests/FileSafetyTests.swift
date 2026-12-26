import Foundation
import Testing

@Suite("Files changing underneath")
struct FileSafetyTests {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A stamp notices a rewrite, and nothing else")
    func stamps() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.md")
        #expect(FileStamp(file) == nil)
        try Data("one".utf8).write(to: file)
        let first = try #require(FileStamp(file))
        #expect(FileStamp(file) == first)
        try Data("three".utf8).write(to: file)
        #expect(FileStamp(file) != first)
    }

    @MainActor
    @Test("Every way of saving is noticed, one after another")
    func watching() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.md")
        try Data("one".utf8).write(to: file)

        var changes = 0
        let watcher = FileWatcher(file) { changes += 1 }
        func waitForChange(after count: Int) async throws {
            for _ in 0 ..< 60 where changes <= count { try await Task.sleep(for: .milliseconds(50)) }
            #expect(changes > count, "the change went unnoticed")
        }

        // In place, then replaced twice — the second is only seen if the
        // watcher moved on to the new file after the first.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" more".utf8))
        try handle.close()
        try await waitForChange(after: 0)
        for text in ["two", "three"] {
            try await Task.sleep(for: .milliseconds(300))
            let count = changes
            try Data(text.utf8).write(to: file, options: .atomic)
            try await waitForChange(after: count)
        }
        withExtendedLifetime(watcher) {}
    }

    @Test("Drafts come back whole, and go when they're told to")
    func drafts() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DraftStore(folder: folder.appendingPathComponent("Drafts"))
        #expect(store.all().isEmpty)

        let draft = DraftStore.Draft(
            id: UUID(), path: "/tmp/a.md", name: "a.md", text: "é😀\nline", language: "Markdown",
            encoding: "utf8", byteOrderMark: false, lineEnding: "crlf", fileModified: Date(timeIntervalSince1970: 1000)
        )
        try store.save(draft)
        #expect(store.all() == [draft])

        var second = draft
        second.id = UUID()
        try store.save(second)
        store.remove(draft.id)
        #expect(store.all() == [second])
        store.removeAll()
        #expect(store.all().isEmpty)
    }
}
