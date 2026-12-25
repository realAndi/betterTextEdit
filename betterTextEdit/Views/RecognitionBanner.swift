import SwiftUI

/// Reading text off pictures of it: how far along that is, and a way to stop.
@MainActor
final class TextRecognition: ObservableObject {
    struct Progress: Equatable {
        var completed: Int
        /// Zero when there's nothing to count, as for a single picture.
        var total: Int
    }

    @Published private(set) var progress: Progress?
    private(set) var task: Task<Void, Never>?

    /// Runs `work`, handing it something to call with the number of pages done.
    /// One at a time: a second request while one is running is ignored.
    func run(total: Int, _ work: @escaping @MainActor (_ completed: @escaping @MainActor (Int) -> Void) async -> Void) {
        guard task == nil else { return }
        progress = Progress(completed: 0, total: total)
        task = Task { @MainActor [weak self] in
            await work { [weak self] in self?.progress?.completed = $0 }
            self?.progress = nil
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
    }
}

/// The strip over a page or a picture while its text is being read.
struct RecognitionBanner: View {
    @ObservedObject var recognition: TextRecognition

    var body: some View {
        if let progress = recognition.progress {
            HStack(spacing: 10) {
                if progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        .frame(width: 110)
                } else {
                    ProgressView().controlSize(.small)
                }

                Text(label(for: progress))
                    .monospacedDigit()

                Button("Cancel") { recognition.cancel() }
                    .controlSize(.small)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .padding(.top, 12)
            .transition(.opacity)
        }
    }

    private func label(for progress: TextRecognition.Progress) -> String {
        guard progress.total > 0 else { return "Reading text…" }
        let page = min(progress.completed + 1, progress.total)
        return progress.total == 1
            ? "Reading the scanned page…"
            : "Reading scanned page \(page) of \(progress.total)…"
    }
}
