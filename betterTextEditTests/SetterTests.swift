import CoreGraphics
import CoreText
import Foundation
import Testing

/// The one place text is measured and the one place it is written.
///
/// They have to agree exactly. A wrap breaks a line because it measured the
/// text as too wide, and the same text is then set with the codes this type
/// hands back; if the two disagree by a fraction the paragraph comes out ragged
/// in a way no amount of tuning the wrap will fix.
@Suite("Setter")
struct SetterTests {
    private static var fonts: [(CorpusFile, PDFFontInfo)] {
        Corpus.editable.compactMap { subject in
            guard let page = PageUnderTest.pages(of: subject.data).first,
                  let block = page.blocks.first
            else { return nil }
            return (subject, block.font)
        }
    }

    @Test("Measuring and writing agree", arguments: fonts)
    func metricsMatchSetting(_ pair: (CorpusFile, PDFFontInfo)) throws {
        let (subject, font) = pair
        let setter = try #require(PDFTextSetter(font: nil, original: font))

        for text in ["a", "the", "the quick brown fox", "  spaced  out  ", ""] {
            guard let metrics = setter.metrics(of: text) else { continue }
            let setting = try #require(setter.set(text), "\(subject.name): measured but would not set")
            #expect(metrics.width == setting.width, "\(subject.name): widths differ for “\(text)”")
            #expect(metrics.glyphCount == setting.glyphCount, "\(subject.name): glyph counts differ")
            #expect(metrics.wordSpaces == setting.wordSpaces, "\(subject.name): word spaces differ")
        }
    }

    @Test("Width is additive", arguments: fonts)
    func widthsAdd(_ pair: (CorpusFile, PDFFontInfo)) throws {
        let (subject, font) = pair
        let setter = try #require(PDFTextSetter(font: nil, original: font))
        guard let whole = setter.width(of: "the quick"),
              let left = setter.width(of: "the "),
              let right = setter.width(of: "quick")
        else { return }
        #expect(abs(whole - (left + right)) < 0.0001, "\(subject.name): widths are not additive")
    }

    @Test("Nothing settable measures as nothing settable", arguments: fonts)
    func unsettableIsRefusedBothWays(_ pair: (CorpusFile, PDFFontInfo)) throws {
        let (_, font) = pair
        let setter = try #require(PDFTextSetter(font: nil, original: font))

        // Whatever this font cannot say, it must refuse to measure as well as
        // to write — otherwise a wrap breaks a line around a glyph that is
        // never going to be drawn.
        for scalar in "→★𝔘丂" {
            #expect((setter.width(of: scalar) == nil) == (setter.set(String(scalar)) == nil))
        }
    }

    @Test("Empty text sets to nothing", arguments: fonts)
    func emptySets(_ pair: (CorpusFile, PDFFontInfo)) throws {
        let setter = try #require(PDFTextSetter(font: nil, original: pair.1))
        let setting = try #require(setter.set(""))
        #expect(setting.bytes.isEmpty)
        #expect(setting.width == 0)
        #expect(setting.glyphCount == 0)
    }

    /// A page's own text is, by definition, text its font can set. If a font
    /// cannot re-say what it has already said, the reverse mapping is wrong —
    /// which is the bug that made every PDF written by macOS need a substitute
    /// font to change a single character.
    @Test("A font can always re-set the words already on its page", arguments: Corpus.editable)
    func fontsCanRepeatThemselves(_ subject: CorpusFile) throws {
        for page in PageUnderTest.pages(of: subject.data) {
            for block in page.blocks {
                guard let setter = PDFTextSetter(font: nil, original: block.font) else { continue }
                // Only the runs set in the block's own font are its to repeat;
                // a mixed paragraph borrows glyphs from fonts this setter has
                // never been given.
                for run in block.lines.flatMap(\.runs)
                where run.font.baseFont == block.font.baseFont
                    && run.font.resourceName == block.font.resourceName {
                    #expect(
                        setter.canSet(run.text),
                        """
                        \(subject.name): \(block.font.baseFont) drew “\(run.text.prefix(30))” \
                        but cannot be asked to draw it again
                        """
                    )
                }
            }
        }
    }

    @Test("An embedded face reports itself as one")
    func embeddedFaces() throws {
        let choice = try #require(
            PDFFontEmbedder.availableFonts().first { $0.postScriptName == "Helvetica" }
                ?? PDFFontEmbedder.availableFonts().first
        )
        let original = try #require(
            PageUnderTest.pages(of: Corpus.editable[0].data).first?.blocks.first?.font
        )
        let setter = try #require(PDFTextSetter(font: choice, original: original))
        #expect(setter.isEmbedding)
        #expect(setter.displayName == choice.displayName)

        // A system font is not a subset, so it can say things the file's own
        // font never could.
        #expect(setter.canSet("Quartz jockeys vex my big fund"))
    }
}
