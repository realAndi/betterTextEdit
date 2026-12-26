import Combine
import Foundation

/// A Markdown document as it currently reads, kept a beat behind the typing.
///
/// Parsed once, off the main thread, and shared: the preview, the outline and
/// the word count all look at the same result.
@MainActor
final class MarkdownSession: ObservableObject {
    @Published private(set) var parsed = MarkdownDocument()

    /// The line at the top of the source pane, sent as it scrolls so the
    /// preview can follow. Not `@Published`: nothing should redraw because of
    /// it, only move.
    let sourceScrolled = PassthroughSubject<Int, Never>()

    private var source: String?

    func update(with source: String) async {
        guard source != self.source else { return }
        // Straight through the first time, so nothing is blank while it waits.
        // After that, let a burst of typing settle into one pass.
        if self.source != nil {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
        }
        let parsed = await Task.detached(priority: .userInitiated) { MarkdownDocument(parsing: source) }.value
        guard !Task.isCancelled else { return }
        self.source = source
        self.parsed = parsed
    }
}
