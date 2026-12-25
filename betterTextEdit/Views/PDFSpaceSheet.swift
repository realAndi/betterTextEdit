import SwiftUI

/// What the file is made of, as a sheet.
///
/// The question this answers is always the same one — "why is this 40 MB?" —
/// and the answer is nearly always one of four things: the scans somebody
/// dropped in, the fonts a designer embedded whole, the revisions an editor
/// appended, or the objects an edit abandoned and no reader will ever look at.
/// So the bar is stacked in one line to be read at a glance, and every bin
/// opens onto the objects that filled it, largest first.
///
/// Two numbers under it are the ones with something to do about them. What the
/// edit history cost is the price of being able to undo, which is worth
/// knowing and not worth panicking about; what a compaction would hand back is
/// the part that is simply waste. Both are computed from the file rather than
/// estimated from its size, and the second is the button beside Done: a number
/// nobody can act on is a number that only worries people.
struct PDFSpaceSheet: View {
    @ObservedObject var session: PDFEditSession
    @Environment(\.dismiss) private var dismiss

    /// The audit, read once when the sheet opens. Reading a file's shape means
    /// walking every object in it, which is not work to do again on every
    /// redraw — and the document cannot change underneath a modal sheet.
    @State private var report: PDFSpaceAudit.Report?
    @State private var expanded: Set<PDFSpaceAudit.Bin> = []

    private static let width: CGFloat = 560
    private static let listHeight: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Space Usage")
                .font(.headline)

            if let report {
                summary(report)
                bar(report)
                bins(report)
                Divider()
                history(report)
            } else {
                Text("This PDF’s structure couldn’t be read closely enough to weigh.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                if let report, session.canCompact {
                    Button("Compact File") { compact() }
                        .disabled(report.reclaimable == 0 || session.isBusy)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: Self.width)
        .onAppear { report = session.spaceAudit() }
    }

    // MARK: - The whole of it

    private func summary(_ report: PDFSpaceAudit.Report) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(bytes(report.total))
                .font(.title2)
                .monospacedDigit()
            Text(objects(in: report))
                .foregroundStyle(.secondary)
        }
    }

    private func objects(in report: PDFSpaceAudit.Report) -> String {
        let count = report.groups.reduce(0) { $0 + $1.count }
        return count == 1 ? "in 1 object" : "in \(count) objects"
    }

    /// The bins in one line, in the order the rows underneath state them.
    ///
    /// Every bin gets a sliver whatever its share, so that a row with a colour
    /// beside it always has something of that colour in the bar. The rounding
    /// that costs is a fraction of a pixel on the bins that have the room.
    private func bar(_ report: PDFSpaceAudit.Report) -> some View {
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(report.groups) { group in
                    Rectangle()
                        .fill(Self.colour(group.bin))
                        .frame(width: width(of: group, total: report.total, across: proxy.size.width))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 16)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func width(
        of group: PDFSpaceAudit.Group, total: Int, across available: CGFloat
    ) -> CGFloat {
        guard total > 0 else { return 0 }
        return max(2, available * CGFloat(group.bytes) / CGFloat(total))
    }

    // MARK: - The bins

    private func bins(_ report: PDFSpaceAudit.Report) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(report.groups) { group in
                    row(group, total: report.total)
                    if expanded.contains(group.bin) {
                        ForEach(group.items) { item in
                            line(item)
                        }
                        if group.count > group.items.count {
                            Text("and \(group.count - group.items.count) more")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 26)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: Self.listHeight)
    }

    /// One bin. It opens only where there is something to open onto — the
    /// syntax between a file's objects is in no object, and a twist-down over
    /// an empty list is a control that does nothing.
    private func row(_ group: PDFSpaceAudit.Group, total: Int) -> some View {
        Button {
            guard !group.items.isEmpty else { return }
            if expanded.contains(group.bin) {
                expanded.remove(group.bin)
            } else {
                expanded.insert(group.bin)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded.contains(group.bin) ? 90 : 0))
                    .opacity(group.items.isEmpty ? 0 : 1)
                    .frame(width: 10)

                RoundedRectangle(cornerRadius: 2)
                    .fill(Self.colour(group.bin))
                    .frame(width: 10, height: 10)

                Text(group.bin.title)

                Spacer(minLength: 8)

                if group.count > 0 {
                    Text(group.count == 1 ? "1 object" : "\(group.count) objects")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(share(group.bytes, of: total))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
                Text(bytes(group.bytes))
                    .monospacedDigit()
                    .frame(width: 76, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.vertical, 2)
    }

    /// One object under its bin.
    private func line(_ item: PDFSpaceAudit.Item) -> some View {
        HStack(spacing: 6) {
            Text(described(item))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(bytes(item.bytes))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 76, alignment: .trailing)
        }
        .font(.caption)
        .padding(.leading, 26)
    }

    /// An object named the way the file names it, with whatever else is worth
    /// saying about it. The object number is always there because for a great
    /// many objects it is the only name there is.
    private func described(_ item: PDFSpaceAudit.Item) -> String {
        var pieces = ["Object \(item.number)"]
        if let detail = item.detail { pieces.append(detail) }
        if !item.pages.isEmpty { pieces.append(pages(item.pages)) }
        return pieces.joined(separator: " · ")
    }

    private func pages(_ pages: [Int]) -> String {
        let shown = pages.prefix(4).map { String($0 + 1) }
        let list = shown.joined(separator: ", ") + (pages.count > shown.count ? "…" : "")
        return pages.count == 1 ? "page \(list)" : "pages \(list)"
    }

    // MARK: - What the editing cost

    @ViewBuilder
    private func history(_ report: PDFSpaceAudit.Report) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(revisions(report))
                .font(.callout)
            Text(reclaimable(report))
                .font(.callout)
                .foregroundStyle(.secondary)
            if report.containers > 0 {
                note(
                    "\(report.containers == 1 ? "One object stream holds" : "\(report.containers) object streams hold") "
                        + "\(report.contained) objects between them. Those objects have no length of "
                        + "their own — they are packed together and compressed — so each stream is "
                        + "counted whole, under Structure & metadata."
                )
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func revisions(_ report: PDFSpaceAudit.Report) -> String {
        guard report.revisions > 1 else {
            return "Edit history: 1 revision — this file has been written once."
        }
        return "Edit history: \(report.revisions) revisions — \(bytes(report.appended)) "
            + "appended after the original."
    }

    private func reclaimable(_ report: PDFSpaceAudit.Report) -> String {
        guard report.reclaimable > 0 else {
            return "Nothing here is waste: every object in the file is still referred to."
        }
        return "Compact File reclaims about \(bytes(report.reclaimable)) — the objects later "
            + "revisions replaced, and the ones nothing refers to any more. It is an edit like "
            + "any other, so it can be undone, and it drops the edit history with the waste."
    }

    /// Closes first, then rewrites — the order every other sheet applies in.
    ///
    /// What a failed edit has to say is said by an alert on the document
    /// behind, and an alert raised under a sheet that is still up is one nobody
    /// sees. Reopening the sheet is what shows the result.
    private func compact() {
        dismiss()
        session.compact()
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Numbers

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    private func share(_ count: Int, of total: Int) -> String {
        guard total > 0 else { return "" }
        return (Double(count) / Double(total))
            .formatted(.percent.precision(.fractionLength(0 ... 1)))
    }

    /// A colour per bin, held apart from the bins themselves: what a bin *is*
    /// belongs to the engine, and what colour it is drawn in does not.
    ///
    /// The three that mean waste are warm and the four that mean content are
    /// not, so the shape of a bloated file reads before any of the words do.
    private static func colour(_ bin: PDFSpaceAudit.Bin) -> Color {
        switch bin {
        case .images: .blue
        case .fonts: .purple
        case .content: .teal
        case .structure: .green
        case .superseded: .orange
        case .unreferenced: .red
        case .overhead: .gray
        }
    }
}
