import CoreGraphics
import Foundation

/// Turning the addresses a page already reads into links you can follow.
///
/// A PDF has no idea that `https://example.com` printed on a page is an
/// address. Text is glyphs at positions; a link is a separate annotation
/// standing over them, and a document converted from anything that did not
/// bother to write those annotations has none — which is nearly every scanned
/// contract, every report exported by a tool in a hurry, and every page this
/// engine has itself set text into.
///
/// So the addresses are found in the words rather than in the file. `NSDataDetector`
/// reads the text the engine trusts, and each range it finds is walked back to
/// the glyphs that drew it through the same per-character provenance a replace
/// uses to know which occurrence it is rewriting. Nothing is guessed at from
/// PDFKit's extracted text: a box in the wrong place is a link over the wrong
/// words, and a link over the wrong words is worse than no link, because
/// nothing on the page says where it will go.
///
/// The one thing a reader shows of a link is the pointer changing over it, so
/// the geometry is the whole of the feature. An address that wraps across two
/// lines becomes two annotations naming one address rather than one rectangle
/// around both — a rectangle drawn around two lines takes in the end of the
/// first, the start of the second, and every word standing between them.
enum PDFLinkWriter {
    /// One address found on one page.
    struct Address {
        /// Where a click goes, as the address itself.
        var url: String
        /// Where it sits on the page, one box per line it runs across.
        var rects: [CGRect]
    }

    /// What one round of linking did.
    ///
    /// Both numbers, because they answer different questions. `found` is every
    /// address on the pages looked at, and `linked` is the ones that were not
    /// already inside a link — so a page whose addresses are all linked already
    /// is a round that wrote nothing and still has something true to report.
    struct Outcome {
        /// The file with the links in it, or nil when none were written.
        var data: Data?
        var found = 0
        var linked = 0
    }

    // MARK: - Writing them

    /// Links every address on the pages named that is not already inside one,
    /// and hands back the whole file.
    ///
    /// One revision however many pages and however many addresses, which is
    /// what makes a page of a dozen links one step to undo. No page is added or
    /// removed by any of it.
    static func apply(toPages pages: [Int], in file: PDFFile) throws -> Outcome {
        var outcome = Outcome()
        var writer = PDFIncrementalWriter(file: file)

        for index in Set(pages).sorted() {
            guard let page = file.pageReference(at: index) else { continue }
            let found = addresses(on: PDFTextReader.read(page: page, in: file))
            guard !found.isEmpty else { continue }
            outcome.found += found.count

            let already = links(onPage: page, in: file)
            var markups: [PDFAnnotationWriter.Markup] = []
            for address in found where !isLinked(address, by: already) {
                outcome.linked += 1
                for rect in address.rects {
                    markups.append(.link(to: address.url, over: rect))
                }
            }
            guard !markups.isEmpty else { continue }
            try PDFAnnotationWriter.write(markups, toPage: page, in: file, into: &writer)
        }

        guard outcome.linked > 0 else { return outcome }
        outcome.data = try writer.build()
        return outcome
    }

    // MARK: - Finding them

    /// The detector, built once.
    ///
    /// `.link` alone, and that is the whole of it rather than half: a bare
    /// `name@example.com` comes back from it as a `mailto:` URL of its own
    /// accord, so an email address needs nothing asked for separately and a
    /// second pass over the same words would find every one of them twice.
    /// Built once because a detector carries the whole of its data with it, and
    /// a page's worth of paragraphs would otherwise build one each.
    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    /// Every address on a page, in the order the paragraphs read.
    ///
    /// Only the text the editor offers is searched. A font that states no
    /// dependable way back from its own codes spells words this engine cannot
    /// hold itself to, and a link placed over glyphs it read wrongly is a click
    /// that goes somewhere nobody can see was wrong.
    static func addresses(on model: PDFPageText) -> [Address] {
        guard let detector = Self.detector else { return [] }

        var out: [Address] = []
        for block in PDFReplace.blocks(of: model) {
            let places = PDFReplace.placements(of: block)
            guard !places.isEmpty else { continue }

            let text = block.text
            let whole = NSRange(text.startIndex ..< text.endIndex, in: text)
            for match in detector.matches(in: text, options: [], range: whole) {
                // A detection with no scheme is one nothing can be built from:
                // `/URI` is handed to the reader as it stands, and an address
                // that says only what host it is on is a click that goes
                // nowhere in particular.
                guard let url = match.url, url.scheme != nil,
                      let found = Range(match.range, in: text)
                else { continue }
                let boxes = rects(of: found, in: text, places: places)
                guard !boxes.isEmpty else { continue }
                out.append(Address(url: url.absoluteString, rects: boxes))
            }
        }
        return out
    }

    /// The boxes one range of a paragraph's text covers, one per line of it.
    ///
    /// The range arrives from a detector working in UTF-16 and the provenance
    /// is one entry per `Character`, so the two are brought together through
    /// the string itself rather than by treating either count as the other.
    /// The join between two lines is where that matters: a wrap costs one
    /// character where the writer left a space and none at all where it broke a
    /// word at a hyphen, and a walk that assumed either would put every box
    /// after the first fold one glyph out.
    private static func rects(
        of range: Range<String.Index>, in text: String, places: [PDFReplace.Placement]
    ) -> [CGRect] {
        let lower = text.distance(from: text.startIndex, to: range.lowerBound)
        let upper = text.distance(from: text.startIndex, to: range.upperBound)

        var out: [CGRect] = []
        var current = CGRect.null
        var line = -1

        for position in lower ..< upper {
            guard position >= 0, position < places.count else { break }
            let place = places[position]
            // A character the page positioned rather than drew is in the text
            // and nowhere on the paper. Passed over rather than counted as a
            // line of its own, or the space between two lines of one address
            // would end the first box and start a third.
            guard let box = place.box else { continue }
            if place.line != line, !current.isNull {
                out.append(current)
                current = .null
            }
            line = place.line
            current = current.union(box)
        }
        if !current.isNull { out.append(current) }

        return out.filter { $0.width > 0 && $0.height > 0 }
    }

    // MARK: - What is linked already

    /// The rectangles of the links a page already carries.
    ///
    /// Read out of `/Annots` rather than out of PDFKit, and every subtype but
    /// `/Link` is passed over: a highlight over an address is not a link, and
    /// treating it as one would leave the address on the page unclickable
    /// because somebody had marked it.
    static func links(onPage page: PDFValue, in file: PDFFile) -> [CGRect] {
        var out: [CGRect] = []
        for entry in PDFAnnotationWriter.annotations(ofPage: page, in: file) {
            guard let dictionary = file.resolve(entry).dictionaryValue,
                  dictionary["Subtype"]?.nameValue == "Link"
            else { continue }
            let box = file.resolve(dictionary["Rect"] ?? .null).asArray
                .compactMap { file.resolve($0).doubleValue.map { CGFloat($0) } }
            guard box.count == 4 else { continue }
            out.append(CGRect(
                x: min(box[0], box[2]), y: min(box[1], box[3]),
                width: abs(box[2] - box[0]), height: abs(box[3] - box[1])
            ))
        }
        return out
    }

    /// How much of an address's box has to fall inside a link already there for
    /// the address to count as linked.
    ///
    /// A share rather than containment. A `/Rect` written by something else is
    /// drawn to whatever that thing thought the words were — a point tighter
    /// around the glyphs, a point looser around the line — and an address that
    /// is plainly already a link would be linked a second time by a test that
    /// asked for one rectangle to enclose the other.
    private static let covered: CGFloat = 0.5

    /// Whether a page already answers a click on this address.
    ///
    /// Any of its boxes rather than all of them. An address that wraps and is
    /// linked on its first line only was linked by somebody, and covering the
    /// rest of it would leave the page with two links where one was meant.
    private static func isLinked(_ address: Address, by links: [CGRect]) -> Bool {
        address.rects.contains { rect in
            let area = rect.width * rect.height
            // A box with no area is nothing a share can be taken of. Unreachable
            // — `rects(of:in:places:)` keeps only boxes with both — and answered
            // toward writing the link anyway, because the other way round would
            // drop an address by calling it linked.
            guard area > 0 else { return false }
            return links.contains { link in
                let shared = link.intersection(rect)
                guard !shared.isNull else { return false }
                return shared.width * shared.height >= area * covered
            }
        }
    }
}
