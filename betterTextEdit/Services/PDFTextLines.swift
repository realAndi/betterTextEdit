import CoreGraphics
import Foundation

/// A line of text, reassembled from the runs that drew it.
///
/// A PDF has no lines. It has show-text operators, and how much text each one
/// carries is entirely up to whatever produced the file: one per line, one per
/// word, one per *character* for anything that came out of a browser. Offering
/// those directly would mean editing "Hypercare" and "IT" and "Technician" as
/// three separate things, which is not editing a document.
///
/// So the line is reconstructed — and this reconstruction is exactly what
/// Acrobat's blue box is. It is a guess, made from baselines and gaps, and it
/// is right almost always and wrong on the kind of layout that puts two columns
/// at the same height.
struct PDFTextLine: Identifiable {
    let id: UUID
    /// The runs that make it up, left to right.
    var runs: [PDFTextRun]
    var text: String
    var bounds: CGRect
    /// Where the line's text starts — the anchor a rewrite sets from.
    var origin: CGPoint
    var renderedSize: CGFloat

    /// Whether every run in the line came from the same font at the same size.
    var isUniform: Bool
    var hasKerning: Bool
    var isClippingMask: Bool

    /// A line can be retyped when most of it says dependably what it says. What
    /// isn't retyped keeps the codes it was drawn with, so a bullet out of a
    /// symbol font at the front of a line is no reason to refuse the line.
    var isEditable: Bool {
        var trusted = 0, total = 0
        for run in runs {
            let count = run.text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
            total += count
            if run.isEditable { trusted += count }
        }
        return trusted > 0 && trusted * 2 > total
    }

    /// The run most of the line is set like. The first one is a poor stand-in
    /// for it: lines begin with bullets, note numbers and words in bold.
    var lead: PDFTextRun { Self.lead(of: runs) }
    var font: PDFFontInfo { lead.font }
    var declaredSize: CGFloat { lead.declaredSize }
    var color: PDFColor { lead.color }

    /// The first run in whichever style draws the most characters. The earlier
    /// style wins a tie.
    static func lead(of runs: [PDFTextRun]) -> PDFTextRun {
        guard runs.count > 1 else { return runs[0] }
        var tallies: [(run: PDFTextRun, count: Int)] = []
        for run in runs {
            let count = run.text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
            guard count > 0 else { continue }
            if let index = tallies.firstIndex(where: { $0.run.looksLike(run) }) {
                tallies[index].count += count
            } else {
                tallies.append((run, count))
            }
        }
        guard let most = tallies.map(\.count).max() else { return runs[0] }
        return tallies.first { $0.count == most }?.run ?? runs[0]
    }
}

extension PDFTextRun {
    /// Whether two runs would be told apart by looking at them.
    func looksLike(_ other: PDFTextRun) -> Bool {
        font.displayName == other.font.displayName
            && abs(renderedSize - other.renderedSize) < 0.05
            && color.matches(other.color)
    }
}

enum PDFTextLines {
    /// How far apart two baselines can be and still count as one line, as a
    /// fraction of the text's own size. Superscripts sit a little above the
    /// line and belong to it.
    private static let baselineTolerance: CGFloat = 0.35

    /// A horizontal gap wider than this many ems means the two runs are not
    /// the same line of prose — the right-aligned date in a résumé, the second
    /// column of a table — even though they share a baseline.
    private static let columnGap: CGFloat = 2.2

    /// A gap this wide is a space the writer made with positioning rather than
    /// with a space character, and the reconstructed text needs one put back.
    private static let spaceGap: CGFloat = 0.16

    static func group(_ runs: [PDFTextRun]) -> [PDFTextLine] {
        // Only horizontal text is grouped. Rotated text is still editable one
        // run at a time; guessing at lines through an arbitrary rotation would
        // produce boxes that are wrong in a way that is hard to see.
        var lines: [PDFTextLine] = []
        var buckets: [PDFContentContainer: [PDFTextRun]] = [:]
        for run in runs { buckets[run.container, default: []].append(run) }

        for (_, group) in buckets {
            let horizontal = group.filter { abs($0.angle) < 0.02 }
            let rotated = group.filter { abs($0.angle) >= 0.02 }
            lines.append(contentsOf: assemble(horizontal))
            lines.append(contentsOf: rotated.map(single))
        }

        // Down the page, then across — reading order.
        return lines.sorted {
            abs($0.origin.y - $1.origin.y) > 1 ? $0.origin.y > $1.origin.y : $0.origin.x < $1.origin.x
        }
    }

    private static func assemble(_ runs: [PDFTextRun]) -> [PDFTextLine] {
        guard !runs.isEmpty else { return [] }

        // Group by baseline, tolerant of the size of the text on it.
        var rows: [[PDFTextRun]] = []
        for run in runs.sorted(by: { $0.origin.y > $1.origin.y }) {
            let tolerance = max(1, run.renderedSize * baselineTolerance)
            if let index = rows.indices.last, let first = rows[index].first,
               abs(first.origin.y - run.origin.y) <= tolerance {
                rows[index].append(run)
            } else {
                rows.append([run])
            }
        }

        rows = seated(rows)

        var out: [PDFTextLine] = []
        for row in rows {
            let ordered = row.sorted { $0.origin.x < $1.origin.x }
            var current: [PDFTextRun] = []

            for run in ordered {
                guard let previous = current.last else {
                    current = [run]
                    continue
                }
                let em = max(previous.renderedSize, run.renderedSize)
                let gap = run.origin.x - previous.endpoint.x
                if gap > em * columnGap {
                    out.append(build(current))
                    current = [run]
                } else {
                    current.append(run)
                }
            }
            if !current.isEmpty { out.append(build(current)) }
        }
        return out
    }

    /// Puts raised and lowered figures into the line they belong to.
    ///
    /// They sit further from its baseline than anything that is on it by
    /// accident, TeX's especially, and a tolerance wide enough to catch them
    /// would run together lines that are only set close. What gives one away is
    /// that it is small and hard up against something bigger. Left in a line of
    /// its own, a footnote's number stays where it was when the sentence it
    /// marks moves.
    private static func seated(_ rows: [[PDFTextRun]]) -> [[PDFTextRun]] {
        guard rows.count > 1 else { return rows }
        var out = rows
        for (index, row) in rows.enumerated() {
            for run in row where run.renderedSize > 0 {
                func holds(_ other: Int) -> Bool {
                    rows[other].contains { host in
                        guard run.renderedSize < host.renderedSize * 0.82 else { return false }
                        let em = host.renderedSize, away = run.origin.y - host.origin.y
                        guard away > -0.4 * em, away < 0.65 * em else { return false }
                        let after = run.origin.x - host.endpoint.x, before = host.origin.x - run.endpoint.x
                        return (-0.1 * em ... 0.25 * em).contains(after) || (-0.1 * em ... 0.25 * em).contains(before)
                    }
                }
                // The rows either side of it are the only ones near enough.
                guard let host = [index + 1, index - 1].first(where: { rows.indices.contains($0) && holds($0) })
                else { continue }
                out[index].removeAll { $0.id == run.id }
                out[host].append(run)
            }
        }
        return out.filter { !$0.isEmpty }
    }

    private static func single(_ run: PDFTextRun) -> PDFTextLine {
        build([run])
    }

    private static func build(_ runs: [PDFTextRun]) -> PDFTextLine {
        var text = ""
        var bounds = runs[0].bounds

        for (index, run) in runs.enumerated() {
            if index > 0 {
                let previous = runs[index - 1]
                let gap = run.origin.x - previous.endpoint.x
                // A gap the writer positioned rather than spaced. Without this
                // every word in a per-word file would run into the next.
                if gap > run.renderedSize * spaceGap,
                   !text.hasSuffix(" "), !run.text.hasPrefix(" ") {
                    text += " "
                }
                bounds = bounds.union(run.bounds)
            }
            text += run.text
        }

        let first = runs[0]
        return PDFTextLine(
            id: first.id,
            runs: runs,
            text: text,
            bounds: bounds,
            origin: first.origin,
            renderedSize: PDFTextLine.lead(of: runs).renderedSize,
            isUniform: runs.allSatisfy {
                $0.font.baseFont == first.font.baseFont
                    && abs($0.declaredSize - first.declaredSize) < 0.01
                    && $0.color == first.color
            },
            hasKerning: runs.contains(where: \.hasKerning),
            isClippingMask: runs.contains(where: \.isClippingMask)
        )
    }
}
