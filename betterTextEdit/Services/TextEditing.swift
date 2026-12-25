import Foundation

/// One change to a text: what to replace, with what, and where that leaves the
/// selection. Worked out here, away from any view, and then applied through the
/// text view so that undo sees it as a single step.
struct TextEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange

    func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }

    /// The smallest change that turns `old` into `new`, so that swapping a
    /// document's text leaves the caret, the scroll position and the undo
    /// history standing.
    static func difference(from old: String, to new: String) -> TextEdit {
        let a = old as NSString, b = new as NSString
        var start = 0
        while start < a.length, start < b.length, a.character(at: start) == b.character(at: start) { start += 1 }
        // Never between the halves of an emoji.
        if start > 0, UTF16.isLeadSurrogate(a.character(at: start - 1)) { start -= 1 }
        var end = 0
        while end < a.length - start, end < b.length - start,
              a.character(at: a.length - 1 - end) == b.character(at: b.length - 1 - end) { end += 1 }
        if end > 0, UTF16.isTrailSurrogate(a.character(at: a.length - end)) { end -= 1 }
        let replacement = b.substring(with: NSRange(location: start, length: b.length - start - end))
        return TextEdit(
            range: NSRange(location: start, length: a.length - start - end),
            replacement: replacement,
            selection: NSRange(location: start + (replacement as NSString).length, length: 0)
        )
    }
}

/// What Return, Tab, and the formatting shortcuts do to plain text.
///
/// `nil` always means "nothing special here": the key does what it would have.
enum TextEditing {
    // MARK: - Return

    /// Carries the line's indentation down, and in Markdown its list marker or
    /// quote bar too. On an item with nothing in it, Return ends the list
    /// instead — which is how every editor lets you out of one.
    static func newline(in text: String, selection: NSRange, markdown: Bool) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        let source = text as NSString
        let line = lineRange(at: selection.location, in: source)
        let content = source.substring(with: line)
        let caret = selection.location - line.location

        if markdown, !isInFence(line.location, in: source), let marker = ListMarker(content) {
            guard caret >= marker.length else { return nil }
            if marker.isEmptyItem(content) {
                if !marker.indent.isEmpty, marker.hasBullet, let out = outdent(in: text, selection: selection, markdown: true) {
                    return out
                }
                return TextEdit(range: line, replacement: "", selection: NSRange(location: line.location, length: 0))
            }
            return insertion("\n" + marker.next, at: selection)
        }

        let indent = String(content.prefix { $0 == " " || $0 == "\t" })
        guard !indent.isEmpty, caret >= indent.utf16.count else { return nil }
        return insertion("\n" + indent, at: selection)
    }

    // MARK: - Tab

    /// Tab on a list item nests it; on several lines, it indents them all —
    /// rather than replacing them with a tab, which is what it did.
    static func indent(in text: String, selection: NSRange, markdown: Bool) -> TextEdit? {
        let source = text as NSString
        let lines = lineRange(covering: selection, in: source)
        let content = source.substring(with: lines)

        if markdown, !isInFence(lines.location, in: source), let marker = ListMarker(content), marker.hasBullet {
            let step = nestingStep(for: marker, above: lines.location, in: source)
            return shift(lines, in: source, selection: selection) { line in
                line.isEmpty ? line : renumbered(step + line, at: lines.location, in: source)
            }
        }
        guard content.contains("\n") else { return nil }
        let step = usesTabs(source) ? "\t" : "    "
        return shift(lines, in: source, selection: selection) { $0.isEmpty ? $0 : step + $0 }
    }

    static func outdent(in text: String, selection: NSRange, markdown: Bool) -> TextEdit? {
        let source = text as NSString
        let lines = lineRange(covering: selection, in: source)
        let content = source.substring(with: lines)
        guard content.hasPrefix(" ") || content.hasPrefix("\t") || content.contains("\n ") || content.contains("\n\t")
        else { return nil }

        var width = 4
        if markdown, let marker = ListMarker(content), marker.hasBullet {
            width = parentStep(for: marker, above: lines.location, in: source)
        }
        return shift(lines, in: source, selection: selection) { line in
            if line.hasPrefix("\t") { return renumberedIfNeeded(String(line.dropFirst())) }
            let spaces = line.prefix(width).prefix { $0 == " " }.count
            return renumberedIfNeeded(String(line.dropFirst(spaces)))
        }

        func renumberedIfNeeded(_ line: String) -> String {
            markdown ? renumbered(line, at: lines.location, in: source) : line
        }
    }

    // MARK: - Emphasis

    /// Wraps the selection in `marker`, or takes it off again when it's already
    /// there. With nothing selected it takes the word the caret is in.
    static func toggle(_ marker: String, in text: String, selection: NSRange) -> TextEdit {
        let source = text as NSString
        var target = selection.length > 0 ? trimmed(selection, in: source) : word(at: selection.location, in: source)
        let width = (marker as NSString).length

        // Already on, with the markers outside the selection…
        if isWrapped(target, by: marker, in: source) {
            let outer = NSRange(location: target.location - width, length: target.length + 2 * width)
            let caret = selection.length > 0
                ? NSRange(location: outer.location, length: target.length)
                : NSRange(location: max(selection.location - width, outer.location), length: 0)
            return TextEdit(range: outer, replacement: source.substring(with: target), selection: caret)
        }
        // …or inside it.
        if target.length >= 2 * width {
            let inner = NSRange(location: target.location + width, length: target.length - 2 * width)
            if isWrapped(inner, by: marker, in: source) {
                return TextEdit(
                    range: target,
                    replacement: source.substring(with: inner),
                    selection: NSRange(location: target.location, length: inner.length)
                )
            }
        }

        if selection.length == 0, target.length == 0 { target = selection }
        let caret = selection.length > 0
            ? NSRange(location: target.location + width, length: target.length)
            : NSRange(location: selection.location + width, length: 0)
        return TextEdit(range: target, replacement: marker + source.substring(with: target) + marker, selection: caret)
    }

    /// Makes the selection a link — to `address` if there is one, usually off
    /// the clipboard — and leaves selected whichever half still needs typing.
    static func link(in text: String, selection: NSRange, address: String?) -> TextEdit {
        let source = text as NSString
        let target = selection.length > 0 ? trimmed(selection, in: source) : word(at: selection.location, in: source)
        let label = source.substring(with: target)

        if isAddress(label) {
            return TextEdit(
                range: target, replacement: "[](\(label))", selection: NSRange(location: target.location + 1, length: 0)
            )
        }
        let destination = address ?? "url"
        let replacement = "[\(label)](\(destination))"
        let selection = if label.isEmpty {
            NSRange(location: target.location + 1, length: 0)
        } else if address == nil {
            NSRange(location: target.location + (label as NSString).length + 3, length: 3)
        } else {
            NSRange(location: target.location + (replacement as NSString).length, length: 0)
        }
        return TextEdit(range: target, replacement: replacement, selection: selection)
    }

    static func isAddress(_ text: String) -> Bool {
        text.range(of: #"^(?:https?://|mailto:)\S+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Lists

    /// What starts a line that belongs to a list or a quotation.
    struct ListMarker {
        let indent: String
        let quote: String
        /// `-`, `*`, `+`, or the punctuation after a number.
        let bullet: String
        let number: Int?
        let gap: String
        let task: String

        private static let pattern = try! NSRegularExpression(
            pattern: #"^([ \t]*)((?:>[ \t]?)*)(?:([-*+])|(\d{1,9})([.)]))?([ \t]+)?(\[[ xX]\][ \t]+)?"#
        )
        private static let rule = try! NSRegularExpression(pattern: #"^[ \t]*(?:([-*_])[ \t]*)(?:\1[ \t]*){2,}$"#)

        init?(_ lines: String) {
            let line = String(lines.prefix { $0 != "\n" })
            let whole = NSRange(location: 0, length: (line as NSString).length)
            guard Self.rule.firstMatch(in: line, range: whole) == nil,
                  let match = Self.pattern.firstMatch(in: line, range: whole)
            else { return nil }
            func group(_ index: Int) -> String {
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : (line as NSString).substring(with: range)
            }
            let hasBullet = !group(3).isEmpty || !group(4).isEmpty
            // `-` straight against a word is a dash, not a list, and on its own
            // it isn't one yet.
            guard hasBullet ? match.range(at: 6).location != NSNotFound : !group(2).isEmpty else { return nil }
            indent = group(1)
            quote = group(2)
            bullet = group(3) + group(5)
            number = Int(group(4))
            gap = hasBullet ? group(6) : ""
            task = hasBullet ? group(7) : ""
        }

        var hasBullet: Bool { !bullet.isEmpty }

        private var marker: String { (number.map(String.init) ?? "") + bullet }

        var length: Int { (indent + quote + marker + gap + task).utf16.count }

        /// How far in the item's own text starts, past its indentation — which
        /// is how far something has to be indented to sit inside it.
        var width: Int { marker.count + max(min(gap.count, 4), 1) }

        func isEmptyItem(_ line: String) -> Bool {
            line.dropFirst(length).allSatisfy(\.isWhitespace)
        }

        /// The marker the line below gets: the next number, and an empty box.
        var next: String {
            guard hasBullet else { return indent + quote }
            let marker = (number.map { String($0 + 1) } ?? "") + bullet
            return indent + quote + marker + (gap.isEmpty ? " " : gap) + (task.isEmpty ? "" : "[ ] ")
        }
    }

    /// Enough indentation to put an item inside the one above it — two spaces
    /// under a `-`, three under a `1.` — or a tab, where that's the habit.
    private static func nestingStep(for marker: ListMarker, above location: Int, in source: NSString) -> String {
        if marker.indent.hasPrefix("\t") { return "\t" }
        let sibling = listLine(above: location, in: source) { $0.indent.count <= marker.indent.count }
        if sibling == nil, usesTabs(source) { return "\t" }
        return String(repeating: " ", count: (sibling ?? marker).width)
    }

    private static func parentStep(for marker: ListMarker, above location: Int, in source: NSString) -> Int {
        let parent = listLine(above: location, in: source) { $0.indent.count < marker.indent.count }
        return max(marker.indent.count - (parent?.indent.count ?? 0), 1)
    }

    /// A numbered item takes the number its new place in the list calls for.
    private static func renumbered(_ line: String, at location: Int, in source: NSString) -> String {
        guard let marker = ListMarker(line), let number = marker.number else { return line }
        var last: Int?
        _ = listLine(above: location, in: source) { above in
            if above.indent.count == marker.indent.count { last = above.number }
            return above.indent.count <= marker.indent.count
        }
        let prefix = (marker.indent + marker.quote).utf16.count
        return (line as NSString).replacingCharacters(
            in: NSRange(location: prefix, length: String(number).count), with: String((last ?? 0) + 1)
        )
    }

    /// The nearest list item above that satisfies `matches`, without leaving
    /// the list.
    private static func listLine(
        above location: Int, in source: NSString, where matches: (ListMarker) -> Bool
    ) -> ListMarker? {
        var end = location
        while end > 0 {
            let range = lineRange(at: end - 1, in: source)
            let line = source.substring(with: range)
            if let marker = ListMarker(line), marker.hasBullet {
                if matches(marker) { return marker }
            } else if !line.isEmpty, !line.hasPrefix(" "), !line.hasPrefix("\t") {
                return nil
            }
            end = range.location
        }
        return nil
    }

    // MARK: - Lines and words

    /// The line around `location`, without its line break.
    private static func lineRange(at location: Int, in source: NSString) -> NSRange {
        lineRange(covering: NSRange(location: min(location, source.length), length: 0), in: source)
    }

    private static func lineRange(covering selection: NSRange, in source: NSString) -> NSRange {
        var selection = selection
        // A selection that ends at the start of a line doesn't include it.
        if selection.length > 1, source.character(at: NSMaxRange(selection) - 1) == 0x0A { selection.length -= 1 }
        var range = source.lineRange(for: selection)
        if range.length > 0, source.character(at: NSMaxRange(range) - 1) == 0x0A { range.length -= 1 }
        return range
    }

    private static func isInFence(_ location: Int, in source: NSString) -> Bool {
        var fence = MarkdownFence()
        for line in source.substring(to: location).split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            _ = fence.consume(line)
        }
        return fence.isOpen
    }

    private static func usesTabs(_ source: NSString) -> Bool {
        source.range(of: "\n\t", options: .literal, range: NSRange(location: 0, length: min(source.length, 100_000)))
            .location != NSNotFound
    }

    private static func insertion(_ string: String, at selection: NSRange) -> TextEdit {
        TextEdit(
            range: selection,
            replacement: string,
            selection: NSRange(location: selection.location + (string as NSString).length, length: 0)
        )
    }

    /// Rewrites whole lines, keeping a caret where it was in its line and a
    /// selection over the lines it covered.
    private static func shift(
        _ lines: NSRange, in source: NSString, selection: NSRange, _ change: (String) -> String
    ) -> TextEdit? {
        let old = source.substring(with: lines)
        let new = old.components(separatedBy: "\n").map(change).joined(separator: "\n")
        guard new != old else { return nil }
        let grown = (new as NSString).length - lines.length
        let kept = selection.length == 0
            ? NSRange(location: max(selection.location + grown, lines.location), length: 0)
            : NSRange(location: lines.location, length: (new as NSString).length)
        return TextEdit(range: lines, replacement: new, selection: kept)
    }

    /// The selection without the spaces at its ends: `** word **` isn't bold.
    private static func trimmed(_ range: NSRange, in source: NSString) -> NSRange {
        var start = range.location, end = NSMaxRange(range)
        let blank: Set<unichar> = [0x20, 0x09, 0x0A]
        while start < end, blank.contains(source.character(at: start)) { start += 1 }
        while end > start, blank.contains(source.character(at: end - 1)) { end -= 1 }
        return start < end ? NSRange(location: start, length: end - start) : range
    }

    private static func word(at location: Int, in source: NSString) -> NSRange {
        func isWord(_ index: Int) -> Bool {
            guard let scalar = Unicode.Scalar(source.character(at: index)) else { return true }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "’"
        }
        var start = min(location, source.length), end = start
        while start > 0, isWord(start - 1) { start -= 1 }
        while end < source.length, isWord(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Whether `marker` sits on both sides of `range`. One asterisk is italic,
    /// two are bold and three are both, so for those it's the length of the
    /// whole run that decides.
    private static func isWrapped(_ range: NSRange, by marker: String, in source: NSString) -> Bool {
        let unit = (marker as NSString).character(at: 0)
        var before = 0, after = 0
        while range.location - before > 0, source.character(at: range.location - before - 1) == unit { before += 1 }
        while NSMaxRange(range) + after < source.length, source.character(at: NSMaxRange(range) + after) == unit { after += 1 }
        let run = min(before, after)
        switch marker {
        case "*": return run == 1 || run >= 3
        default: return run >= (marker as NSString).length
        }
    }
}
