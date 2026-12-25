import Foundation
import Testing

/// The stream filters, which are the one part of this engine that is pure
/// arithmetic on bytes — so the one part that can be pinned down completely.
///
/// They are also the part where a mistake is hardest to notice. A decoder that
/// is wrong in the last byte of a run produces a content stream that still
/// parses, still draws, and has one glyph in the wrong place.
@Suite("Filters")
struct FilterTests {
    // MARK: - Flate

    /// The payloads worth trying: empty-ish, incompressible, extremely
    /// compressible, and large enough to cross the encoder's buffer more than
    /// once — which is where a streaming compressor's bookkeeping goes wrong.
    static let payloads: [(name: String, data: Data)] = [
        ("one byte", Data([0x41])),
        ("text", Data("BT /F1 12 Tf 72 700 Td (Hello, world) Tj ET".utf8)),
        ("all zeroes", Data(repeating: 0, count: 100_000)),
        ("repetitive", Data(Array(repeating: Array("abcabcabc".utf8), count: 20_000).joined())),
        ("random", Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761) })),
    ]

    @Test("Deflate then inflate is the identity", arguments: payloads)
    func flateRoundTrip(_ payload: (name: String, data: Data)) throws {
        let packed = try #require(PDFFilters.deflate(payload.data), "\(payload.name): would not deflate")
        let back = try #require(PDFFilters.inflate(packed), "\(payload.name): would not inflate")
        #expect(back == payload.data, "\(payload.name): round trip changed the bytes")
    }

    @Test("A deflate stream carries a zlib header and checksum")
    func flateWrapper() throws {
        let packed = try #require(PDFFilters.deflate(Data("anything at all".utf8)))
        #expect(packed.count > 6)
        #expect(packed[packed.startIndex] == 0x78, "not a zlib stream")
        // The header's two bytes are a multiple of 31 when read big-endian.
        let header = Int(packed[packed.startIndex]) << 8 | Int(packed[packed.startIndex + 1])
        #expect(header % 31 == 0, "zlib header check failed")
    }

    @Test("Inflate declines rubbish rather than inventing bytes")
    func flateRejectsGarbage() {
        #expect(PDFFilters.inflate(Data([0x00, 0x01, 0x02, 0x03])) == nil)
        #expect(PDFFilters.inflate(Data("not a stream at all, just letters".utf8)) == nil)
    }

    // MARK: - The ASCII filters

    @Test("ASCIIHexDecode")
    func asciiHex() {
        #expect(PDFFilters.asciiHexDecode(Data("48656C6C6F>".utf8)) == Data("Hello".utf8))
        // Whitespace is ignored, and an odd final digit is padded with zero.
        #expect(PDFFilters.asciiHexDecode(Data("48 65 6c 6C 6F>".utf8)) == Data("Hello".utf8))
        #expect(PDFFilters.asciiHexDecode(Data("4>".utf8)) == Data([0x40]))
    }

    @Test("ASCII85Decode")
    func ascii85() {
        // 0x4D616E20 is 24, 73, 80, 78, 61 in base 85, which is "9jqo^" once
        // each digit is shifted up by 33.
        #expect(PDFFilters.ascii85Decode(Data("9jqo^~>".utf8)) == Data("Man ".utf8))
        // "z" stands in for four zero bytes, and so does the group that spells
        // them out.
        #expect(PDFFilters.ascii85Decode(Data("z~>".utf8)) == Data(repeating: 0, count: 4))
        #expect(PDFFilters.ascii85Decode(Data("!!!!!~>".utf8)) == Data(repeating: 0, count: 4))
        // A short final group yields one byte fewer than it has characters.
        #expect(PDFFilters.ascii85Decode(Data("9jqo~>".utf8)).count == 3)
    }

    @Test("RunLengthDecode")
    func runLength() {
        // 2 → copy the next three bytes literally. 254 → repeat the next byte
        // 257 − 254 = 3 times. 128 ends the stream.
        let encoded = Data([2, 0x41, 0x42, 0x43, 254, 0x58, 128, 0x99])
        #expect(PDFFilters.runLengthDecode(encoded) == Data("ABCXXX".utf8))
    }

    @Test("LZWDecode")
    func lzw() {
        // The worked example from the PDF specification: the nine bytes below
        // decode to 45 45 45 45 45 65 45 45 45 66.
        let encoded = Data([0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01])
        let expected = Data([45, 45, 45, 45, 45, 65, 45, 45, 45, 66])
        #expect(PDFFilters.lzwDecode(encoded, earlyChange: 1) == expected)
    }

    // MARK: - Predictors

    /// Not an optional nicety: cross-reference streams are written with PNG
    /// predictor 12 almost universally, so a reader that gets this wrong reads
    /// every object offset in the file wrong.
    @Test("The PNG Up predictor is undone")
    func pngPredictor() {
        // Two rows of four bytes, each tagged 2 for "Up": the second row's
        // values are differences from the first.
        let filtered = Data([2, 1, 1, 1, 1, 2, 1, 1, 1, 1])
        let parms: [String: PDFValue] = [
            "Predictor": .integer(12),
            "Colors": .integer(1),
            "BitsPerComponent": .integer(8),
            "Columns": .integer(4),
        ]
        let out = PDFFilters.undoPredictor(filtered, parms: parms) { $0 }
        #expect(out == Data([1, 1, 1, 1, 2, 2, 2, 2]))
    }

    @Test("No predictor leaves the bytes alone")
    func noPredictor() {
        let raw = Data([9, 8, 7, 6])
        #expect(PDFFilters.undoPredictor(raw, parms: ["Predictor": .integer(1)]) { $0 } == raw)
        #expect(PDFFilters.undoPredictor(raw, parms: [:]) { $0 } == raw)
    }
}
