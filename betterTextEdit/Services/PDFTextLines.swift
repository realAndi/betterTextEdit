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
    /// A mixed line can still be edited, but retyping it sets the whole line in
    /// the first run's font.
    var isUniform: Bool
    var hasKerning: Bool
    var isClippingMask: Bool

    /// A line can be retyped when its first run can be — that is the run the
    /// new text is set in. The others only have to be emptied, which always
    /// works.
    var isEditable: Bool { runs[0].isEditable }

    var font: PDFFontInfo { runs[0].font }
    var declaredSize: CGFloat { runs[0].declaredSize }
    var color: PDFColor { runs[0].color }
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
            renderedSize: first.renderedSize,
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
