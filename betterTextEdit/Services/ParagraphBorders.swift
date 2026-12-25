import AppKit

// The borders Word draws around and between paragraphs, and the horizontal
// line that is usually one of them.
//
// AppKit's Office Open XML reader drops `<w:pBdr>` entirely and its writer has
// no way to spell one, so a Word document's rules used to vanish on the way in
// and could never be put back on the way out. They live here instead, in an
// attribute of the app's own. `NSParagraphStyle` can't carry them — its
// subclasses don't survive TextKit's copying — but a custom key on the
// paragraph's characters does, and it behaves the way Word's borders do: typing
// at the end of a bordered paragraph keeps the border, and Return carries it to
// the next paragraph.
//
// Everything that reads or writes a document speaks this one model. The Word
// reader and writer map it to `<w:pBdr>` and to the legacy horizontal-line
// shape; the PDF reader raises page rules into it; the editor draws it; the
// Markdown converter spells a bottom rule as `---`.

extension NSAttributedString.Key {
    /// `ParagraphBorders`, on every character of the paragraph it belongs to.
    static let paragraphBorders = NSAttributedString.Key("BTEParagraphBorders")
    /// `HorizontalRule`, on every character of the (usually empty) paragraph
    /// that holds the line.
    static let horizontalRule = NSAttributedString.Key("BTEHorizontalRule")
    /// `true` on the literal marker text of a list item — "1." or "•" and the
    /// tab after it — when a reader had to put the marker into the string for
    /// TextKit 1 to draw it. A writer strips these characters and writes the
    /// list's own numbering instead; nothing else should treat them as text.
    static let listMarker = NSAttributedString.Key("BTEListMarker")
}

/// One edge of a paragraph border.
struct ParagraphBorder: Hashable {
    /// How the line is drawn. The raw value is Word's own spelling
    /// (`<w:bottom w:val="…">`), so a style this app doesn't draw specially
    /// still round-trips to Word intact.
    struct Style: RawRepresentable, Hashable {
        let rawValue: String

        static let single = Style(rawValue: "single")
        static let thick = Style(rawValue: "thick")
        static let double = Style(rawValue: "double")
        static let triple = Style(rawValue: "triple")
        static let dotted = Style(rawValue: "dotted")
        static let dashed = Style(rawValue: "dashed")
        static let dotDash = Style(rawValue: "dotDash")
        static let dotDotDash = Style(rawValue: "dotDotDash")
        static let wave = Style(rawValue: "wave")
        static let doubleWave = Style(rawValue: "doubleWave")
        static let dashSmallGap = Style(rawValue: "dashSmallGap")

        /// How many parallel strokes the style is drawn with.
        var strokeCount: Int {
            switch self {
            case .double, .doubleWave: 2
            case .triple: 3
            default: 1
            }
        }

        /// The dash pattern, in multiples of the line width; empty for solid.
        var dashPattern: [CGFloat] {
            switch self {
            case .dotted: [1, 1]
            case .dashed: [4, 2]
            case .dashSmallGap: [4, 1]
            case .dotDash: [4, 2, 1, 2]
            case .dotDotDash: [4, 2, 1, 2, 1, 2]
            default: []
            }
        }
    }

    var style: Style = .single
    /// The line's weight, in points. Word stores eighths of a point (`w:sz`).
    var width: CGFloat = 0.75
    /// The gap between the text and the line, in points (`w:space`).
    var space: CGFloat = 1
    /// `nil` is Word's "auto": the text colour.
    var color: NSColor?

    init(style: Style = .single, width: CGFloat = 0.75, space: CGFloat = 1, color: NSColor? = nil) {
        self.style = style
        self.width = width
        self.space = space
        self.color = color
    }

    /// The colour to draw with, given the paragraph's text colour.
    func resolvedColor(against text: NSColor?) -> NSColor {
        color ?? text ?? .textColor
    }
}

/// The set of borders on one paragraph.
///
/// A horizontal line typed as `---` in Word is a paragraph with only a
/// `bottom`; a boxed callout has all four; `between` is drawn only where two
/// consecutive paragraphs both carry the same borders, which is how Word rules
/// a list without doubling the line between items.
struct ParagraphBorders: Hashable {
    var top: ParagraphBorder?
    var left: ParagraphBorder?
    var bottom: ParagraphBorder?
    var right: ParagraphBorder?
    var between: ParagraphBorder?

    init(
        top: ParagraphBorder? = nil,
        left: ParagraphBorder? = nil,
        bottom: ParagraphBorder? = nil,
        right: ParagraphBorder? = nil,
        between: ParagraphBorder? = nil
    ) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
        self.between = between
    }

    var isEmpty: Bool {
        top == nil && left == nil && bottom == nil && right == nil && between == nil
    }

    /// The commonest border of all: a single hairline under the paragraph,
    /// which is what Word makes of `---` and what a PDF's section rule becomes.
    static func rule(width: CGFloat = 0.75, color: NSColor? = nil) -> ParagraphBorders {
        ParagraphBorders(bottom: ParagraphBorder(style: .single, width: width, space: 1, color: color))
    }
}

/// Word's other horizontal line: a shape rather than a border.
///
/// *Insert ▸ Horizontal Line* puts a legacy drawing object in a paragraph of its
/// own — a rectangle a point or two tall, a percentage of the column wide,
/// aligned within it. It is the line older documents and HTML imports carry,
/// and it is worth keeping apart from a border because it has a width and an
/// alignment a border doesn't, and because Word writes it back differently.
struct HorizontalRule: Hashable {
    enum Width: Hashable {
        /// A fraction of the column width, 0…1. Word's default is the full column.
        case fraction(CGFloat)
        case points(CGFloat)
    }

    /// The line's thickness, in points.
    var height: CGFloat = 1.5
    var width: Width = .fraction(1)
    var alignment: NSTextAlignment = .center
    /// `nil` is Word's standard grey.
    var color: NSColor?
    /// Word's "no shade" flag — a flat fill rather than the 3D-etched look.
    var isFlat: Bool = true

    init(
        height: CGFloat = 1.5,
        width: Width = .fraction(1),
        alignment: NSTextAlignment = .center,
        color: NSColor? = nil,
        isFlat: Bool = true
    ) {
        self.height = height
        self.width = width
        self.alignment = alignment
        self.color = color
        self.isFlat = isFlat
    }

    /// Word's default line colour, `#A0A0A0`.
    static let standardColor = NSColor(srgbRed: 0xA0 / 255, green: 0xA0 / 255, blue: 0xA0 / 255, alpha: 1)

    var resolvedColor: NSColor { color ?? Self.standardColor }

    /// How wide the line is drawn in a column of `columnWidth` points.
    func drawnWidth(in columnWidth: CGFloat) -> CGFloat {
        switch width {
        case let .fraction(fraction): max(min(fraction, 1), 0) * columnWidth
        case let .points(points): min(max(points, 0), columnWidth)
        }
    }
}

extension NSAttributedString {
    /// The borders on the paragraph containing `location`, if any.
    func paragraphBorders(at location: Int) -> ParagraphBorders? {
        guard location >= 0, location < length else { return nil }
        return attribute(.paragraphBorders, at: location, effectiveRange: nil) as? ParagraphBorders
    }

    /// The horizontal line in the paragraph containing `location`, if any.
    func horizontalRule(at location: Int) -> HorizontalRule? {
        guard location >= 0, location < length else { return nil }
        return attribute(.horizontalRule, at: location, effectiveRange: nil) as? HorizontalRule
    }

    /// Whether anything in the string carries a border or a rule — what a
    /// writer asks before deciding it has extra work to do.
    var hasParagraphRules: Bool {
        var found = false
        for key in [NSAttributedString.Key.paragraphBorders, .horizontalRule] where !found {
            enumerateAttribute(key, in: NSRange(location: 0, length: length), options: []) { value, _, stop in
                if value != nil {
                    found = true
                    stop.pointee = true
                }
            }
        }
        return found
    }
}
