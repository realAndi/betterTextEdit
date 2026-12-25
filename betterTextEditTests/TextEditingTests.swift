import Foundation
import Testing

/// Text with its selection marked: `|` for a caret, or a pair of them.
private func marked(_ text: String) -> (String, NSRange) {
    let parts = text.components(separatedBy: "|")
    let start = parts[0].utf16.count
    return (parts.joined(), NSRange(location: start, length: parts.count > 2 ? parts[1].utf16.count : 0))
}

private func show(_ edit: TextEdit?, on text: String) -> String? {
    guard let edit else { return nil }
    let result = NSMutableString(string: edit.applied(to: text))
    if edit.selection.length > 0 { result.insert("|", at: NSMaxRange(edit.selection)) }
    result.insert("|", at: edit.selection.location)
    return result as String
}

@Suite("Typing")
struct TextEditingTests {
    private func newline(_ source: String, markdown: Bool = true) -> String? {
        let (text, selection) = marked(source)
        return show(TextEditing.newline(in: text, selection: selection, markdown: markdown), on: text)
    }

    private func indent(_ source: String, markdown: Bool = true) -> String? {
        let (text, selection) = marked(source)
        return show(TextEditing.indent(in: text, selection: selection, markdown: markdown), on: text)
    }

    private func outdent(_ source: String, markdown: Bool = true) -> String? {
        let (text, selection) = marked(source)
        return show(TextEditing.outdent(in: text, selection: selection, markdown: markdown), on: text)
    }

    private func toggle(_ marker: String, _ source: String) -> String? {
        let (text, selection) = marked(source)
        return show(TextEditing.toggle(marker, in: text, selection: selection), on: text)
    }

    @Test("Return carries a list on", arguments: [
        ("- a|", "- a\n- |"),
        ("  * a|b", "  * a\n  * |b"),
        ("9. a|", "9. a\n10. |"),
        ("2) a|", "2) a\n3) |"),
        ("- [x] a|", "- [x] a\n- [ ] |"),
        ("> a|", "> a\n> |"),
        ("> - a|", "> - a\n> - |"),
        ("x\n\n- é😀|\ny", "x\n\n- é😀\n- |\ny"),
    ])
    func continues(_ before: String, _ after: String) { #expect(newline(before) == after) }

    @Test("Return on an empty item steps out, and then ends the list", arguments: [
        ("- a\n- |", "- a\n|"),
        ("- a\n  - |", "- a\n- |"),
        ("1. a\n2. b\n   - |", "1. a\n2. b\n- |"),
        ("- [ ] |", "|"),
        ("> |", "|"),
    ])
    func ends(_ before: String, _ after: String) { #expect(newline(before) == after) }

    @Test("Return is left alone where there's nothing to carry on", arguments: [
        "text|", "-|", "|- a", "-dash|", "* * *|", "---|", "**bold**|", "1.5 metres|", "```\n- a|\n```", "- |a|",
    ])
    func leaves(_ source: String) { #expect(newline(source) == nil) }

    @Test("Code keeps its indentation")
    func code() {
        #expect(newline("    let a|", markdown: false) == "    let a\n    |")
        #expect(newline("\tif x {|}", markdown: false) == "\tif x {\n\t|}")
        #expect(newline("- a|", markdown: false) == nil)
        #expect(newline("```\n  - a|\n```") == "```\n  - a\n  |\n```")
    }

    @Test("Tab nests an item as deep as its parent needs", arguments: [
        ("- a\n- b|", "- a\n  - b|"),
        ("1. a\n2. b|", "1. a\n   1. b|"),
        ("1. a\n   1. x\n2. b|", "1. a\n   1. x\n   2. b|"),
        ("- a\n|- b\n- c|", "- a\n|  - b\n  - c|"),
    ])
    func nests(_ before: String, _ after: String) { #expect(indent(before) == after) }

    @Test("Shift-Tab brings it back, with the right number", arguments: [
        ("- a\n  - b|", "- a\n- b|"),
        ("1. a\n   1. b|", "1. a\n2. b|"),
        ("\t- a|", "- a|"),
    ])
    func unnests(_ before: String, _ after: String) { #expect(outdent(before) == after) }

    @Test("Tab indents several lines, and is itself on one")
    func plainIndent() {
        #expect(indent("|a\n\nb|\nc", markdown: false) == "|    a\n\n    b|\nc")
        #expect(indent("a|", markdown: false) == nil)
        #expect(indent("text|") == nil)
        #expect(outdent("|    a\n  b|", markdown: false) == "|a\nb|")
        #expect(outdent("a|", markdown: false) == nil)
    }

    @Test("Emphasis goes on and comes off", arguments: [
        ("**", "a |b| c", "a **|b|** c"),
        ("**", "a **|b|** c", "a |b| c"),
        ("**", "a |**b**| c", "a |b| c"),
        ("**", "wo|rd", "**wo|rd**"),
        ("**", "**wo|rd**", "wo|rd"),
        ("**", "a | b", "a **|** b"),
        ("**", "a| b |c", "a **|b|** c"),
        ("*", "**|b|**", "***|b|***"),
        ("*", "***|b|***", "**|b|**"),
        ("**", "***|b|***", "*|b|*"),
        ("*", "*|b|*", "|b|"),
        ("`", "|x|", "`|x|`"),
        ("~~", "~~|x|~~", "|x|"),
    ])
    func emphasis(_ marker: String, _ before: String, _ after: String) { #expect(toggle(marker, before) == after) }

    @Test("Links use an address when there is one")
    func links() {
        func link(_ source: String, _ address: String?) -> String? {
            let (text, selection) = marked(source)
            return show(TextEditing.link(in: text, selection: selection, address: address), on: text)
        }
        #expect(link("see |this|", "https://x.y") == "see [this](https://x.y)|")
        #expect(link("see |this|", nil) == "see [this](|url|)")
        #expect(link("|https://x.y|", nil) == "[|](https://x.y)")
        #expect(link("a | b", "https://x.y") == "a [|](https://x.y) b")
    }

    @Test("The difference between two texts is only the part that changed", arguments: [
        ("abc", "abXc"), ("abc", "ac"), ("aaa", "aaaa"), ("", "x"), ("x", ""), ("a😀b", "a😁b"), ("same", "same"),
        ("- [ ] a\n- [ ] b", "- [ ] a\n- [x] b"),
    ])
    func difference(_ old: String, _ new: String) {
        let edit = TextEdit.difference(from: old, to: new)
        #expect(edit.applied(to: old) == new)
        #expect(edit.range.length <= max(old.utf16.count - new.utf16.count, 0) + 2)
        #expect(String(edit.replacement.utf16) == edit.replacement)
    }
}
