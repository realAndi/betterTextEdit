import Foundation

/// What a file looked like the last time it was read or written here — enough
/// to tell that something else has written it since, without reading it again.
struct FileStamp: Equatable, Sendable {
    let modified: Date
    let size: Int

    /// `nil` when there's no file there.
    init?(_ url: URL) {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate
        else { return nil }
        self.modified = modified
        size = values.fileSize ?? 0
    }
}

/// Says when something else changes a file.
///
/// Most programs — git, and this one — save by writing a new file and moving it
/// over the old, which leaves anything watching the old one watching a file
/// that no longer has a name. So when that happens this opens whatever is at the
/// path now and carries on, trying again a few times because for a moment there
/// may be nothing there.
@MainActor
final class FileWatcher {
    private let url: URL
    private let changed: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var retry: Task<Void, Never>?
    private var notice: Task<Void, Never>?

    init(_ url: URL, changed: @escaping () -> Void) {
        self.url = url
        self.changed = changed
        watch()
    }

    deinit {
        source?.cancel()
        retry?.cancel()
        notice?.cancel()
    }

    @discardableResult
    private func watch() -> Bool {
        source?.cancel()
        source = nil
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return false }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename], queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let events = self.source?.data else { return }
                if !events.isDisjoint(with: [.delete, .rename]) { self.follow() }
                self.announce()
            }
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
        return true
    }

    private func follow() {
        retry?.cancel()
        retry = Task { [weak self] in
            for delay in [20, 100, 500, 2000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self else { return }
                if self.watch() {
                    self.announce()
                    return
                }
            }
        }
    }

    /// A save arrives as several events, so wait for them to stop.
    private func announce() {
        notice?.cancel()
        notice = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.changed()
        }
    }
}
